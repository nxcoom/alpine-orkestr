#!/bin/sh
# ============================================================================
#  entrypoint.sh — 容器入口 (PID1 之前的一次性引导)
#
#  职责 (幂等, 每次开机跑一遍):
#    1) 环境播种: 平台 Env Vars → /data/etc/acc.conf + 密钥 + Token
#    2) 主机密钥: 存 /data (容器重建后指纹不变)
#    3) sshd 配置: 端口 / 监听地址 / 公钥 / 密码 / capability 兼容层
#    4) rpxy-l4 配置: 单端口分流 (HTTP→面板, SSH→sshd)
#    5) tunc OpenRC 服务定义 + token
#    6) exec /sbin/init (busybox init) → OpenRC 拉起各服务
# ============================================================================
set -u

DATA_DIR="${FILE_PATH:-/data}"
mkdir -p "$DATA_DIR/etc" "$DATA_DIR/log" "$DATA_DIR/ssh" /run/sshd /var/log 2>/dev/null \
    || DATA_DIR=/var/lib/alpine-orkestr
mkdir -p "$DATA_DIR/etc" "$DATA_DIR/log" "$DATA_DIR/ssh" /run/sshd /var/log 2>/dev/null

GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { printf '%b[alpine-orkestr]%b %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[alpine-orkestr]%b %s\n' "$YELLOW" "$NC" "$*"; }
err()  { printf '%b[alpine-orkestr]%b %s\n' "$RED" "$NC" "$*"; }

export FILE_PATH="$DATA_DIR"

# 平台环境变量注入自检 (只打印变量名/是否设置, 不打印值)
if [ "${SHOW_LOG:-true}" = "true" ]; then
    log "env: $(env | sed 's/=.*//' | sort | tr '\n' ' ')"
    _tok=no; [ -n "${CF_TOKEN:-}${TUNNEL_TOKEN:-}" ] && _tok=yes
    _key=no; [ -n "${SSH_PUBLIC_KEY:-}" ] && _key=yes
    log "secrets: token=$_tok pubkey=$_key"
fi

# ---------------------------------------------------------------- 1. 播种 --
/usr/local/sbin/seed-env || warn "seed-env 失败 (继续用已有配置)"

ACC_CONF="$DATA_DIR/etc/acc.conf"
conf_get() {
    local v
    v=$(grep -E "^$1=" "$ACC_CONF" 2>/dev/null | tail -1 | cut -d= -f2-)
    [ -n "$v" ] && printf '%s' "$v" || printf '%s' "$2"
}

SSH_PORT=$(conf_get SSH_PORT 2222)
SSH_ENABLED=$(conf_get SSH_ENABLED true)
RPXY_ENABLED=$(conf_get RPXY_ENABLED 1)
RPXY_PORT=$(conf_get RPXY_PORT 3000)
PANEL_PORT=$(conf_get PANEL_PORT 3001)
SHOW_LOG=$(conf_get SHOW_LOG true)

case "$SSH_PORT"   in ''|*[!0-9]*) SSH_PORT=2222 ;; esac
case "$RPXY_PORT"  in ''|*[!0-9]*) RPXY_PORT=3000 ;; esac
case "$PANEL_PORT" in ''|*[!0-9]*) PANEL_PORT=3001 ;; esac
[ "$PANEL_PORT" = "$RPXY_PORT" ] && PANEL_PORT=3001

# ------------------------------------------------------------ 2. 主机密钥 --
KEYDIR="$DATA_DIR/ssh"
if ! ls "$KEYDIR"/ssh_host_*_key >/dev/null 2>&1; then
    log "生成 SSH 主机密钥 → $KEYDIR"
    ssh-keygen -A 2>/dev/null || true
    for t in ed25519 ecdsa rsa; do
        [ -f "$KEYDIR/ssh_host_${t}_key" ] || \
            ssh-keygen -q -t "$t" -N '' -f "$KEYDIR/ssh_host_${t}_key" </dev/null 2>/dev/null || true
    done
fi
# /etc/ssh 下建符号链接, 让 sshd 默认路径也能用
mkdir -p /etc/ssh
for k in "$KEYDIR"/ssh_host_*_key; do
    [ -f "$k" ] || continue
    ln -sf "$k" "/etc/ssh/$(basename "$k")" 2>/dev/null || true
