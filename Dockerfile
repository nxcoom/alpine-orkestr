# ============================================================================
#  alpine-orkestr — orkestr.eu 容器平台用的 Alpine 运行镜像
#
#  init    : busybox init (PID1) → OpenRC (supervise-daemon 监督各服务)
#  分流    : rust-rpxy-l4 监听平台唯一端口, 按协议嗅探分发
#            SSH → 127.0.0.1:2222 · HTTP → 127.0.0.1:3000 (面板/状态页)
#  集成    : sshx (SSH 一键配置) / tunc (Cloudflare Tunnel) 官方脚本
#  持久化  : /data (平台数据卷; 不可写时回退 /var/lib/alpine-orkestr)
#
#  平台环境变量 (orkestr 项目 Env Vars):
#    SSH_PORT / SSH_PUBLIC_KEY / SSH_PASSWORD / SSH_ENABLED
#    CF_TOKEN (或 TUNNEL_TOKEN) / SHOW_LOG / FILE_PATH
#    ADMIN_USER / ADMIN_PASSWORD / RPXY_ENABLED / RPXY_PORT
#    TUNNEL_INGRESS_* (tunc 命名隧道 ingress)
#
#  构建: docker build -t ghcr.io/nxcoom/alpine-orkestr:latest .
# ============================================================================
FROM alpine:3.22

ARG TARGETARCH
ARG SSHPX_URL=https://sb.vir.kdns.fr/sh/ssh.sh
ARG TUNC_URL=https://tun.uvn.kdns.fr/tunc.sh
ARG RPXY_VER=0.2.5

LABEL org.opencontainers.image.title="alpine-orkestr" \
      org.opencontainers.image.description="Alpine + OpenRC + rpxy-l4 分流 + sshx/tunc (orkestr.eu)" \
      org.opencontainers.image.licenses="MIT"

ENV SSH_ENABLED=true \
    SSH_PORT=2222 \
    SHOW_LOG=true \
    RPXY_ENABLED=1 \
    RPXY_PORT=3000 \
    TZ=UTC

# ---- 基础包 + sshd 特权分离兼容层 ------------------------------------------
# orkestr / rootless Podman / 收紧的 k8s 会丢弃 CAP_SYS_CHROOT / SETGID / SETUID,
# OpenSSH 9.8+ 的 sshd-auth 在 preauth 阶段 chroot+setresuid 失败 → sshd 在监听
# 但任何公钥都登录不了。本垫片把这些失败降级 (capability 完整时不干预)。
#
# 注意: 所有 apk 操作合并到同一层 —— 分多次 apk 会在网络抖动时重复拉索引失败。
# ---- 基础包 + sshd 特权分离兼容层 ------------------------------------------
# orkestr / rootless Podman / 收紧的 k8s 会丢弃 CAP_SYS_CHROOT / SETGID / SETUID,
# OpenSSH 9.8+ 的 sshd-auth 在 preauth 阶段 chroot+setresuid 失败 → sshd 在监听
# 但任何公钥都登录不了。本垫片把这些失败降级 (capability 完整时不干预)。
#
# 兼容层: amd64 用仓库内预编译的 musl .so (构建期不必装 gcc, 省 ~200MB 下载);
#         arm64 现场编译 (Alpine 的 gcc 是原生工具链)。
COPY scripts/chroot-noop.c /tmp/chroot-noop.c
COPY scripts/chroot-noop-x86_64.so /tmp/chroot-noop-x86_64.so
RUN set -e; \
    # apk 索引偶发 IO ERROR / 挂起 (CDN 抖动) — 每次尝试都限时, 超时换源重来
    apk_try() { \
        local src="$1"; shift; \
        sed -i "s#^https\?://[^ ]*/alpine/#${src}/alpine/#" /etc/apk/repositories; \
        echo "apk 源: $src"; \
        timeout 240 "$@" && return 0; \
        echo "apk 失败/超时, 换源重试"; \
        return 1; \
    }; \
    PKGS="openrc bash curl ca-certificates tzdata \
          openssh openssh-client python3 supervisor \
          procps iproute2 net-tools ncurses-terminfo-base tar gzip xz socat"; \
    ok=0; \
    for src in https://mirrors.edge.kernel.org https://dl-cdn.alpinelinux.org https://mirror.leaseweb.com; do \
        if apk_try "$src" apk add --no-cache $PKGS; then ok=1; break; fi; \
    done; \
    [ "$ok" = 1 ] || { echo "所有 apk 源均失败"; exit 1; }; \
    if [ "$TARGETARCH" = "amd64" ] || [ -z "$TARGETARCH" ]; then \
        install -m 755 /tmp/chroot-noop-x86_64.so /usr/local/lib/chroot-noop.so; \
    else \
        apk add --no-cache gcc musl-dev; \
        gcc -shared -fPIC -Os -o /usr/local/lib/chroot-noop.so /tmp/chroot-noop.c -ldl; \
        apk del gcc musl-dev; \
    fi; \
    rm -f /tmp/chroot-noop.c /tmp/chroot-noop-x86_64.so; \
    test -f /usr/local/lib/chroot-noop.so; \
    command -v curl >/dev/null; \
    command -v sshd >/dev/null; \
    mkdir -p /run/openrc /run/sshd /var/log /data

