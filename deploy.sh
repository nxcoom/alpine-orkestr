#!/usr/bin/env bash
# ============================================================================
#  deploy.sh — orkestr.eu 项目部署辅助
#
#  orkestr 从 Git 仓库构建，不能直接指定镜像，所以流程是:
#    1) 改代码 → git push (webhook 自动部署)
#    2) 或者调 API 手动触发部署
#
#  用法:
#    ./deploy.sh projects              列出项目
#    ./deploy.sh deploy [项目名]       触发部署
#    ./deploy.sh logs [项目名] [行数]  看部署日志
#    ./deploy.sh runtime [项目名] [行] 看容器运行时日志
#    ./deploy.sh env [项目名]          列出环境变量 (值打码)
#    ./deploy.sh setenv <K> <V>        设置一个环境变量
#    ./deploy.sh status [项目名]       项目/部署状态
#    ./deploy.sh health [项目名]       应用健康
#    ./deploy.sh delete [项目名]       删除项目 (会二次确认)
#
#  Token: 环境变量 ORKESTR_API_KEY, 或 ~/.config/orkestr/token
# ============================================================================
set -euo pipefail

BASE="https://api.orkestr.eu/api/v1"
KEY="${ORKESTR_API_KEY:-}"
[ -n "$KEY" ] || { [ -f "$HOME/.config/orkestr/token" ] && KEY=$(cat "$HOME/.config/orkestr/token"); }
[ -n "$KEY" ] || { echo "缺少 API Key: export ORKESTR_API_KEY=ork_..."; exit 1; }

api() { # api <METHOD> <PATH> [BODY]
    local method="$1" path="$2" body="${3:-}"
    if [ -n "$body" ]; then
        curl -sS -X "$method" "$BASE$path" \
            -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -d "$body"
    else
        curl -sS -X "$method" "$BASE$path" -H "Authorization: Bearer $KEY"
    fi
}

jqget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)" 2>/dev/null; }

find_project() { # find_project <名字|id>
    local want="${1:-}"
    api GET /projects | python3 - "$want" <<'PY'
import json, sys
want = sys.argv[1]
d = json.load(sys.stdin)
ps = d.get("projects", [])
if want:
    for p in ps:
        if want in (p.get("name"), p.get("id"), p.get("display_name")):
            print(p["id"]); print(p["name"], file=sys.stderr); sys.exit(0)
    print("", file=sys.stderr); print("找不到项目: " + want, file=sys.stderr); sys.exit(1)
if len(ps) == 1:
    print(ps[0]["id"]); print(ps[0]["name"], file=sys.stderr); sys.exit(0)
for p in ps:
    print("%s  %-24s %s" % (p["id"], p["name"], p.get("domain") or ""), file=sys.stderr)
sys.exit(1)
PY
}

cmd="${1:-help}"; shift || true

case "$cmd" in
    projects)
        api GET /projects | python3 -c '
import json,sys
d=json.load(sys.stdin)
for p in d.get("projects",[]):
    print("%s  %-20s %-28s %s" % (p["id"], p["name"], p.get("domain") or "-", p.get("status")))
'
        ;;
    status)
        pid=$(find_project "${1:-}")
        api GET "/projects/$pid" | python3 -c '
import json,sys
p=json.load(sys.stdin)
print("项目   :", p["name"], "(%s)" % p["id"])
print("仓库   :", p["repo_url"], "branch:", p.get("repo_branch"))
print("域名   :", p.get("domain"))
print("状态   :", p.get("status"))
print("资源   :", p.get("resource_config"))
'
        api GET "/projects/$pid/deployments" | python3 -c '
import json,sys
d=json.load(sys.stdin)
for x in d.get("deployments",[])[:5]:
    print("  %s  %-10s %-8s %s" % (x["id"][:8], x["status"], (x.get("commit_sha") or "")[:7],
                                   (x.get("commit_message") or "")[:50]))
'
        ;;
    deploy)
        pid=$(find_project "${1:-}")
        echo "触发部署: $pid"
        api POST "/projects/$pid/deployments" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("deployment:", d.get("id"), d.get("status"))
'
        ;;
    logs)
        pid=$(find_project "${1:-}")
        dep=$(api GET "/projects/$pid/deployments" | jqget 'd["deployments"][0]["id"]')
        api GET "/deployments/$dep/logs" | python3 -c '
import json,sys
d=json.load(sys.stdin)
for x in d.get("logs",[]):
    print("[%s] %s" % (x.get("step"), x.get("message")))
' | tail -"${2:-60}"
        ;;
    runtime)
        pid=$(find_project "${1:-}")
        api GET "/projects/$pid/logs?lines=${2:-80}" | python3 -c '
import json,sys
print(json.load(sys.stdin).get("logs",""))
'
        ;;
    health)
        pid=$(find_project "${1:-}")
        api GET "/projects/$pid/app-health"; echo
        ;;
    env)
        pid=$(find_project "${1:-}")
        api GET "/projects/$pid/env-vars" | python3 -c '
import json,sys
d=json.load(sys.stdin).get("env_vars") or {}
for k in sorted(d):
    v=str(d[k])
    print("%-20s %s" % (k, v if len(v)<=12 else v[:8]+"…(%d)" % len(v)))
'
        ;;
    setenv)
        [ $# -ge 2 ] || { echo "用法: $0 setenv <KEY> <VALUE> [项目名]"; exit 1; }
        k="$1"; v="$2"; pid=$(find_project "${3:-}")
        body=$(python3 -c 'import json,sys;print(json.dumps({"env_vars":{sys.argv[1]:sys.argv[2]}}))' "$k" "$v")
        api PATCH "/projects/$pid" "$body" >/dev/null && echo "已设置 $k (需要 redeploy 生效)"
        ;;
    delete)
        pid=$(find_project "${1:-}")
        name=$(api GET "/projects/$pid" | jqget 'd["name"]')
        read -r -p "确认删除项目 $name ($pid)? 输入项目名确认: " ans
        [ "$ans" = "$name" ] || { echo "已取消"; exit 1; }
        api DELETE "/projects/$pid" >/dev/null && echo "已删除 $name"
        ;;
    help|*)
        sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'
        ;;
esac