done

# ------------------------------------------------------------ 3. sshd 配置 --
# 具体内容交给 sshd-gen (acc 改端口时也会调它, 保持单一来源)
/usr/local/sbin/sshd-gen || warn "sshd-gen 失败"

# capability 兼容层: 经 /etc/conf.d/sshd 注入 (OpenRC 不透传调用方环境变量)
if [ -f /usr/local/lib/chroot-noop.so ]; then
    CONF_D=/etc/conf.d/sshd
    grep -v 'chroot-noop' "$CONF_D" > "$CONF_D.tmp" 2>/dev/null || : > "$CONF_D.tmp"
    mv "$CONF_D.tmp" "$CONF_D"
    printf "export LD_PRELOAD='/usr/local/lib/chroot-noop.so'\n" >> "$CONF_D"
    printf 'rc_need="net-container"\n' >> "$CONF_D"
fi

# 面板/分流的端口经 conf.d 传给 OpenRC 服务 (openrc-run 自动 source)
{
    echo "export PANEL_PORT='$PANEL_PORT'"
    echo "export SSH_PORT='$SSH_PORT'"
    echo 'export PYTHONUNBUFFERED=1'
} > /etc/conf.d/panel

# ---------------------------------------------------------- 4. rpxy 分流 --
/usr/local/sbin/rpxy-gen || warn "rpxy-gen 失败"
if [ "$RPXY_ENABLED" = "1" ]; then
    log "分流: :$RPXY_PORT → HTTP/面板 :$PANEL_PORT · SSH/sshd 127.0.0.1:$SSH_PORT"
else
    log "分流已关闭 (RPXY_ENABLED=0): 面板直接监听 :$RPXY_PORT"
fi

# -------------------------------------------------------------- 5. tunc ---
if [ -f /etc/alpine-orkestr/tunc.openrc ]; then
    cp -f /etc/alpine-orkestr/tunc.openrc /etc/init.d/tunc
    chmod 755 /etc/init.d/tunc
    # 容器里 net 由平台提供, 用 net-container 占位
    sed -i 's/^\tneed net$/\tneed net-container/' /etc/init.d/tunc
    rc-update add tunc default >/dev/null 2>&1 || true
fi
# cloudflared 在 token 模式下仍会读 --config 指定的文件, 缺了就起不来
mkdir -p /etc/tunc
if [ ! -f /etc/tunc/config.yml ]; then
    cat > /etc/tunc/config.yml <<'CFG'
# tunc / cloudflared 配置 (由 alpine-orkestr entrypoint 生成)
# token 模式下的 ingress 由 Cloudflare 面板下发, 这里的 ingress 不生效
protocol: quic
ha-connections: 4
loglevel: info
CFG
    chmod 600 /etc/tunc/config.yml
fi
if [ -s /etc/tunc/token ]; then
    log "隧道 Token 已就绪 (tunc)"
else
    warn "未配置隧道 Token (CF_TOKEN/TUNNEL_TOKEN) — tunc 不启动"
fi

# ------------------------------------------------------- 6. 服务注册 ------
rc-update add sshd default >/dev/null 2>&1 || true
rc-update add panel default >/dev/null 2>&1 || true
rc-update add rpxy-l4 default >/dev/null 2>&1 || true
if [ "$SSH_ENABLED" = "false" ]; then
    rc-update del sshd default >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------ 7. 交接 ------
mkdir -p /run/openrc && touch /run/openrc/softlevel
chmod 755 /run/sshd

log "服务: $(rc-status default 2>/dev/null | sed -n 's/^ *\([a-z0-9-]*\) *\[.*/\1/p' | tr '\n' ' ')"
log "启动 OpenRC (busybox init 作 PID1)"

# SHOW_LOG=true 时把关键日志接到 stdout, 便于平台日志面板查看
if [ "$SHOW_LOG" = "true" ]; then
    : > /var/log/tunc.log 2>/dev/null || true
    ( tail -n 20 -F /var/log/tunc.log /var/log/sshd.log /var/log/panel.log 2>/dev/null ) &
fi

exec /sbin/init
