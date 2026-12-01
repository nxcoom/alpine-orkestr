#!/usr/bin/env python3
# ============================================================================
#  panel.py — alpine-orkestr 状态面板 + SSH over WebSocket 桥 (纯标准库)
#
#  平台唯一端口 → rpxy-l4 → 本服务 (127.0.0.1:3001)
#
#  路由:
#    /                状态页 (服务状态 / 分流路由 / 隧道 / 日志尾部)
#    /health          健康检查 (纯文本 ok) —— 平台探活走这里
#    /api/status      JSON 状态
#    /ssh             WebSocket → 127.0.0.1:<SSH_PORT> 双向桥
#                     (浏览器终端 / ssh -o ProxyCommand 均可)
#
#  用法: panel.py <listen_port> <ssh_port>
# ============================================================================
import base64
import hashlib
import json
import os
import socket
import subprocess
import sys
import threading
import time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
WS_PATH = "/ssh"
MAX_HEADER = 16 * 1024
ACC = "/usr/local/bin/acc"

SSH_PORT = 2222
LOG_TAIL = {}


# ---------------------------------------------------------------- 工具 ------
def sh(cmd, timeout=4):
    """执行命令, 返回 (rc, stdout)。失败不抛异常。"""
    try:
        p = subprocess.run(cmd, shell=True, capture_output=True, text=True,
                           timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception:
        return 1, ""


def tail(path, n=12):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - 16384))
            data = f.read().decode("utf-8", "replace")
        return "\n".join(data.splitlines()[-n:])
    except OSError:
        return ""


