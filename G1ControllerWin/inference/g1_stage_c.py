"""One prepared TorchScript task, supervised by G1ControllerWin over private pipes."""

import argparse
import http.client
import json
import os
from pathlib import Path
import re
import sys
import time


def emit(row):
    print(json.dumps(row, allow_nan=False, separators=(",", ":")), flush=True)


# -I excludes both the current directory and the script directory. Add only
# the installed helper directory, never the directory containing user models.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    import torch
    from stage_camera import Camera
    from stage_model import StageC, manifest
    from stage_support import Adapter, MAX_ID, NAMES, PROFILE, Rejected, counter, number, require, sha
except (ImportError, OSError):
    emit({"accepted": False, "error": "inference_dependencies_missing"})
    sys.exit(1)


def arguments():
    p = argparse.ArgumentParser(allow_abbrev=False)
    p.add_argument("--prepare", action="store_true", required=True)
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--expected-side", choices=("left", "right"), required=True)
    p.add_argument("--expected-runtime", type=int, required=True)
    p.add_argument("--expected-epoch", type=int, required=True)
    p.add_argument("--model", type=Path, required=True)
    p.add_argument("--stats", type=Path)
    p.add_argument("--device", choices=("auto", "cuda", "cpu"), default="auto")
    p.add_argument("--camera-calibration", type=Path, required=True)
    p.add_argument("--camera-id", required=True)
    for side in ("left", "right"):
        p.add_argument(f"--{side}-calibration", type=Path)
        p.add_argument(f"--{side}-camera-id")
    p.add_argument("--samples", type=int, default=1_000_000)
    p.add_argument("--instruction-b64")
    args = p.parse_args()
    require(args.model.is_absolute() and args.camera_calibration.is_absolute() and
            0 < args.expected_epoch <= MAX_ID and 0 < args.expected_runtime <= MAX_ID and
            0 < args.port <= 65535 and 0 < args.samples <= 10**9, "invalid_arguments")
    return args


def read_line(limit):
    # No buffered read-ahead. The kernel must retain all pending dispatch bytes.
    data = bytearray()
    while len(data) <= limit:
        c = os.read(0, 1)
        if not c:
            return bytes(data)
        data += c
        if c == b"\n":
            break
    return bytes(data)


def has_queued_input():
    if sys.platform != "win32":
        import select
        return bool(select.select([0], [], [], 0)[0])
    import ctypes
    from ctypes import wintypes
    import msvcrt
    peek = ctypes.WinDLL("kernel32", use_last_error=True).PeekNamedPipe
    peek.argtypes = [wintypes.HANDLE, wintypes.LPVOID, wintypes.DWORD,
                     wintypes.LPDWORD, wintypes.LPDWORD, wintypes.LPDWORD]
    peek.restype = wintypes.BOOL
    available = wintypes.DWORD()
    require(peek(msvcrt.get_osfhandle(0), None, 0, None, ctypes.byref(available), None),
            "supervisor_unavailable")
    return available.value != 0


def check_supervisor():
    # The Windows venv launcher may exit while its child still runs. An open,
    # quiet command pipe is required for the entire lifetime of the task.
    require(not has_queued_input(), "supervisor_unavailable")


def dispatch(args, engine, times):
    side, epoch, runtime = args.expected_side, args.expected_epoch, args.expected_runtime
    ready = dict(mode="ready", backend="libtorch", device=engine.device,
                 side=side, epoch=epoch, runtime_id=runtime, **times)
    if engine.views == 3:
        ready["control_profile"] = PROFILE
    if args.instruction_b64:
        ready.update(instruction_active=True, prompt=engine.prompt)
    elif (isinstance(engine.prompt, str) and 0 < len(engine.prompt.encode()) <= 512 and
          all(ord(c) >= 32 and ord(c) != 127 for c in engine.prompt)):
        ready["prompt"] = engine.prompt
    require(not has_queued_input(), "invalid_dispatch")
    emit(ready)
    cmd = read_line(80)
    if not cmd:
        return False
    require(cmd == f"execute {side} {epoch} {runtime}\n".encode(), "invalid_dispatch")
    return True


def rejection(data, fallback):
    def safe(x):
        return isinstance(x, str) and re.fullmatch("[a-z0-9_]{1,64}", x)
    details = {k: data[k] for k in ("step", "selected_delta_rad", "limit_rad") if number(data.get(k))}
    if safe(data.get("selected_joint")):
        details["selected_joint"] = data["selected_joint"]
    return Rejected(data["error"] if safe(data.get("error")) else fallback, **details)


class Endpoint:
    def __init__(self, port):
        line = read_line(131)
        require(re.fullmatch(rb"[A-Za-z0-9._~+/-]{32,128}={0,2}\n", line), "invalid_token")
        self.port = port
        self.headers = {"Authorization": "Bearer " + line[:-1].decode("ascii"),
                        "Content-Type": "application/json"}

    def request(self, route, body=None):
        # A fresh loopback connection per transaction. No proxies, redirects or POST retries.
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        limit = (24 if route == "observation12000" else 8) * 1024 * 1024
        try:
            payload = None if body is None else json.dumps(body, allow_nan=False, separators=(",", ":"))
            # Check after serialization and inference. A stop during either
            # must not let the just-computed target reach PC2.
            check_supervisor()
            conn.request("GET" if body is None else "POST", "/v2/n17/" + route, payload, self.headers)
            res = conn.getresponse()
            raw = res.read(limit + 1)
            require(len(raw) <= limit, "invalid_response")
            data = json.loads(raw)
            require(isinstance(data, dict), "invalid_response")
            if res.status != 200:
                raise rejection(data, f"http_{res.status}")
            return data
        except (OSError, http.client.HTTPException, ValueError) as exc:
            raise Rejected("request_failed") from exc
        finally:
            conn.close()

    def observe(self, route):
        for attempt in range(6):
            try:
                return self.request(route)
            except Rejected as exc:
                if attempt == 5 or str(exc) != "sample_unavailable":
                    raise
                time.sleep(.02)


