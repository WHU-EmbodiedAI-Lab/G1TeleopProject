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
    model = ROOT / side
    instruction = None
    # shadow accepts an optional explicit model and instruction for read-only
    # checks against the same camera and statistics contract as prepare.
    if mode == "prepare" or (mode == "shadow" and len(params) > 1):
        fields = 3 if mode == "prepare" else 2
        if len(params) == fields + 1:
            instruction = params.pop()
            if (len(instruction) > 3200 or len(instruction) % 4
                    or not re.fullmatch(r"[a-zA-Z0-9+/]+={0,2}", instruction)):
                fail("invalid_instruction")
        if len(params) != fields:
            fail("invalid_arguments")
        path = params.pop()
        if not path.startswith(("/", "~/")) or any(ord(c) < 32 or ord(c) == 127 for c in path):
            fail("invalid_model_path")
        try:
            path.encode("utf-8")
            model = Path(path).expanduser()
        except (UnicodeError, RuntimeError):
            fail("invalid_model_path")
    cmd = [str(ROOT / "bin/g1_stage_c"), "--model", str(model),
           "--stats", str(ROOT / "src/config/n17_stats.json")]
    if mode in ("execute", "prepare"):
        if len(params) != 2 or not all(re.fullmatch("[1-9][0-9]{0,15}", s) and int(s) < 2**53 for s in params):
            fail("invalid_expectation")
        cmd += ["--prepare", "--expected-side", side] if mode == "prepare" else ["--execute"]
        cmd += ["--samples", "1000000", "--expected-epoch", params[0],
                "--expected-runtime", params[1]]
    elif mode in ("shadow", "benchmark"):
        if len(params) != 1 or not re.fullmatch("[1-9][0-9]{0,3}", params[0]):
            fail("invalid_arguments")
        if mode == "benchmark":
            return cmd + ["--benchmark", params[0]]
        cmd += ["--allow-live-read-only", "--samples", params[0]]
    else:
        fail("invalid_arguments")
    if instruction:
        cmd += ["--instruction-b64", instruction]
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
    model = Path(cmd[cmd.index("--model") + 1])
    try:
        manifest = model / "manifest.json"
        if not manifest.is_file() or not (model / "stage_c.pt").is_file() or not os.access(cmd[0], os.X_OK):
            fail("model_unavailable")
        info = json.loads(manifest.read_text(encoding="utf-8"))
        if (info.get("profile") != "g1.brainco.stage_c.v1" or info.get("device") != "cuda"
                or info.get("backend") != "libtorch" or info.get("compute") != "fp16_linear_fp32_residual"):
            fail("model_incompatible")
        if info.get("side") != args[1]:
            fail("model_side_mismatch")
        views = info.get("num_images", 1)
        layout = info.get("model", {})
        if (type(views) is not int or views not in (1, 3)
                or layout.get("image_slots", 1) != views):
            fail("model_incompatible")
        if views == 3:
            if (layout.get("visual_inputs") != ["ego_view", "wrist_left", "wrist_right"]
                    or info.get("image_width") != 448 or info.get("image_height") != 256):
                fail("model_incompatible")
            if not (model / "n17_stats.json").is_file():
                fail("model_stats_invalid")
            if args[0] != "benchmark" and not all(
                    (ROOT / "camera" / name).is_file() for name in (
                        "front-1920x1080.json", "left-1920x1080.json",
                        "right-1920x1080.json", "handeye-extrinsics.json")):
                fail("invalid_camera_calibration")
            # The paired exports share the right-task graph. The native client
            # injects its left-task prompt only if no user prompt was supplied.
            if args[1] == "left" and "--instruction-b64" not in cmd:
                default = info.get("default_instruction_b64")
                if not isinstance(default, str) or not default:
                    fail("invalid_instruction")
            cmd[cmd.index("--stats") + 1] = str(model / "n17_stats.json")
    except (OSError, ValueError, AttributeError):
        fail("model_unavailable")
    available = next(int(s.split()[1]) for s in Path("/proc/meminfo").read_text().splitlines()
                     if s.startswith("MemAvailable:"))
    if available < 8 * 1024 * 1024:
        fail("insufficient_memory")
    if args[0] in ("execute", "prepare"):
        # Linux PR_SET_PDEATHSIG. Also stop if the SSH supervisor itself dies.
        if parent <= 1 or ctypes.CDLL(None).prctl(1, signal.SIGTERM, 0, 0, 0) or os.getppid() != parent:
            fail("supervisor_unavailable")
    os.environ.update(OPENBLAS_NUM_THREADS="1", OMP_NUM_THREADS="2")
    os.execv(cmd[0], cmd)


if __name__ == "__main__":
    main(sys.argv[1:])
