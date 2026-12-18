"""Live N1.7 first-step diagnostic. Reads one observation, runs the MPS model
and reports the largest first-step arm delta, without submitting any target."""
import argparse
import base64
import contextlib
import hashlib
import json
import os
import sys
import urllib.request
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lab-root", type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--side", choices=["right", "left"], default="right")
    args = parser.parse_args()
    sys.dont_write_bytecode = True
    os.environ["OPENCV_IO_MAX_IMAGE_PIXELS"] = str(1920 * 1080)
    sys.path.insert(0, str(args.lab_root / "G1Cola"))
    sys.path.insert(0, str(ROOT / "tools"))
    import n17_infer
    import shadow

    token = (args.token_file).read_text().strip()
    request = urllib.request.Request(
        f"http://127.0.0.1:{args.port}/v2/n17/observation",
        headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(request, timeout=30) as response:
        obs = json.load(response)
    require(obs.get("target_supported") is True and obs.get("shadow_only") is False,
            "Targets not supported by the service")
    with contextlib.redirect_stdout(sys.stderr):
        net = n17_infer.model(shadow, "mps")
        net.set_task(args.side)
    rgb, q = n17_infer.observation_input(shadow, obs, True)
    actions, _, elapsed = n17_infer.predict(net, rgb, q)
    first = np.abs(actions[0, :14] - q[:14])
    index = int(np.argmax(first))
    names = list(shadow.io.JOINT_NAMES)
    print(json.dumps({
        "side": args.side,
        "model_ms": round(elapsed, 1),
        "first_arm_delta_max_rad": float(first.max()),
        "first_arm_joint": names[index],
        "current_rad": float(q[index]),
        "first_step_rad": float(actions[0, index]),
        "step_rate_rad_s": float(first.max() / 0.05),
    }, indent=2))


if __name__ == "__main__":
    main()
