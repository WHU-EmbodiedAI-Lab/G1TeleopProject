"""Mac only. Build the original Swift clients and exercise the local fixture."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import hashlib
import http.client
import json
from pathlib import Path
import secrets
import ssl
import subprocess
import tempfile
import threading
import time

from fixture_server import fixture


def check(condition, description):
    if not condition:
        raise RuntimeError(description)


def request(port, path, expected=200, token=None, data=None, tls=None):
    options = {"host": "127.0.0.1", "port": port, "timeout": 2}
    client = (http.client.HTTPSConnection(**options, context=tls)
              if tls else http.client.HTTPConnection(**options))
    with closing(client):
        headers = {"Connection": "close"}
        if token is not None:
            headers["Authorization"] = "Bearer " + token
        payload = None
        if data is not None:
            payload = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        client.request("GET" if data is None else "POST", path, payload, headers)
        reply = client.getresponse()
        obj = json.loads(reply.read())
        allowed = expected if isinstance(expected, tuple) else (expected,)
        check(reply.status in allowed, f"{path} returned {reply.status}, expected {expected}")
        return obj


def check_camera_route(port, camera, token, tls, expected=101):
    # A plain GET can fail even for a functional stream. Attempt an authenticated upgrade.
    headers = {"Authorization": "Bearer " + token, "Connection": "Upgrade",
               "Upgrade": "websocket", "Sec-WebSocket-Version": "13",
               "Sec-WebSocket-Key": base64.b64encode(secrets.token_bytes(16)).decode("ascii")}
    with closing(http.client.HTTPSConnection("127.0.0.1", port, context=tls, timeout=2)) as ws:
        ws.request("GET", f"/v1/camera/{camera}?fps=10", headers=headers)
        status = ws.getresponse().status
        check(status == expected, f"expected {expected} for {camera} camera, got {status}")


@contextmanager
def tracking_peer(info, tls, *, busy=False):
    # A second legacy Vuer client has no compact-hands header. It must receive
    # only "busy" if the first peer is driving, never a pong or a pose slot.
    headers = {"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13",
               "Sec-WebSocket-Key": base64.b64encode(secrets.token_bytes(16)).decode("ascii")}
    with closing(http.client.HTTPSConnection("127.0.0.1", info["vuer_port"], context=tls, timeout=2)) as ws:
        ws.request("GET", "/", headers=headers)
        with ws.getresponse() as response:
            check(response.status == 101, "Vuer upgrade failed")
            if busy:
                check(response.fp.read(6) == b"\x81\x04busy", "second Vuer client displaced active peer")
            else:
                ws.sock.sendall(b"\x89\x80" + secrets.token_bytes(4))  # masked, empty ping
                check(response.fp.read(2) == b"\x8a\x00", "idle Vuer reconnect did not receive pong")
            yield


def run(info, executable, independent, home, handoff, head_home):
    folder = info["dir"]
    mac = (folder / "mac.token").read_text().strip()
    token = (folder / "token").read_text().strip()
    cert = (folder / "cert.pem").read_text()
    fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert)).hexdigest()
    # The temporary certificate has an IP subjectAltName for 127.0.0.1.
    tls = ssl.create_default_context(cadata=cert)
    check(info["usb_port"] == 8102, "Vision Pro uses fixed port 8102")
    request(info["usb_port"], "/health", expected=401, token=secrets.token_hex(32), tls=tls)
    camera = request(info["usb_port"], "/health", token=token, tls=tls)
    check(camera.get("ok") and camera.get("active") == [], "USB health mismatch")
    for wrist in ("left", "right"):
        check_camera_route(info["usb_port"], wrist, token, tls)
    request(info["launcher_port"], "/cmd?c=CMD_START", expected=403)
    request(info["launcher_port"], "/cmd?c=CMD_PAUSE_HOME.1.1", expected=403)
    state = request(info["port"], "/v1/status", token=mac)
    check(state.get("simulation") is True, "only a disposable replay host is supported")
    start_pose = state["q"]
    supervisor = secrets.token_hex(16)

    def post(action, **kw):
        return request(info["port"], "/v1/mac/" + action, token=mac,
                       data={"supervisor": supervisor, **kw})

    if independent:
        check(state["mac_stop_only"] and state["vision_independent"] and not state["mac_online"],
              "expected standalone mode")
        if handoff:
            state = request(info["port"], "/v1/mac/stop", token=mac, data={})
            check(state["locked"] and not state["active"], "cold stop did not reach PC2")
    else:
        state = post("supervise", epoch=state["epoch"])
        if state.get("locked"):
            state = post("reset", epoch=state["epoch"])
        post("mode", mode="vision", epoch=state["epoch"])
    stop = threading.Event()

    def maintain():
        if independent:
            while not stop.wait(.025):
                current = request(info["port"], "/v1/status", token=mac)
                if current["vision_following"] and current["runtime_ready"]:
                    with tracking_peer(info, tls, busy=True):
                        hb = request(info["launcher_port"], "/state")["hb"]
                        check(hb["TRACKING_BUSY_REJECTIONS"] == 1 and hb["TRACKING_REPLACEMENTS"] == 0
                              and hb["TRACKING_REPLACEMENT_STOPS"] == 0 and hb["START"] and not hb["LOCKED"]
                              and hb["CONTROL_EPOCH"] == current["epoch"], "busy probe changed controller")
                    request(info["port"], "/v1/mac/supervise", token=mac, expected=403,
                            data={"supervisor": supervisor, "epoch": current["epoch"]})
                    monitored = request(info["port"], "/v1/status", token=mac)
                    check(monitored["epoch"] == current["epoch"] and not monitored["mac_online"],
                          "Mac changed active following")
                    if not handoff:
                        return
                    break
            if handoff:
                # Feed the actual held pose only after the first explicit pause.
                api = (folder / "api.token").read_text().strip()
                seq, last = 0, 0
                while not stop.wait(.012):
                    s = request(info["port"], "/v1/status", token=api)
                    if seq and s["mode"] == "vision":
                        check(s["vision_following"], "API expired before headset preemption")
                        return
                    if not s["api_available"] or s["sample"] == last:
                        continue
                    seq += 1
                    last = s["sample"]
                    body = {key: s[key] for key in ("epoch", "sample", "q")}
                    reply = request(info["port"], "/v1/api/target", token=api, data={**body, "seq": seq},
                                    expected=(200, 409))
                    if reply.get("error") == "stale_epoch":
                        check(seq > 1, "first API command was stale")
                        continue
                    check(reply.get("api_online") and not reply["mac_online"], "automatic API failed")
                raise RuntimeError("API preemption was not observed")
            return
        while not stop.wait(.15):
            post("heartbeat")

    with ThreadPoolExecutor(max_workers=1) as pool:
        watcher = pool.submit(maintain)
        try:
            result = subprocess.run([str(executable), str(info["launcher_port"]), str(info["vuer_port"]),
                                     "independent" if independent else "supervised",
                                     "home" if home else "pause"],
                                    input=f"{token}\n{fingerprint}\n", text=True, timeout=36 if home else 14)
            state = request(info["port"], "/v1/status", token=mac)
            check(result.returncode == 0, f"Swift test failed, controller reports {state.get('reason')}")
            check(state.get("vision_battery") == 52 and state.get("vision_power_state") == "charging",
                  "Vision power not visible in the Mac role")
            check(state.get("mode") == "vision" and not state.get("vision_following"),
                  "pause did not preserve authority")
            if independent:
                # The original client has exited. A new idle socket can now
                # connect, and an ordinary idle replacement still works.
                with tracking_peer(info, tls):
                    before = request(info["launcher_port"], "/state")["hb"]
                    with tracking_peer(info, tls):
                        after = request(info["launcher_port"], "/state")["hb"]
                        check(after["TRACKING_REPLACEMENTS"] == before["TRACKING_REPLACEMENTS"] + 1
                              and after["TRACKING_BUSY_REJECTIONS"] == 1 and not after["LOCKED"]
                              and after["TRACKING_REPLACEMENT_STOPS"] == 0, "idle reconnect failed")
                print("Concurrent Vuer connection refused during follow. Idle reconnect and replacement passed.")
            check(state["home_available"] == home, "unexpected startup pose availability")
            if home:
                check(state["hold_confirmed"] and state["q"] == start_pose, "wrong final home pose")
                check(state.get("return_state") == "completed", "wrong final return state")
                if head_home:
                    check(state["return_head_frames"] >= 12 and not state["vision_online"],
                          "head-only updates missing or leaked into fresh hands")
                    print("Head-only return completed with", state["return_head_frames"], "scoped poses.")
            for _ in range(50):
                records = list((folder / "raw").glob("episode_*/data.json"))
                if records:
                    break
                time.sleep(.02)
            check(len(records) == 1, "expected one completed temporary recording")
            frames = json.loads(records[0].read_text())["data"]
            check(len(frames) >= 2, "recording has insufficient frames")
            directory = records[0].parent
            manifest = json.loads((directory / "ready.json").read_text())
            images = [json.loads(row) for row in (directory / "images.jsonl").read_text().splitlines()]
            for name in ("front", "left", "right"):
                count = sum(row["camera"] == name for row in images)
                check(count == manifest["frames"][name] and count > 0, "missing " + name)
            for row in images:
                check((directory / row["path"]).read_bytes().startswith(b"\xff\xd8"), "bad saved JPEG")
            for entry in frames:
                check("color_0" in entry["colors"], "missing front frame")
                for group in ("states", "actions"):
                    for side in ("left", "right"):
                        check(len(entry[group][side+"_arm"]["qpos"]) == 7 and
                              len(entry[group][side+"_ee"]["qpos"]) == 6, "missing saved arm or hand")
            mode = "independent Vision" if independent else "Mac supervision"
            print(f"Loopback {mode}, USB authentication, wrist previews, headset battery and {len(frames)} recorded frames passed.")
        finally:
            stop.set()
            watcher.result()


def main():
    tests = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser()
    parser.add_argument("--independent", action="store_true",
                        help="test independent Vision, Mac stop, standby resume and API handoff")
    parser.add_argument("--home", action="store_true",
                        help="exercise explicit return to the startup pose instead of an immediate pause")
    parser.add_argument("--interrupt-home", action="store_true",
                        help="interrupt the first return in the fixture, re-prepare and request a new one")
    parser.add_argument("--head-home", action="store_true",
                        help="stop all hand updates at the return press and use scoped headset poses only")
    for name in ("avp", "build", "assets", "lab-root"):
        parser.add_argument("--"+name, type=Path, required=True)
    args = parser.parse_args()
    if (args.interrupt_home or args.head_home) and not args.home:
        parser.error("--interrupt-home and --head-home require --home")
    with tempfile.TemporaryDirectory(prefix="vision-wire-") as work:
        executable = Path(work) / "wire"
        files = ["Shared/VuerClient.swift", "Shared/VuerProtocol.swift", "Shared/MsgPack.swift",
                 "G1Teleop/RobotLauncher.swift", "G1Teleop/USBCameraStream.swift"]
        # Only the test harness varies. Compile the original client sources unchanged.
        flags = []
        if args.interrupt_home:
            flags.extend(["-D", "INTERRUPT_HOME"])
        if args.head_home:
            flags.extend(["-D", "HEAD_HOME"])
        handoff = args.independent and not args.home and "struct StandbyResume" in (
            args.avp / "G1Teleop/RobotLauncher.swift").read_text()
        if handoff:
            flags.extend(["-D", "HAS_HANDOFF"])
        if "var compactHands" in (args.avp / "Shared/VuerClient.swift").read_text():
            flags.extend(["-D", "HAS_COMPACT_HANDS"])
        if "func confirmPoseDelivery(" in (args.avp / "Shared/VuerClient.swift").read_text():
            flags.extend(["-D", "HAS_POSE_CONFIRMATION"])
        if "RUNTIME_READY" in (args.avp / "G1Teleop/RobotLauncher.swift").read_text():
            flags.extend(["-D", "HAS_RUNTIME_READY"])
        if "camera: String" in (args.avp / "G1Teleop/USBCameraStream.swift").read_text():
            flags.extend(["-D", "HAS_NAMED_USB_API"])
        subprocess.run(["swiftc", *flags, *(args.avp / f for f in files), tests/"vision_network.swift",
                        "-o", executable], check=True)
        # Only the disposable server substitutes the 8099 source address for
        # this authorization test. TLS + WSS connections really use loopback.
        with fixture(args.build.resolve(), args.assets.resolve(), args.lab_root.resolve(),
                     vision_peer=True, usb_port=8102, vision_independent=args.independent,
                     previous_boot=args.home, mac_stop_only=args.independent) as info:
            run(info, executable, args.independent, args.home, handoff, args.head_home)
        result = info["result"]
        check(all(result[k + "_reads"] > 0 for k in ("front", "left", "right")) and result["other_camera_reads"] == 0,
              f"expected three camera sources, observed {result}")


if __name__ == "__main__":
    main()
