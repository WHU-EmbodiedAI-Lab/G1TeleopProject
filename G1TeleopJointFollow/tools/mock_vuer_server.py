#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""mock_vuer_server.py —— 假的机器人端 vuer 服务，用来在没有机器人的情况下联调 visionOS App。

它复刻 xr_teleoperate 里 vuer==0.0.60 的行为：
  · wss（自签名证书，和 televuer 一样）
  · 裸 WebSocket + msgpack 二进制帧（不是 socket.io）
  · 下行：每帧一条 UPSERT，data.nodes 里放 tag="ImageBackground" 的节点，
          src 是裸 JPEG 字节（单目 640x480，对应 cam_config 的 head_camera）
  · 上行：解析 HAND_MOVE / CAMERA_MOVE，按 televuer.py 的切法取值，
          打印真实帧率、带宽、腕部位姿，验证 App 侧编码是否合规

用法：
    python3 tools/mock_vuer_server.py                    # 监听 0.0.0.0:8012
    python3 tools/mock_vuer_server.py --port 8012 --fps 30
    python3 tools/mock_vuer_server.py --plain            # 不开 TLS（ws://）

只依赖标准库 + Pillow（画测试图案）。msgpack 也是本文件里自带的精简实现，
所以不需要 pip install 任何东西。
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import os
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time

try:
    from PIL import Image, ImageDraw
except ImportError:  # pragma: no cover
    Image = None

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
FLV, JOINT_COUNT = 400, 25


# ───────────────────────────── msgpack（精简版） ─────────────────────────────

def mp_pack(obj) -> bytes:
    if obj is None:
        return b"\xc0"
    if obj is True:
        return b"\xc3"
    if obj is False:
        return b"\xc2"
    if isinstance(obj, int):
        if 0 <= obj < 0x80:
            return struct.pack("B", obj)
        if -32 <= obj < 0:
            return struct.pack("b", obj)
        if 0 <= obj <= 0xFF:
            return b"\xcc" + struct.pack("B", obj)
        if 0 <= obj <= 0xFFFF:
            return b"\xcd" + struct.pack(">H", obj)
        return b"\xd3" + struct.pack(">q", obj)
    if isinstance(obj, float):
        return b"\xcb" + struct.pack(">d", obj)
    if isinstance(obj, str):
        raw = obj.encode()
        n = len(raw)
        if n < 32:
            return struct.pack("B", 0xA0 | n) + raw
        if n < 256:
            return b"\xd9" + struct.pack("B", n) + raw
        return b"\xda" + struct.pack(">H", n) + raw
    if isinstance(obj, (bytes, bytearray)):
        n = len(obj)
        if n < 256:
            return b"\xc4" + struct.pack("B", n) + bytes(obj)
        if n < 65536:
            return b"\xc5" + struct.pack(">H", n) + bytes(obj)
        return b"\xc6" + struct.pack(">I", n) + bytes(obj)
    if isinstance(obj, (list, tuple)):
        n = len(obj)
        head = (struct.pack("B", 0x90 | n) if n < 16
                else b"\xdc" + struct.pack(">H", n) if n < 65536
                else b"\xdd" + struct.pack(">I", n))
        return head + b"".join(mp_pack(v) for v in obj)
    if isinstance(obj, dict):
        n = len(obj)
        head = (struct.pack("B", 0x80 | n) if n < 16
                else b"\xde" + struct.pack(">H", n) if n < 65536
                else b"\xdf" + struct.pack(">I", n))
        return head + b"".join(mp_pack(k) + mp_pack(v) for k, v in obj.items())
    raise TypeError(f"不能打包 {type(obj)}")


