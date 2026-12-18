"""仅在回环地址模拟 vuer、启动器和旧面板。所有控制状态仅存于内存中。"""

from contextlib import contextmanager, ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import socketserver
import ssl
import subprocess
from tempfile import TemporaryDirectory
import threading
from urllib.parse import parse_qs, urlsplit

import mock_vuer_server as vuer


class MockRobot:
    def __init__(self):
        self.running = True
        self.following = self.recording = False
        self.episodes = 0

    def dispatch(self, method, url, panel):
        request = urlsplit(url)
        if method == "GET" and request.path == "/health":
            return 200, {"ok": True, "mock": True}
        if method == "GET" and request.path == "/state":
            if panel:
                return 200, dict(START=self.following, READY=self.running, STOP=not self.running,
                                 PAUSED=not self.following, RECORD_RUNNING=self.recording)
            return 200, dict(proc="running" if self.running else "stopped", ready=self.running,
                             teleop_port=self.running, version="mock",
                             following=self.following, paused=not self.following, recording=self.recording,
                             raw_episodes=self.episodes, lerobot_episodes=self.episodes,
                             dataset_dir="本机模拟 · 不写入文件", mock=True)

        if method == "GET" and request.path == "/cmd":
            action = parse_qs(request.query).get("c", [""])[0]
            if action == "CMD_RECORD_TOGGLE":
                action = "/record/stop" if self.recording else "/record/start"
        elif method == "POST" and not panel:
            action = request.path
        else:
            return 404, {"ok": False}

        if action == "/start":
            self.running = True
        elif action in ("/stop", "CMD_STOP"):
            self.running = self.following = self.recording = False
        elif not self.running:
            return 200, dict(ok=False, msg="请先启动本机模拟")
        elif action == "CMD_START":
            self.following = True
        elif action == "CMD_PAUSE":
            self.following = False
        elif action == "/record/start":
            if not self.following:
                return 200, dict(ok=False, msg="请先开始模拟跟随")
            self.recording = True
        elif action == "/record/stop":
            if self.recording:
                self.episodes += 1
                self.recording = False
        else:
            return 404, {"ok": False}
        print(f"[本机模拟] {action}")
        return 200, dict(ok=True, mock=True)


@contextmanager
def local_services():
    state = MockRobot()
    lock = threading.Lock()
    stats = vuer.Stats()
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    # 每次启动生成仅适用于回环地址的自签证书，加载后立即清理私钥文件。
    with TemporaryDirectory(prefix="g1-simulator-") as temp:
        cert, key = Path(temp) / "cert.pem", Path(temp) / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-sha256", "-days", "2", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
                        "-keyout", key, "-out", cert], check=True, stderr=subprocess.DEVNULL)
        tls.load_cert_chain(cert, key)

    class Control(BaseHTTPRequestHandler):
        def do_GET(self):
            with lock:
                code, payload = state.dispatch(self.command, self.path, self.server.server_port == 8090)
            data = json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        do_POST = do_GET

        def log_message(self, *args):
            pass

    class Tracking(socketserver.BaseRequestHandler):
        def handle(self):
            with tls.wrap_socket(self.request, server_side=True) as connection:
                vuer.serve_client(connection, self.client_address, stats, False)

    class TrackingServer(socketserver.ThreadingTCPServer):
        allow_reuse_address = True
        daemon_threads = True

    with ExitStack() as stack:
        for port, server, handler in [(8012, TrackingServer, Tracking), (8099, ThreadingHTTPServer, Control),
                                      (8090, ThreadingHTTPServer, Control)]:
            try:
                service = stack.enter_context(server(("127.0.0.1", port), handler))
            except OSError as exc:
                raise OSError(f"无法监听 127.0.0.1:{port}，请检查是否已启动模拟服务。{exc}") from exc
            threading.Thread(target=service.serve_forever, args=(0.1,), daemon=True).start()
            stack.callback(service.shutdown)
        print("本机 127.0.0.1 · 动捕 8012 · 模拟启动器 8099 · 备用面板 8090")
        yield
