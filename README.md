# alpine-orkestr

[orkestr.eu](https://orkestr.eu) 容器平台用的 **Alpine 运行镜像**：
busybox init + **OpenRC** 管服务，**rust-rpxy-l4** 在平台唯一端口上做 L4 协议分流，
内置 **sshx**（SSH 一键配置）与 **tunc**（Cloudflare Tunnel）两个平台脚本。

```
平台唯一端口 :3000 (orkestr 的 HTTP 入口)
        │
   rpxy-l4 协议嗅探
        ├─ HTTP 请求行 ──→ 127.0.0.1:3001  panel (状态页 + SSH over WebSocket)
        ├─ SSH 握手 ────→ 127.0.0.1:2222  sshd
        └─ 其它 ────────→ 127.0.0.1:3001  panel (兜底 404)

   tunc (cloudflared) ──→ Cloudflare 边缘 (入口在 CF 侧配, 可把 TCP 直送 127.0.0.1:2222)
   数据卷 /data · 日志 /var/log
```

## 为什么这样设计

orkestr 给每个项目**只开一个 HTTP(S) 入口**（Cloudflare 边缘终结 TLS）。实测把
`SSH-2.0-probe` 发到 443 会拿到边缘的 `400 Bad Request`，所以**平台端口上没有裸 TCP**，
SSH 不可能直接落在平台端口上。rpxy-l4 的作用是在**容器内**做分流：

- 平台 HTTP 流量 → 面板（一个正常的 Web 服务，平台健康检查能过）
- 任何能把**裸 TCP** 送到容器端口的入口（tunc 隧道的 `tcp://localhost:3000`、
  或平台将来放开 TCP 端口）→ 同一端口上 SSH / TLS / SOCKS5 自动识别分流

这样"只开一个端口"的两条通道（Web 与 SSH）共用一个监听，加协议就加
`[protocols.*]` 段，不用改平台配置。

## 平台限制（实测）

| 项 | 结论 |
|---|---|
| 入口 | 只有 HTTPS（443，Cloudflare 边缘）。裸 TCP 到 443 返回 `400 Bad Request` |
| 容器 capability | **全部丢弃**（`CapEff=0`）。sshd 直接跑会 `chroot("/var/empty"): Operation not permitted` |
| 解决 | 镜像内编译 `chroot-noop.so`，经 `/etc/conf.d/sshd` 的 `LD_PRELOAD` 只注入 sshd 进程树 |
| 持久化 | 平台保留 data volume；本镜像统一用 `/data`，不可写时回退 `/var/lib/alpine-orkestr` |
| 内存/CPU | Starter 0.25 vCPU / 512 MB，镜像按低内存设计（无 Node、面板纯 Python 标准库） |

## 环境变量

平台 **Env Vars** 里的变量每次部署注入容器；镜像只在**取值变化时**才覆盖容器内配置
（`/data/etc/env-seed` 记录上次播种值），所以在容器里用 `sshx`/`tunc`/`acc` 改的设置不会被部署冲掉。

| 变量 | 默认 | 说明 |
|---|---|---|
| `SSH_PORT` | `2222` | sshd 端口（分流模式下只监听 `127.0.0.1`） |
| `SSH_ENABLED` | `true` | `false` 时 sshd 不随开机启动 |
| `SSH_PUBLIC_KEY` | — | root 登录公钥，逗号或换行分隔多个 |
| `SSH_PASSWORD` | — | 设置后开启密码登录（`PasswordAuthentication yes`） |
| `CF_TOKEN` / `TUNNEL_TOKEN` | — | Cloudflare Tunnel Token；支持整串 `cloudflared.exe service install eyJ...` |
| `RPXY_PORT` | `3000` | rpxy-l4 监听端口 = 平台映射的容器端口 |
| `RPXY_ENABLED` | `1` | `0` 时关掉分流：面板直接监听平台端口，sshd 监听全部地址 |
| `PANEL_PORT` | `3001` | 面板回环端口（rpxy 把 HTTP 转到这里） |
| `SHOW_LOG` | `true` | 把 sshd/tunc/panel 日志接到容器 stdout（平台日志面板可见） |
| `FILE_PATH` | `/data` | 数据目录（主机密钥、公钥、acc 配置、tunnel token 记录） |
| `ADMIN_USER` | `admin` | 面板展示用管理员名 |
| `ADMIN_PASSWORD` | — | 面板展示用（面板本身无登录，靠平台域名/隧道访问控制） |

## 数据目录 `/data`

```
/data/
├── etc/
│   ├── acc.conf          运行期配置（SSH_PORT/RPXY_* 等，acc 命令会改这里）
│   ├── authorized_keys   公钥（sshd 启动时复制到 /root/.ssh）
│   ├── ssh-password      密码登录口令（0600）
│   ├── env-seed          上次播种的平台变量快照（用于判断是否覆盖）
│   └── tunnel-token      隧道 token 副本（/etc/tunc/token 是实际生效位置）
└── ssh/
    └── ssh_host_*_key    主机密钥（容器重建后指纹不变）
```

**主机密钥不写进镜像** —— 公开镜像里带私钥等于所有人共享同一指纹，首次开机现生成并存 `/data`。

## 服务（OpenRC）

| 服务 | 作用 | 端口 |
|---|---|---|
| `sshd` | OpenSSH（`supervise-daemon` 监督，前台 `-D`） | `127.0.0.1:2222` |
| `panel` | 状态页 + SSH over WebSocket 桥（纯 Python 标准库） | `127.0.0.1:3001` |
| `rpxy-l4` | L4 协议分流 | `0.0.0.0:3000`（平台端口） |
| `tunc` | Cloudflare Tunnel（有 token 才真正连上） | 出站 |

```bash
rc-status default              # 总览
rc-service rpxy-l4 restart     # 单个服务
tail -f /var/log/rpxy-l4.out.log
```

## acc 管理台

```bash
acc                     # 交互菜单
acc status              # 服务总览
acc health              # 健康检查 (exit 0 = 正常)
acc start|stop|restart <sshd|panel|rpxy-l4|tunc|all>
acc log <服务> [行数]    # 看日志
acc follow <服务>        # 跟踪日志
acc port <端口>          # 改 sshd 端口（自动重建 rpxy 配置并重启）
acc rpxy on|off|conf|show
acc key-add [公钥] · acc key-list · acc key-del <序号> · acc key-reset
acc token [TOKEN]       # 隧道 token
acc info                # 容器信息
acc update [force]      # 从上游刷新 sshx / tunc
acc ssh · acc tunnel    # 进 sshx / tunc 交互菜单
```

## 怎么连 SSH

平台端口只送 HTTP，所以 SSH 有三条路：

1. **Cloudflare Tunnel（推荐）**
   CF Zero Trust → Tunnel 里加 Public Hostname，Service 填 `tcp://localhost:2222`
   （或指向 rpxy：`tcp://localhost:3000`，rpxy 会嗅探出 SSH）。
   客户端：`cloudflared access tcp --hostname ssh.example.com --url localhost:2222`

2. **面板的 WebSocket 桥**
   面板 `/ssh` 是标准 WebSocket → `127.0.0.1:2222` 的双向桥。
   任何支持 WS 传输的 SSH 客户端（如 webssh 类前端、自写 ProxyCommand）都能用：

   ```bash
   # 极简 ProxyCommand 思路：把 stdin/stdout 接 WS 二进制帧
   ssh -o ProxyCommand='python3 wssh-client.py --host box.orkestr.run --path /ssh' root@box
   ```

3. **裸 TCP 入口**（如果平台将来放开端口映射）
   直接 `ssh -p <映射端口> root@<主机>`，rpxy-l4 会识别 SSH 并转给 sshd。

## 构建 / 部署

```bash
docker build -t ghcr.io/nxcoom/alpine-orkestr:latest .
```

orkestr 是**从 Git 仓库构建**的（不支持直接指定镜像），所以：

```bash
git push origin main        # 平台 webhook 自动部署
# 或在控制台点 Deploy / 用 API:
curl -X POST "https://api.orkestr.eu/api/v1/projects/$PID/deployments" \
     -H "Authorization: Bearer $ORKESTR_API_KEY"
```

首次部署后在项目 Env Vars 里补 `SSH_PUBLIC_KEY` / `CF_TOKEN`，再 Redeploy。

## 构建期已固化，开机零下载

- `cloudflared`（tunc 用的二进制）+ tunc 管理器 + OpenRC 服务文件
- `rpxy-l4`（R2 直出裸二进制优先，GitHub Releases 回退）
- `sshx`（上游 `ssh.sh`）
- `chroot-noop.so`（capability 兼容层，编译期生成，不带 gcc 进最终镜像）

`acc update` 可在运行期重新拉取 sshx / tunc，不需要重建镜像。
