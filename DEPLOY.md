# alpine-orkestr 部署记录

## 当前状态

| 项 | 值 |
|---|---|
| 仓库 | https://github.com/nxcoom/alpine-orkestr |
| 平台 | orkestr.eu (Starter 免费版) |
| 项目 | `alpine-orkestr` (`4bab53b6-99ef-4f16-92e1-de700ce9e54d`) |
| 域名 | https://alpine-orkestr.orkestr.run |
| 线上部署 | `20668cb0` (commit 含 token 修复) |
| 容器端口 | 3000（平台唯一入口，rpxy-l4 监听） |

## 平台实测结论（决定架构的关键事实）

| 探测 | 结果 | 影响 |
|---|---|---|
| 往 443 发 `SSH-2.0-probe` | 边缘回 `400 Bad Request` | 平台端口只有 HTTP，**没有裸 TCP** |
| 节点 IP `:3000` 发 HTTP | 空响应（非 HTTP 反代） | 端口不是直通映射 |
| 容器 `CapEff` | `0000000000000000` | 全部 capability 丢弃 |
| sshd 直接跑 | `chroot("/var/empty"): Operation not permitted` | 必须 `chroot-noop.so` |
| `busybox init` + `::wait:/sbin/openrc default` | 服务全部 started | OpenRC 可用（不需要退到 supervisord） |
| `supervise-daemon` 拉起 sshd | 公钥登录成功 | 监督方式正确 |

## 架构

```
平台 HTTPS 边缘
     │  (只送 HTTP)
     ▼
容器 :3000  rpxy-l4  ← 协议嗅探
     ├── HTTP 请求行 ──→ 127.0.0.1:3001  panel.py
     │                     ├── /            状态页
     │                     ├── /health      平台健康检查
     │                     ├── /api/status  JSON
     │                     └── /ssh         WebSocket → 127.0.0.1:2222
     └── SSH 握手 ─────→ 127.0.0.1:2222  sshd
                          (隧道 tcp://localhost:3000 或未来裸 TCP 入口)

tunc (cloudflared) ──→ Cloudflare 边缘（4 条 QUIC 连接已注册）
/data  ← 主机密钥 / 公钥 / acc.conf / env-seed
```

## 已验证

- [x] 本地镜像构建（192 MB）
- [x] `--cap-drop=ALL` 下 OpenRC 拉起全部服务
- [x] 同一端口 HTTP→面板、SSH→sshd（rpxy 分流）
- [x] WebSocket `/ssh` → sshd 双向桥（收到 `SSH-2.0-OpenSSH_10.0` banner）
- [x] `/data` 持久化（重启后主机密钥指纹不变）
- [x] `acc port` 改端口自动重建 sshd_config + rpxy 配置
- [x] `sshx --port N` 改端口后 panel 自动同步到 rpxy
- [x] tunc 隧道 4 条连接注册成功
- [x] 平台部署 `live`，`https://alpine-orkestr.orkestr.run/` 返回 200
- [x] `wss://alpine-orkestr.orkestr.run/ssh` 经平台 HTTPS 边缘返回 `SSH-2.0-OpenSSH_10.0`
- [x] 线上 tunc 4 条隧道连接注册成功

## 环境变量（平台 Env Vars）

| 变量 | 值 |
|---|---|
| `SSH_PUBLIC_KEY` | `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBbOngF8zJjVVvAlDWjZnGE83jXrt3aDviPCqIIE5Ju6` |
| `SSH_PORT` | `2222` |
| `RPXY_PORT` | `3000` |
| `RPXY_ENABLED` | `1` |
| `SHOW_LOG` | `true` |
| `FILE_PATH` | `/data` |
| `CF_TOKEN` | （Cloudflare Tunnel Token，已配置） |

## SSH 接入的三条路

1. **Cloudflare Tunnel**：CF Zero Trust → Public Hostname，Service 填
   `tcp://localhost:3000`（rpxy 会嗅探出 SSH）或 `tcp://localhost:2222`（直连 sshd）。
   客户端：`cloudflared access tcp --hostname <host> --url localhost:2222`
2. **面板 WebSocket 桥**：`wss://alpine-orkestr.orkestr.run/ssh` 直接是 SSH 字节流
3. **裸 TCP**（平台目前不支持，保留给未来）

## 常用命令

```bash
# 平台侧
export ORKESTR_API_KEY=ork_...
./deploy.sh status
./deploy.sh deploy
./deploy.sh runtime 80

# 容器内
acc status
acc rpxy show
acc port 2223
acc key-add "ssh-ed25519 AAAA..."
acc token <TOKEN>
```

## 已知限制

- 平台 HTTPS 边缘只送 HTTP，**SSH 必须经隧道或 WebSocket**，不能直接 `ssh -p 443`
- 0.25 vCPU / 512 MB：面板用纯 Python 标准库，无 Node，内存占用低
- rpxy-l4 的 HTTP 探测只认 HTTP/1.x 请求行；h2c prior-knowledge 不走 `[protocols.http]`
  （平台边缘到容器是 HTTP/1.1，不影响）
- `supervisor` 已装但未启用（OpenRC 已可用，保留作退路）

## 踩过的坑（平台侧）

1. **项目级 `env_vars` 不注入容器** —— orkestr 的变量是**环境级**的。
   必须 `PATCH /projects/{id}/environments/{env_id}` 设 `env_vars`，
   只设项目级（`PATCH /projects/{id}`）容器里什么都收不到。
   自检方法：entrypoint 打印 `env | sed 's/=.*//'`，日志里看变量名是否齐全。

2. **`/etc/tunc/token` 是 tmpfs** —— 每次部署容器重建都会丢。
   不能只靠 "环境变量变了才写" 的 diff 逻辑，必须每次开机重写。
   同理 `/root/.ssh/authorized_keys` 也要每次从 `/data` 复制。

3. **tunc 用 `TUNC_INSTALL_ROOT` 装到临时根时 `config.yml` 不随二进制走** ——
   镜像里要显式把它复制进 `/etc/tunc/`，否则 cloudflared 报
   `open /etc/tunc/config.yml: no such file`。

4. **`net-container` 必须在 `COPY rootfs` 之后 `rc-update`** ——
   服务文件在 rootfs 里，构建顺序错了就注册不上，所有 `need net-container` 的服务全起不来。

5. **`--virtual .build-deps` 会把同一条 `apk add` 的所有包都收进虚拟包** ——
   `apk del .build-deps` 会连 openssh/openrc/curl 一起删。编译依赖要单独一条装，
   或用具体包名 `apk del gcc musl-dev`。

6. **Alpine 的 `local a=$1 b=$a` 不生效** —— ash 的 `local` 一次求值，
   同一行里引用前面的变量拿到的是空值。要拆成两行。

7. **OpenRC 的 `/sys/fs/cgroup` 只读** —— `mkdir: can't create directory` 是无害噪音，
   不影响服务启动（cgroup 由平台管）。