class _Reader:
    def __init__(self, data: bytes):
        self.d = data
        self.i = 0

    def byte(self) -> int:
        b = self.d[self.i]
        self.i += 1
        return b

    def take(self, n: int) -> bytes:
        v = self.d[self.i:self.i + n]
        if len(v) != n:
            raise ValueError("truncated")
        self.i += n
        return v

    def uint(self, n: int) -> int:
        return int.from_bytes(self.take(n), "big")

    def value(self):
        t = self.byte()
        if t <= 0x7F:
            return t
        if t >= 0xE0:
            return t - 0x100
        if 0x80 <= t <= 0x8F:
            return {self.value(): self.value() for _ in range(t & 0x0F)}
        if 0x90 <= t <= 0x9F:
            return [self.value() for _ in range(t & 0x0F)]
        if 0xA0 <= t <= 0xBF:
            return self.take(t & 0x1F).decode()
        if t == 0xC0:
            return None
        if t == 0xC2:
            return False
        if t == 0xC3:
            return True
        if t == 0xC4:
            return self.take(self.uint(1))
        if t == 0xC5:
            return self.take(self.uint(2))
        if t == 0xC6:
            return self.take(self.uint(4))
        if t == 0xCA:
            return struct.unpack(">f", self.take(4))[0]
        if t == 0xCB:
            return struct.unpack(">d", self.take(8))[0]
        if t == 0xCC:
            return self.uint(1)
        if t == 0xCD:
            return self.uint(2)
        if t == 0xCE:
            return self.uint(4)
        if t == 0xCF:
            return self.uint(8)
        if t == 0xD0:
            return struct.unpack(">b", self.take(1))[0]
        if t == 0xD1:
            return struct.unpack(">h", self.take(2))[0]
        if t == 0xD2:
            return struct.unpack(">i", self.take(4))[0]
        if t == 0xD3:
            return struct.unpack(">q", self.take(8))[0]
        if t == 0xD9:
            return self.take(self.uint(1)).decode()
        if t == 0xDA:
            return self.take(self.uint(2)).decode()
        if t == 0xDB:
            return self.take(self.uint(4)).decode()
        if t == 0xDC:
            return [self.value() for _ in range(self.uint(2))]
        if t == 0xDD:
            return [self.value() for _ in range(self.uint(4))]
        if t == 0xDE:
            return {self.value(): self.value() for _ in range(self.uint(2))}
        if t == 0xDF:
            return {self.value(): self.value() for _ in range(self.uint(4))}
        raise ValueError(f"unsupported tag 0x{t:02x}")


def mp_unpack(data: bytes):
    return _Reader(data).value()


# ───────────────────────────── WebSocket ─────────────────────────────

def ws_handshake(conn: socket.socket) -> bool:
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            return False
        data += chunk
    headers = {}
    for line in data.split(b"\r\n")[1:]:
        if b":" in line:
            k, v = line.split(b":", 1)
            headers[k.strip().lower()] = v.strip()
    key = headers.get(b"sec-websocket-key")
    if key is None:
        return False
    accept = base64.b64encode(hashlib.sha1(key + GUID.encode()).digest())
    conn.sendall(
        b"HTTP/1.1 101 Switching Protocols\r\n"
        b"Upgrade: websocket\r\n"
        b"Connection: Upgrade\r\n"
        b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n"
    )
    return True


def ws_send(conn: socket.socket, payload: bytes, opcode: int = 0x2):
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header += struct.pack(">H", n)
    else:
        header.append(127)
        header += struct.pack(">Q", n)
    conn.sendall(bytes(header) + payload)


def ws_recv(conn: socket.socket):
    """返回 (opcode, payload)，连接关闭返回 (None, b"")"""
    b1 = _recv_exact(conn, 2)
    if not b1:
        return None, b""
    opcode = b1[0] & 0x0F
    masked = b1[1] & 0x80
    n = b1[1] & 0x7F
    if n == 126:
        n = struct.unpack(">H", _recv_exact(conn, 2))[0]
    elif n == 127:
        n = struct.unpack(">Q", _recv_exact(conn, 8))[0]
    mask = _recv_exact(conn, 4) if masked else b"\x00\x00\x00\x00"
    payload = _recv_exact(conn, n) if n else b""
    if masked:
        payload = bytes(payload[i] ^ mask[i % 4] for i in range(len(payload)))
    return opcode, payload


