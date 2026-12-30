"""Exercise the C++ camera and tracking listeners only on ephemeral fixture ports."""
import argparse
import base64
from contextlib import ExitStack, contextmanager
import hashlib
import http.client
from pathlib import Path
import secrets
import select
import socket
import ssl
import struct
import time

from fixture_server import ROOT, fixture
from vision_network import check, check_camera_route, request

FRONT = "/v1/camera/front?fps=10"
COMPACT = "xyz32-v1"
MAX_JPEG = 36 * 1024


class Wire:
    """Only the uncompressed WebSocket frames used by the fixture, with no external dependencies."""
    def __init__(self, stream, reader):
        self.stream = stream
        self.reader = reader

    def send(self, opcode, payload):
        mask = secrets.token_bytes(4)
        size = len(payload)
        header = (bytes([128 | opcode, 128 | size]) if size < 126
                  else struct.pack("!BBH", 128 | opcode, 128 | 126, size))
        masked = bytes(v ^ mask[i % 4] for i, v in enumerate(payload))
        self.stream.sendall(header + mask + masked)

    def read(self):
        data = bytearray()
        kind = None
        while True:
            first, second = struct.unpack("!BB", self.reader.read(2))
            opcode = first & 15
            check(not (first & 0x70 or second & 128), "unexpected compressed or masked server data")
            if kind is None:
                kind = opcode
            else:
                check(opcode == 0, "missing continuation")
            length = second & 127
            if length == 126:
                length = struct.unpack("!H", self.reader.read(2))[0]
            if length == 127:
                length = struct.unpack("!Q", self.reader.read(8))[0]
            check(length + len(data) <= MAX_JPEG, "server exceeded the JPEG wire budget")
            part = self.reader.read(length)
            check(len(part) == length, "truncated WebSocket frame")
            data.extend(part)
            if first & 128:
                return kind, bytes(data)

    def ping(self):
        # The next reply should be the pong. A Vuer UPSERT would fail this check.
        self.send(9, b"track")
        check(self.read() == (10, b"track"), "tracking stalled or received an unexpected video message")

    def frame(self, kib=24):
        kind, data = self.read()
        check(kind == 2 and data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9"), "expected camera JPEG")
        check(len(data) <= kib * 1024, "profile JPEG limit exceeded")
        sof = data.find(b"\xff\xc0")
        check(sof >= 0 and struct.unpack_from("!HH", data, sof + 5) == (480, 848),
              "expected the 848 by 480 baseline JPEG used by the existing Mac decoder")
        return len(data)


@contextmanager
def connect(info, tls, path="/", version=None):
    preview = path != "/"
    port = info["usb_port" if preview else "vuer_port"]
    key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
    fields = [f"GET {path} HTTP/1.1", "Host: localhost", "Connection: Upgrade", "Upgrade: websocket",
              "Sec-WebSocket-Version: 13", f"Sec-WebSocket-Key: {key}"]
    if preview:
        token = (info["dir"] / "token").read_text().strip()
        fields.append(f"Authorization: Bearer {token}")
    if version:
        fields.append(f"X-G1-Hands: {version}")
    with socket.create_connection(("127.0.0.1", port), timeout=7) as raw:
        with tls.wrap_socket(raw, server_hostname="localhost") as stream, stream.makefile("rb") as reader:
            stream.sendall(("\r\n".join(fields) + "\r\n\r\n").encode("ascii"))
            status = reader.readline().split()
            check(len(status) >= 2 and status[1] == b"101", "WebSocket upgrade failed")
            headers = http.client.parse_headers(reader)
            expected = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
            check(headers.get("Sec-WebSocket-Accept") == base64.b64encode(expected).decode("ascii"),
                  "WebSocket accept hash mismatch")
            offer = COMPACT if not preview and version == COMPACT else None
            check(headers.get("X-G1-Hands") == offer, "incorrect compact hand negotiation")
            yield Wire(stream, reader)


def pack(item):
    """Encode the fixture's small fixed MessagePack vocabulary."""
    if isinstance(item, str):
        return bytes([160 + len(item)]) + item.encode("ascii")
    if isinstance(item, dict):
        return bytes([128 + len(item)]) + b"".join(pack(k) + pack(v) for k, v in item.items())
    if isinstance(item, list):
        return b"\xdc" + struct.pack("!H", len(item)) + b"".join(pack(v) for v in item)
    if isinstance(item, float):
        return b"\xca" + struct.pack("!f", item)
    return bytes([item])


def run(info):
    tls = ssl.create_default_context(cafile=str(info["dir"] / "cert.pem"))
    token = (info["dir"] / "token").read_text().strip()
    port = info["usb_port"]
    request(port, "/health", token=secrets.token_hex(32), tls=tls, expected=401)
    for name in ("head", "full", "left_full", "right_full"):
        check_camera_route(port, name, token, tls, 404)
    for name in ("left", "right"):
        check_camera_route(port, name, secrets.token_hex(32), tls, 401)
    for version in (None, "unknown"):
        with connect(info, tls, version=version) as wire:
            wire.ping()
            wire.send(8, struct.pack("!H", 1000))
            check(wire.read()[0] == 8, "tracking close handshake failed")
    with ExitStack() as sessions:
        # An uncompleted TLS/HTTP upgrade cannot evict the current owner.
        prior = sessions.enter_context(connect(info, tls, version=COMPACT))
        prior.ping()
        with socket.create_connection(("127.0.0.1", info["vuer_port"]), timeout=3) as raw:
            with tls.wrap_socket(raw, server_hostname="localhost") as bad:
                bad.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
                check(b" 400 " in bad.recv(256), "invalid upgrade unexpectedly succeeded")
        prior.ping()
        tracking = sessions.enter_context(connect(info, tls, version=COMPACT))
        tracking.ping()
        try:
            check(prior.reader.read(1) == b"", "retired tracking peer received more data")
        except (ConnectionResetError, ssl.SSLEOFError):
            pass
        tracking.ping()
        wrist = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 1.5, 0, 1]

        def compact(side):
            # Use the same OpenXR palm axes as the motion and vision fixtures.
            hand = wrist[:12] + [side * .22, 1.25, -.35, 1]
            for i in range(1, 25):
                length = (i % 5 + 1) * .025
                hand.extend([side * (.22 + length * (i // 5 - 2) * .16), 1.25 + length * .15, -.35 - length])
            return hand

        tracking.send(2, pack(dict(etype="CAMERA_MOVE", key="defaultCamera", ts=1,
                                   value=dict(camera=dict(matrix=wrist)))))
        tracking.send(2, pack(dict(etype="HAND_MOVE", key="hands", ts=2,
                                   value=dict(left=compact(-1), right=compact(1), leftState={}, rightState={}))))
        tracking.ping()
        mac = (info["dir"] / "mac.token").read_text().strip()
        check(request(info["port"], "/v1/status", token=mac)["vision_online"], "compact wrist pair rejected")
        # A 15 fps preference from a previous client must not lift the 10 fps limit.
        fast = sessions.enter_context(connect(info, tls, "/v1/camera/front?fps=15", version=COMPACT))
        slow = sessions.enter_context(connect(info, tls, FRONT))
        with connect(info, tls, FRONT) as extra:
            check(extra.read() == (1, b"busy"), "an extra preview was admitted")
        local = FRONT + "&local_record=1"
        recorder = sessions.enter_context(connect(info, tls, local))
        with connect(info, tls, local) as extra:
            check(extra.read() == (1, b"busy"), "an extra local recorder was admitted")
        check(request(port, "/health", token=token, tls=tls)["active"] == ["front"], "unexpected camera")
        slow.frame()
        recorder.frame()
        times, sizes = [], []
        for _ in range(12):
            sizes.append(fast.frame())
            times.append(time.monotonic())
            fast.send(1, b"ack")
            tracking.ping()
        # Ignore the first frame that could already be buffered during other handshakes.
        elapsed = times[-1] - times[1]
        check(elapsed >= 0.95, "preview rate exceeded 10 fps")
        for idle in (slow, recorder):
            check(idle.read() == (1, b"timeout"), "an unacknowledged JPEG did not stop further delivery")
        tracking.ping()
        print(f"Tracking and one-frame ACK checks passed. Ten intervals {elapsed:.3f} s, "
              f"largest JPEG {max(sizes)} bytes.")


def run_three_cameras(info):
    tls = ssl.create_default_context(cafile=str(info["dir"] / "cert.pem"))
    token = (info["dir"] / "token").read_text().strip()
    with ExitStack() as sessions:
        tracking = sessions.enter_context(connect(info, tls, version=COMPACT))
        headset = sessions.enter_context(connect(info, tls, "/v1/camera/front?fps=30&quality=auto"))
        names = ["front", "left", "right"]
        streams = [sessions.enter_context(connect(info, tls, f"/v1/camera/{name}?fps=30&quality=detail"))
                   for name in names]
        check(request(info["usb_port"], "/health", token=token, tls=tls)["active"] == names,
              "the server did not admit the three previews concurrently")
        exposures = [s.read() for s in streams]
        check(len(set(exposures)) == 3 and all(kind == 2 for kind, data in exposures),
              "wrist and front previews must be independent JPEGs")
        for _ in range(10):
            for stream in streams:
                stream.send(1, b"ack")
                stream.frame(36)
            headset.frame(20)
            headset.send(1, b"ack")
            tracking.ping()
        print("Mac front, left and right streams active alongside headset tracking and preview.")


def run_profiles(info):
    tls = ssl.create_default_context(cafile=str(info["dir"] / "cert.pem"))
    token = (info["dir"] / "token").read_text().strip()
    request(info["usb_port"], "/v1/camera/front?fps=60&quality=detail", expected=401,
            token=secrets.token_hex(32), tls=tls)
    request(info["usb_port"], "/v1/camera/front?fps=60&quality=bogus", expected=400, token=token, tls=tls)
    # A high-rate viewer can have two outstanding frames but cannot accumulate a backlog.
    with connect(info, tls, version=COMPACT) as tracking:
        for fps, quality, cap in [(30, "auto", 12), (60, "smooth", 12),
                                  (60, "detail", 36), (10, "balanced", 20)]:
            path = f"/v1/camera/front?fps={fps}&quality={quality}"
            with connect(info, tls, path) as wire:
                started, sizes = [], []
                for _ in range(1 + fps // 2):
                    sizes.append(wire.frame(cap))
                    started.append(time.monotonic())
                    wire.send(1, b"ack")
                    tracking.ping()
                elapsed = started[-1] - started[0]
                check(0.41 < elapsed < 0.95, f"unexpected {fps} fps pacing {elapsed:.3f}")
                print(f"Preview {fps} {quality}: {(len(sizes)-1)/elapsed:.1f} fps, up to {max(sizes)} bytes")
                wire.send(8, struct.pack("!H", 1000))
                while wire.read()[0] != 8:
                    pass
        # The archived source is static. A different wire size indicates that
        # the server actually switched encoders, not just the configured label.
        with connect(info, tls, "/v1/camera/front?fps=30&quality=auto") as stream:
            initial = stream.frame(12)
            for _ in range(150):
                stream.send(1, b"ack")
                if stream.frame(20) != initial:
                    break
            else:
                raise AssertionError("auto quality never recovered on a healthy local connection")
            time.sleep(.13)
            stream.send(1, b"ack")
            stream.frame(20)  # May already have been sent before the late ACK.
            stream.send(1, b"ack")
            check(stream.frame(12) == initial, "late ACK did not lower auto quality")
            print("Auto recovered and reduced quality after an injected 130 ms delay.")
            stream.send(8, struct.pack("!H", 1000))
            while stream.read()[0] != 8:
                pass
        with connect(info, tls, "/v1/camera/front?fps=60&quality=auto") as fast, \
                connect(info, tls, FRONT) as mac:
            fast.frame(12)
            fast.frame(12)
            mac.frame()
            mac.send(1, b"ack")
            mac.frame()
            tracking.ping()
            check(not select.select([fast.stream], [], [], .08)[0], "more than two frames without ACK")
            fast.send(1, b"ack")
            fast.frame(12)
            tracking.ping()
            print("Slow fast-preview client bounded to two frames. Tracking and Mac preview stayed active.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, default=ROOT / "build")
    parser.add_argument("--assets", type=Path, default=ROOT / "assets")
    parser.add_argument("--lab-root", type=Path, required=True)
    args = parser.parse_args()
    with fixture(args.build, args.assets, args.lab_root) as info:
        run(info)
        run_profiles(info)
        run_three_cameras(info)
    result = info["result"]
    check(result["front_reads"] > 0 and result["other_camera_reads"] == 0, "unexpected camera read")
    check(result["left_reads"] > 0 and result["right_reads"] > 0, "both wrist streams required")
    check(result["writes"] == 0 and result["assessed"] == 0, "unexpected motion or prediction")


if __name__ == "__main__":
    main()