def sshd_config_port():
    """从 sshd_config 读实际监听端口 (用户可能用 sshx 改过)。"""
    try:
        with open("/etc/ssh/sshd_config", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if line.startswith("Port "):
                    p = line.split()[1]
                    if p.isdigit():
                        return int(p)
    except OSError:
        pass
    return None


def watch_sshd_port():
    """sshd_config 的端口变了就重新生成 rpxy 配置 (rpxy 会自动热加载)。

    场景: 用户在容器里跑 `sshx --port N`, 它只改 sshd_config 并重启 sshd,
    不知道 rpxy 的存在 —— 这个线程把 rpxy 的转发目标跟上。
    """
    global SSH_PORT
    last = None
    while True:
        time.sleep(10)
        p = sshd_config_port()
        if not p or p == last:
            continue
        last = p
        if p != SSH_PORT:
            sh("/usr/local/sbin/rpxy-gen")
            SSH_PORT = p
            sys.stderr.write("[panel] sshd 端口变化 → %d, rpxy 配置已同步\n" % p)
            sys.stderr.flush()


def collect_status():
    """采集服务状态 (供页面和 API 共用)。"""
    # rc-status 输出形如: " sshd          [  started 00:00:27 (0) ]"
    rc, sup = sh("rc-status default 2>/dev/null")
    services = []
    for line in sup.splitlines():
        line = line.strip()
        if not line or line.startswith("Runlevel:"):
            continue
        if "[" not in line or "]" not in line:
            continue
        name, _, rest = line.partition("[")
        state = rest.split("]")[0].strip()
        services.append({"name": name.strip(), "state": state})
    _, rpxy_ver = sh("cat /etc/rpxy.version 2>/dev/null")
    _, listen = sh("grep -E '^listen_port' /etc/rpxy/rpxy.toml 2>/dev/null | head -1 | cut -d= -f2")
    _, routes = sh("grep -E '^\\[protocols|^target|^protocol' /etc/rpxy/rpxy.toml 2>/dev/null")
    _, token = sh("[ -s /etc/tunc/token ] && echo SET || echo NONE")
    _, sshd_pid = sh("pgrep -f 'sshd.*[l]istener' | head -1")
    _, uptime = sh("cut -d' ' -f1 /proc/uptime")
    return {
        "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "uptime_s": int(float(uptime.strip() or 0)),
        "services": services,
        "rpxy": {"version": rpxy_ver.strip(), "listen_port": listen.strip(), "routes": routes.strip()},
        "tunnel_token": token.strip(),
        "sshd_running": bool(sshd_pid.strip()),
        "ssh_port": SSH_PORT,
    }


def render_html(st):
    def esc(s):
        return (str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))

    rows = "".join(
        '<tr><td>%s</td><td class="%s">%s</td></tr>'
        % (esc(s["name"]), "ok" if "started" in s["state"] else "bad", esc(s["state"]))
        for s in st["services"]
    ) or '<tr><td colspan="2">(无服务)</td></tr>'

    routes = esc(st["rpxy"]["routes"]).replace("\n", "<br>") or "(未生成)"
    return """<!DOCTYPE html>
<html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>alpine-orkestr</title>
<style>
 body{font:14px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;margin:0;padding:24px;
      background:#0e1116;color:#c9d1d9}
 h1{font-size:17px;margin:0 0 4px} h2{font-size:13px;margin:22px 0 6px;color:#8b949e;
      text-transform:uppercase;letter-spacing:.08em}
 .muted{color:#8b949e} table{border-collapse:collapse;min-width:320px}
 td{padding:3px 16px 3px 0;border-bottom:1px solid #21262d}
 .ok{color:#3fb950} .bad{color:#f85149}
 pre{background:#161b22;border:1px solid #21262d;border-radius:6px;padding:10px;
     overflow:auto;font-size:12px;max-height:260px}
 code{background:#161b22;padding:1px 5px;border-radius:4px}
</style></head><body>
<h1>alpine-orkestr</h1>
<div class="muted">Alpine + OpenRC + rpxy-l4 分流 · %(time)s · 已运行 %(up)s</div>

<h2>服务</h2>
<table>%(rows)s</table>

<h2>分流 (rpxy-l4 %(ver)s · 监听 :%(port)s)</h2>
<pre>%(routes)s</pre>

<h2>SSH</h2>
<div>sshd: <span class="%(sshcls)s">%(sshstate)s</span> · 端口 127.0.0.1:%(sshport)s
 · 隧道 Token: %(token)s</div>
<div class="muted">浏览器终端: 用支持 WebSocket 的 SSH 客户端连 <code>wss://&lt;域名&gt;/ssh</code>；
命令行: <code>ssh -o ProxyCommand="..." root@&lt;域名&gt;</code></div>

<h2>隧道日志</h2>
<pre>%(tunc)s</pre>
<h2>SSH 日志</h2>
<pre>%(sshdlog)s</pre>
<script>setTimeout(function(){location.reload()},15000)</script>
</body></html>""" % {
        "time": esc(st["time"]),
        "up": "%dh%dm" % (st["uptime_s"] // 3600, (st["uptime_s"] % 3600) // 60),
        "rows": rows,
        "ver": esc(st["rpxy"]["version"] or "?"),
        "port": esc(st["rpxy"]["listen_port"] or "?"),
        "routes": routes,
        "sshcls": "ok" if st["sshd_running"] else "bad",
        "sshstate": "运行中" if st["sshd_running"] else "未运行",
        "sshport": esc(st["ssh_port"]),
        "token": esc(st["tunnel_token"]),
        "tunc": esc(tail("/var/log/tunc.log", 12)) or "(空)",
        "sshdlog": esc(tail("/var/log/sshd.log", 10)) or "(空)",
    }


# ------------------------------------------------------------ HTTP 基础 ------
def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        try:
            chunk = sock.recv(n - len(buf))
        except OSError:
            return None
        if not chunk:
            return None
        buf += chunk
    return buf


def read_request(sock):
    data = b""
    while b"\r\n\r\n" not in data and len(data) < MAX_HEADER:
        chunk = sock.recv(4096)
        if not chunk:
            return None, None, None, b""
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    if not lines or len(lines[0].split()) < 2:
        return None, None, None, rest
    parts = lines[0].split()
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, _, v = line.partition(":")
            headers[k.strip().lower()] = v.strip()
    return parts[0], parts[1], headers, rest


def send_response(sock, code, body=b"", ctype="text/plain; charset=utf-8"):
    if isinstance(body, str):
        body = body.encode()
    hdr = ("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n"
           "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
           % (code, "OK" if code == 200 else "Error", ctype, len(body)))
    try:
        sock.sendall(hdr.encode() + body)
    except OSError:
        pass


# --------------------------------------------------------- WebSocket 桥 -----
def ws_frame(sock, opcode, payload=b""):
    ln = len(payload)
    if ln < 126:
        hdr = bytes([0x80 | opcode, ln])
    elif ln < 65536:
        hdr = bytes([0x80 | opcode, 126]) + ln.to_bytes(2, "big")
    else:
        hdr = bytes([0x80 | opcode, 127]) + ln.to_bytes(8, "big")
    sock.sendall(hdr + payload)


def ws_read(sock):
    """读一条完整消息, 返回 (opcode, payload) 或 None。"""
    cur = None
    buf = b""
    while True:
        hdr = recv_exact(sock, 2)
        if hdr is None:
            return None
        b1, b2 = hdr
        fin, op, masked, ln = b1 & 0x80, b1 & 0x0F, b2 & 0x80, b2 & 0x7F
        if ln == 126:
            ext = recv_exact(sock, 2)
            if ext is None:
                return None
            ln = int.from_bytes(ext, "big")
        elif ln == 127:
            ext = recv_exact(sock, 8)
            if ext is None:
                return None
            ln = int.from_bytes(ext, "big")
        mask = recv_exact(sock, 4) if masked else None
        if mask is None and masked:
            return None
        payload = recv_exact(sock, ln) if ln else b""
        if payload is None:
            return None
        if mask:
            payload = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
        if op == 0x8:      # close
            return (0x8, b"")
        if op == 0x9:      # ping → pong
            try:
                ws_frame(sock, 0xA, payload)
            except OSError:
                return None
            continue
        if op == 0xA:
            continue
        if op == 0x0:      # continuation
            buf += payload
            if fin:
                return (cur or 0x2, buf)
            continue
        if fin:
            return (op, payload)
        cur, buf = op, payload


def handle_ws(sock, headers):
    key = headers.get("sec-websocket-key", "")
    if not key:
        send_response(sock, 400, "missing Sec-WebSocket-Key")
        return
    accept = base64.b64encode(
        hashlib.sha1((key + GUID).encode()).digest()).decode()
    try:
        sock.sendall((
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())
    except OSError:
        return

    try:
        tcp = socket.create_connection(("127.0.0.1", SSH_PORT), timeout=10)
        tcp.settimeout(None)
    except OSError as e:
        try:
            ws_frame(sock, 0x8, ("ssh backend unreachable: %s" % e).encode()[:120])
        except OSError:
            pass
        return

    stop = threading.Event()

    def up():   # ws → tcp
        try:
            while not stop.is_set():
                msg = ws_read(sock)
                if msg is None:
                    break
                op, payload = msg
                if op == 0x8:
                    break
                if payload:
                    tcp.sendall(payload)
        except OSError:
            pass
        finally:
            stop.set()
            try:
                tcp.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    def down():  # tcp → ws
        try:
            while not stop.is_set():
                data = tcp.recv(65536)
                if not data:
                    break
                ws_frame(sock, 0x2, data)
        except OSError:
            pass
        finally:
            stop.set()
            try:
                ws_frame(sock, 0x8, b"")
            except OSError:
                pass

    t1 = threading.Thread(target=up, daemon=True)
    t2 = threading.Thread(target=down, daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join(timeout=5)
    for s in (tcp, sock):
        try:
            s.close()
        except OSError:
            pass


# ---------------------------------------------------------------- 连接 ------
def handle_conn(sock):
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    try:
        method, path, headers, _rest = read_request(sock)
        if method is None:
            return
        path = path.split("?", 1)[0]
        if "websocket" in headers.get("upgrade", "").lower():
            if path != WS_PATH:
                send_response(sock, 404, "websocket only at %s" % WS_PATH)
            else:
                handle_ws(sock, headers)
            return
        if path in ("/health", "/healthz", "/ready"):
            send_response(sock, 200, "ok")
            return
        if path == "/api/status":
            send_response(sock, 200, json.dumps(collect_status(), ensure_ascii=False),
                          "application/json; charset=utf-8")
            return
        if path in ("/", "/index.html"):
            send_response(sock, 200, render_html(collect_status()),
                          "text/html; charset=utf-8")
            return
        send_response(sock, 404, "not found")
    except Exception as e:  # 面板不能因为单连接异常退出
        try:
            send_response(sock, 500, "error: %s" % e)
        except Exception:
            pass
    finally:
        try:
            sock.close()
        except OSError:
            pass


def main():
    global SSH_PORT
    if len(sys.argv) < 3:
        sys.stderr.write("usage: panel.py <listen_port> <ssh_port>\n")
        sys.exit(2)
    port, SSH_PORT = int(sys.argv[1]), int(sys.argv[2])

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(64)
    sys.stderr.write("[panel] listening 127.0.0.1:%d (ssh bridge → 127.0.0.1:%d)\n"
                     % (port, SSH_PORT))
    sys.stderr.flush()
    threading.Thread(target=watch_sshd_port, daemon=True).start()
    while True:
        try:
            conn, _ = srv.accept()
        except OSError:
            continue
        threading.Thread(target=handle_conn, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
