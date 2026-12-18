#!/usr/bin/python3 -I
"""PC2 entry point. Install as jetson-current/run next to bin/, camera/ and the models."""
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import sys

ROOT = Path(__file__).resolve().parent
CAMERA_ID = "280fd9377c5e1b78"


def fail(code):
    print(json.dumps(dict(backend="libtorch", device="cuda", accepted=False, error=code)), flush=True)
    raise SystemExit(1)


def command(args):
    if len(args) < 2 or args[1] not in ("left", "right"):
        fail("invalid_arguments")
    mode, side, *params = args
    cmd = [str(ROOT / "bin/g1_stage_c"), "--model", str(ROOT / side),
           "--stats", str(ROOT / "src/config/n17_stats.json")]
    if mode == "execute":
        if len(params) != 2 or not all(re.fullmatch("[1-9][0-9]{0,15}", s) and int(s) < 2**53 for s in params):
            fail("invalid_expectation")
        cmd += ["--execute", "--samples", "1000000", "--expected-epoch", params[0],
                "--expected-runtime", params[1]]
    elif mode in ("shadow", "benchmark"):
        if len(params) != 1 or not re.fullmatch("[1-9][0-9]{0,3}", params[0]):
            fail("invalid_arguments")
        if mode == "benchmark":
            return cmd + ["--benchmark", params[0]]
        cmd += ["--allow-live-read-only", "--samples", params[0]]
    else:
        fail("invalid_arguments")
    return cmd + ["--camera-calibration", str(ROOT / "camera"), "--camera-id", CAMERA_ID,
                  "--port", "8765", "--token-file", str(Path.home() / ".config/g1-controller/api.token")]


def main(args):
    cmd = command(args)
    parent = os.getppid()
    # A second model could exhaust the Orin's shared RAM. Inherit the lock
    # across exec, keeping the exact PID managed by the SSH supervisor.
    lock = os.open(ROOT / "inference.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        fail("inference_busy")
    os.set_inheritable(lock, True)
    model = ROOT / args[1]
    try:
        info = json.loads((model / "manifest.json").read_text())
        if (info.get("side") != args[1] or info.get("device") != "cuda" or info.get("backend") != "libtorch"
                or info.get("compute") != "fp16_linear_fp32_residual"
                or not (model / "stage_c.pt").is_file() or not os.access(cmd[0], os.X_OK)):
            fail("model_unavailable")
    except (OSError, ValueError, AttributeError):
        fail("model_unavailable")
    available = next(int(s.split()[1]) for s in Path("/proc/meminfo").read_text().splitlines()
                     if s.startswith("MemAvailable:"))
    if available < 8 * 1024 * 1024:
        fail("insufficient_memory")
    if args[0] == "execute":
        # Linux PR_SET_PDEATHSIG. Also stop if the SSH supervisor itself dies.
        if parent <= 1 or ctypes.CDLL(None).prctl(1, signal.SIGTERM, 0, 0, 0) or os.getppid() != parent:
            fail("supervisor_unavailable")
    os.environ.update(OPENBLAS_NUM_THREADS="1", OMP_NUM_THREADS="2")
    os.execv(cmd[0], cmd)


if __name__ == "__main__":
    main(sys.argv[1:])