def ms(start):
    return (time.perf_counter() - start) * 1000


def execute(args, engine, adapter, camera, endpoint):
    runtime, epoch = args.expected_runtime, args.expected_epoch
    established = False
    expired_sample = 0
    for seq in range(1, args.samples + 1):
        begin = time.perf_counter()
        row = dict(mode="execute", backend="libtorch", device=engine.device, side=args.expected_side)
        fallback = "invalid_observation"
        try:
            check_supervisor()
            obs = endpoint.observe(camera.route)
            row["fetch_ms"] = ms(begin)
            fetched = time.perf_counter()
            require(counter(obs, "runtime_id") == runtime, "stale_runtime")
            require(counter(obs, "epoch") == epoch, "stale_epoch")
            sample = counter(obs, "sample")
            require(sample > expired_sample, "stale_sample")
            state, measured = adapter.state(obs)
            images = camera.images(obs, row)
            if seq == 1:
                row["model_rgb_sha256"] = sha(images)
            row["prepare_ms"] = ms(fetched)
            fallback = "inference_failed"
            start = time.perf_counter()
            actions = engine.infer(images, state)
            row["model_ms"] = ms(start)
            inferred = time.perf_counter()
            decoded = adapter.decode(actions)
            delta = decoded[0, :14] - measured[:14]
            index = int(abs(delta).argmax())
            row.update(first_step_rad=abs(float(delta[index])), first_step_limit_rad=0.4)
            if row["first_step_rad"] > 0.4:
                row.update(step=0, selected_joint=NAMES[index], selected_delta_rad=float(delta[index]),
                           limit_rad=0.4)
            # PC2 binds the target to the original raw camera digest, source age,
            # joint limits and current owner. Never retime, replay or clip a rejected target.
            fallback = "invalid_ack"
            payload = {k: obs[k] for k in ("runtime_id", "epoch", "sample", "image_id", "schema")}
            payload.update(actions=decoded.tolist(), format="absolute_rad", seq=seq)
            try:
                ack = endpoint.request("target", payload)
            except Rejected as exc:
                if str(exc) != "horizon_elapsed":
                    raise
                ack = dict(accepted=False, skipped=True, reason="horizon_elapsed")
            row["response_ms"] = ms(inferred)
            if number(ack.get("age_ms")):
                row["age_ms"] = ack["age_ms"]
            if ack.get("accepted") is False and ack.get("skipped") is True and ack.get("reason") == "horizon_elapsed":
                expired_sample = sample
                row.update(seq=seq, event="expired_prediction_discarded", cycle_ms=ms(begin))
                emit(row)
                continue
            if ack.get("accepted") is not True:
                raise rejection(ack, "target_rejected")
            granted = counter(ack, "epoch")
            require(granted == epoch or (not established and granted == epoch % MAX_ID + 1), "stale_epoch")
            require("runtime_id" not in ack or counter(ack, "runtime_id") == runtime, "stale_runtime")
            require(counter(ack, "sample") == sample and counter(ack, "seq") == seq and
                    type(ack.get("step")) is int and 0 <= ack["step"] < 16 and
                    type(ack.get("hands")) is bool, "invalid_ack")
            established, epoch, expired_sample = True, granted, 0
            row.update(accepted=True, seq=seq, step=ack["step"], epoch=granted, hands=ack["hands"],
                       cycle_ms=ms(begin))
            emit(row)
        except Exception as exc:
            row.update(exc.fields if isinstance(exc, Rejected) else {"error": fallback})
            row.update(accepted=False, cycle_ms=ms(begin))
            emit(row)
            return 1
    return 0


def main():
    fallback = "invalid_arguments"
    try:
        args = arguments()
        endpoint = Endpoint(args.port)
        fallback = "model_incompatible"
        data = manifest(args)
        wide = data.get("num_images") == 3
        fallback = "model_stats_invalid"
        adapter = Adapter(args.model, wide, args.stats)
        fallback = "invalid_camera_calibration"
        camera = Camera(args, wide)
        fallback = "model_load_failed"
        with torch.no_grad(), torch.jit.optimized_execution(False):
            start = time.perf_counter()
            engine = StageC(args, data)
            times = {"load_ms": ms(start)}
            fallback = "model_warmup_failed"
            start = time.perf_counter()
            engine.warm()
            times["warm_ms"] = ms(start)
            fallback = "supervisor_unavailable"
            if not dispatch(args, engine, times):
                return 0
            return execute(args, engine, adapter, camera, endpoint)
    except Exception as exc:
        # Never relay arbitrary OS/torch/HTTP exceptions or dump request data.
        error = exc.fields if isinstance(exc, Rejected) else {"error": fallback}
        emit(dict(mode="prepare", accepted=False, **error))
        return 1


if __name__ == "__main__":
    sys.exit(main())