# 容器里 OpenRC 不做挂载/设备/时钟同步那套 (net-container 由 rootfs 提供)
RUN sed -i 's/^#rc_sys=""/rc_sys="docker"/' /etc/rc.conf \
 && for s in devfs mdev hwdrivers modules sysfs cgroups swclock bootmisc hostname \
              dmesg sysctl loopback mount-ro killprocs savecache; do \
        rm -f /etc/runlevels/*/"$s"; \
    done \
 && rc-update add net-container default 2>/dev/null || true

# ---- rpxy-l4 (L4 协议分流; R2 优先, GitHub Releases 回退) -------------------
RUN set -e; \
    tmp=/tmp/rpxy-l4.bin; \
    case "$TARGETARCH" in \
        arm64) triple=aarch64-unknown-linux-musl; sub=/arm64 ;; \
        *)     triple=x86_64-unknown-linux-musl;  sub= ;; \
    esac; \
    if curl -fsSL --retry 2 --connect-timeout 20 -o "$tmp" "https://aclclouds.vuvu.kdns.fr/acc/rpxy${sub}/rpxy-l4" \
       && [ "$(od -An -tx1 -N4 "$tmp" | tr -d ' \n')" = "7f454c46" ]; then \
        echo "rpxy-l4: from R2"; \
    else \
        echo "rpxy-l4: GitHub $RPXY_VER"; \
        curl -fsSL --retry 3 --connect-timeout 20 -o /tmp/rpxy.tgz \
             "https://github.com/junkurihara/rust-rpxy-l4/releases/download/${RPXY_VER}/rpxy-l4-${triple}.tar.gz"; \
        mkdir -p /tmp/rpxyx; tar -xzf /tmp/rpxy.tgz -C /tmp/rpxyx; \
        f=$(find /tmp/rpxyx -type f -name 'rpxy-l4*' | head -1); \
        cp "$f" "$tmp"; rm -rf /tmp/rpxyx /tmp/rpxy.tgz; \
        [ "$(od -An -tx1 -N4 "$tmp" | tr -d ' \n')" = "7f454c46" ]; \
    fi; \
    install -m 755 "$tmp" /usr/local/bin/rpxy-l4; rm -f "$tmp"; \
    /usr/local/bin/rpxy-l4 --version 2>/dev/null | head -1 || true; \
    echo "$RPXY_VER" > /etc/rpxy.version

# ---- 平台集成脚本 (构建期固化, 运行时 acc update 可刷新) -------------------
ADD $SSHPX_URL /usr/local/bin/sshx
ADD $TUNC_URL /etc/alpine-orkestr/tunc-install.sh
RUN chmod 755 /usr/local/bin/sshx /etc/alpine-orkestr/tunc-install.sh \
 && bash -n /usr/local/bin/sshx \
 && sh -n /etc/alpine-orkestr/tunc-install.sh \
 && mkdir -p /usr/local/lib/tunc /etc/tunc /var/log

# tunc: 用测试根目录装一遍, 把 cloudflared 二进制 + 管理器 + OpenRC 服务文件
# 全部固化进镜像 (开机零下载)。运行时由 acc bootstrap 装到 /etc/init.d。
RUN set -e; \
    TUNC_INSTALL_ROOT=/tmp/troot TUNC_INIT=openrc \
      sh /etc/alpine-orkestr/tunc-install.sh --token build-placeholder --no-start >/dev/null 2>&1; \
    cp /tmp/troot/usr/local/lib/tunc/tunc /usr/local/lib/tunc/tunc; \
    [ -f /tmp/troot/usr/local/lib/tunc/VERSION ] && cp /tmp/troot/usr/local/lib/tunc/VERSION /usr/local/lib/tunc/VERSION; \
    cp /tmp/troot/usr/local/bin/tunc /usr/local/bin/tunc; \
    sed -e 's#/tmp/troot##g' /tmp/troot/etc/init.d/tunc > /etc/alpine-orkestr/tunc.openrc; \
    # cloudflared 的 config.yml 必须一起进镜像 (token 模式下它仍会读这个文件) \
    cp /tmp/troot/etc/tunc/config.yml /etc/tunc/config.yml 2>/dev/null || true; \
    rm -rf /tmp/troot; \
    chmod 755 /usr/local/lib/tunc/tunc /usr/local/bin/tunc /etc/alpine-orkestr/tunc.openrc; \
    /usr/local/lib/tunc/tunc --version | head -1

# ---- rootfs ---------------------------------------------------------------
COPY rootfs/ /
COPY scripts/panel.py /usr/local/bin/panel.py

COPY scripts/acc /usr/local/bin/acc
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh

RUN chmod 755 /usr/local/bin/acc /usr/local/bin/entrypoint.sh \
              /usr/local/bin/panel.py \
              /usr/local/sbin/rpxy-gen /usr/local/sbin/seed-env /usr/local/sbin/sshd-gen \
              /etc/init.d/sshd /etc/init.d/panel /etc/init.d/rpxy-l4 /etc/init.d/net-container \
 && bash -n /usr/local/bin/acc \
 && sh -n /usr/local/bin/entrypoint.sh \
 && python3 -m py_compile /usr/local/bin/panel.py \
 && sh -n /usr/local/sbin/rpxy-gen /usr/local/sbin/seed-env /usr/local/sbin/sshd-gen \
 && sh -n /etc/init.d/sshd \
 && sh -n /etc/init.d/panel \
 && sh -n /etc/init.d/rpxy-l4 \
 && sh -n /etc/init.d/net-container \
 && rc-update add net-container default

# SSH host key 不进镜像 (公开镜像共享私钥是事故), 首次开机生成并存 /data
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=6s --start-period=30s --retries=3 \
  CMD /usr/local/bin/acc health >/dev/null 2>&1 || exit 1

WORKDIR /root
# busybox init 作 PID1: entrypoint 先做环境播种, 再 exec init
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