def _recv_exact(conn: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return b""
        buf += chunk
    return buf


# ───────────────────────────── 测试画面 ─────────────────────────────

def make_jpeg(index: int, w: int = 640, h: int = 480, quality: int = 80) -> bytes:
    if Image is None:
        # 没有 Pillow 时退化成一条 1x1 黑图，只验证协议
        return base64.b64decode(
            "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a"
            "HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAA"
            "AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q=="
        )
    img = Image.new("RGB", (w, h), (18, 22, 28))
    d = ImageDraw.Draw(img)
    # 移动的色块，肉眼可判断图传是否卡住
    x = int((index * 7) % (w - 120))
    d.rectangle([x, h // 2 - 60, x + 120, h // 2 + 60], fill=(51, 112, 70))
    d.ellipse([w // 2 - 40, 40, w // 2 + 40, 120], outline=(240, 200, 90), width=4)
    d.text((16, 16), f"mock vuer  frame {index}", fill=(230, 235, 240))
    d.text((16, h - 30), "640x480 @ 30fps  head_camera(mono)", fill=(150, 160, 170))
    for gx in range(0, w, 80):
        d.line([gx, 0, gx, h], fill=(28, 34, 42))
    for gy in range(0, h, 80):
        d.line([0, gy, w, gy], fill=(28, 34, 42))
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=quality)
    return buf.getvalue()


# ───────────────────────────── 会话 ─────────────────────────────

class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.hand_frames = 0
        self.cam_frames = 0
        self.bytes_in = 0
        self.last_left_wrist = None
        self.bad = 0

    def bump_hand(self, n: int, wrist):
        with self.lock:
            self.hand_frames += 1
            self.bytes_in += n
            self.last_left_wrist = wrist


def check_pose_layout(poses) -> str:
    """按 televuer.py 的切法检查 25x16 布局是否合法。

    on_hand_move 的做法：
        arm_pose = hand_data[0:16]          → 必须是合法 SE(3)（旋转正交、det≈1）
        pos[i]   = hand_data[i*16+12:+15]   → 必须是有限数
    """
    import math
    m = poses[0:16]
    r = [[m[0], m[4], m[8]], [m[1], m[5], m[9]], [m[2], m[6], m[10]]]
    det = (r[0][0] * (r[1][1] * r[2][2] - r[1][2] * r[2][1])
           - r[0][1] * (r[1][0] * r[2][2] - r[1][2] * r[2][0])
           + r[0][2] * (r[1][0] * r[2][1] - r[1][1] * r[2][0]))
    if not math.isfinite(det) or abs(det - 1.0) > 1e-2:
        return f"腕部旋转 det={det:.4f}（应≈1）"
    for i in range(JOINT_COUNT):
        x, y, z = poses[i * 16 + 12], poses[i * 16 + 13], poses[i * 16 + 14]
        if not all(map(math.isfinite, (x, y, z))):
            return f"关节 {i} 位置不是有限数"
    return ""


def serve_client(conn: socket.socket, addr, fps: float, stats: Stats, quiet: bool):
    if not ws_handshake(conn):
        conn.close()
        return
    print(f"[+] 客户端接入 {addr[0]}:{addr[1]}")

    # 真服务端连上先发一条 INIT
    ws_send(conn, mp_pack({"etype": "Init", "ts": time.time()}))

    stop = threading.Event()

    def tx():
        i = 0
        period = 1.0 / fps
        next_at = time.time()
        while not stop.is_set():
            jpeg = make_jpeg(i)
            node = {
                "tag": "ImageBackground",
                "key": "background-mono",
                "src": jpeg,
                "aspect": 640 / 480,
                "height": 1.4,
                "distanceToCamera": 0.8,
                "layers": 1,
                "format": "jpeg",
                "quality": 80,
                "interpolate": True,
            }
            msg = {"etype": "UPSERT", "ts": time.time(),
                   "data": {"nodes": [node], "to": "bgChildren"}}
            try:
                ws_send(conn, mp_pack(msg))
            except OSError:
                stop.set()
                return
            i += 1
            next_at += period
            time.sleep(max(0.0, next_at - time.time()))

    t = threading.Thread(target=tx, daemon=True)
    t.start()

    last_report = time.time()
    frames_at_report = 0
    bytes_at_report = 0   # 本窗口内 HAND_MOVE 的累计字节，用于算真实平均帧大小
    try:
        while not stop.is_set():
            opcode, payload = ws_recv(conn)
            if opcode is None or opcode == 0x8:
                break
            if opcode == 0x9:  # ping
                ws_send(conn, payload, opcode=0xA)
                continue
            if opcode not in (0x1, 0x2):
                continue
            try:
                msg = mp_unpack(payload)
            except Exception as exc:  # noqa: BLE001
                with stats.lock:
                    stats.bad += 1
                print(f"[!] msgpack 解析失败：{exc}")
                continue

            etype = msg.get("etype") if isinstance(msg, dict) else None
            if etype == "HAND_MOVE":
                left = msg.get("value", {}).get("left", [])
                right = msg.get("value", {}).get("right", [])
                if len(left) != FLV or len(right) != FLV:
                    print(f"[!] 长度不对：left={len(left)} right={len(right)}（应为 {FLV}）")
                    with stats.lock:
                        stats.bad += 1
                    continue
                wrist = (left[12], left[13], left[14])
                problem = check_pose_layout(left)
                if problem:
                    print(f"\n[!] 位姿布局异常：{problem}")
                    with stats.lock:
                        stats.bad += 1
                stats.bump_hand(len(payload), wrist)
                frames_at_report += 1
                bytes_at_report += len(payload)
            elif etype == "CAMERA_MOVE":
                stats.cam_frames += 1

            now = time.time()
            if now - last_report >= 1.0:
                dt = now - last_report
                with stats.lock:
                    total = stats.hand_frames
                    wrist = stats.last_left_wrist
                    bad = stats.bad
                rate = frames_at_report / dt
                cam = stats.cam_frames
                # 平均帧大小按本窗口内 HAND_MOVE 实际字节算，不能用「最近一条」payload
                avg_kb = (bytes_at_report / frames_at_report / 1024) if frames_at_report else 0.0
                line = (f"\r[HAND_MOVE] {rate:5.1f} Hz  累计 {total:6d}  "
                        f"上行 {avg_kb:5.2f} KB/帧 ({avg_kb * rate:6.1f} KB/s)  "
                        f"CAMERA_MOVE {cam:5d}  异常 {bad}  ")
                if wrist:
                    line += f"左腕 ({wrist[0]:+.3f}, {wrist[1]:+.3f}, {wrist[2]:+.3f})"
                sys.stdout.write(line)
                sys.stdout.flush()
                frames_at_report = 0
                bytes_at_report = 0
                last_report = now
    except OSError:
        pass
    finally:
        stop.set()
        try:
            conn.close()
        except OSError:
            pass
        print(f"\n[-] 客户端断开 {addr[0]}")


# ───────────────────────────── TLS ─────────────────────────────

def ensure_cert(cert: str, key: str):
    if os.path.exists(cert) and os.path.exists(key):
        return
    print("[*] 生成自签名证书（与 televuer 的做法一致）")
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "365",
        "-keyout", key, "-out", cert,
        "-subj", "/CN=g1-mock-vuer",
        "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:192.168.123.164",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def start_panel(port: int, host: str):
    """模拟 tools/demo/rec_web.py 的 :8090 面板，方便在头显里直接点「开始跟随」。"""
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from urllib.parse import urlparse, parse_qs
    import json

    state = {"START": False, "STOP": False, "READY": True, "RECORD_RUNNING": False, "PAUSED": True}

    class H(BaseHTTPRequestHandler):
        def _send(self, code, body):
            raw = body.encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            u = urlparse(self.path)
            if u.path == "/state":
                return self._send(200, json.dumps(state))
            if u.path == "/cmd":
                cmd = (parse_qs(u.query).get("c") or [""])[0]
                if cmd == "CMD_START":
                    state["START"], state["PAUSED"] = True, False
                elif cmd == "CMD_PAUSE":
                    state["START"], state["PAUSED"] = False, True
                elif cmd == "CMD_STOP":
                    state["STOP"], state["START"] = True, False
                elif cmd == "CMD_RECORD_TOGGLE":
                    state["RECORD_RUNNING"] = not state["RECORD_RUNNING"]
                else:
                    return self._send(400, json.dumps({"status": "bad cmd"}))
                print(f"\n[panel] {cmd} -> {json.dumps(state)}")
                return self._send(200, json.dumps({"status": "ok", "mock": True}))
            return self._send(404, "{}")

        def log_message(self, *a):
            pass

    srv = ThreadingHTTPServer((host, port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    print(f"[*] 模拟控制面板已启动：http://{host}:{port}/  （CMD_START / CMD_PAUSE / CMD_RECORD_TOGGLE / CMD_STOP）")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8012)
    ap.add_argument("--fps", type=float, default=30.0, help="图传下发帧率")
    ap.add_argument("--plain", action="store_true", help="不开 TLS（ws://，仅本机调试）")
    ap.add_argument("--panel-port", type=int, default=8090,
                    help="顺带模拟 rec_web.py 控制面板；0 表示不启动")
    ap.add_argument("--cert", default="tools/mock_cert.pem")
    ap.add_argument("--key", default="tools/mock_key.pem")
    args = ap.parse_args()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.host, args.port))
    srv.listen(4)

    ctx = None
    if not args.plain:
        ensure_cert(args.cert, args.key)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(args.cert, args.key)

    if args.panel_port:
        start_panel(args.panel_port, args.host)

    scheme = "ws" if args.plain else "wss"
    print(f"[*] mock vuer 已启动：{scheme}://<本机IP>:{args.port}/   图传 {args.fps:g} fps 640x480")
    print("[*] 在 App 里把地址填成本机 IP 即可（Vision Pro 需与电脑同一网段）")

    stats = Stats()
    try:
        while True:
            conn, addr = srv.accept()
            if ctx is not None:
                try:
                    conn = ctx.wrap_socket(conn, server_side=True)
                except ssl.SSLError as exc:
                    print(f"[!] TLS 握手失败：{exc}")
                    continue
            threading.Thread(target=serve_client, args=(conn, addr, args.fps, stats, False),
                             daemon=True).start()
    except KeyboardInterrupt:
        print("\n[*] 退出")
    finally:
        srv.close()


if __name__ == "__main__":
    main()
