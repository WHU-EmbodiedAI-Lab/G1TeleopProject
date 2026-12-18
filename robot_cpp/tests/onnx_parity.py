"""Check the fixed Stage C ONNX graph on CPU against two private G1Cola recordings."""
import argparse
import json
from pathlib import Path
import sys

import cv2
import numpy as np
import onnxruntime as ort

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--lab-root", type=Path, required=True)
    args = parser.parse_args()
    lab = args.lab_root.resolve() / "G1Cola"
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(lab))
    import shadow

    manifest = json.loads((args.model / "manifest.json").read_text())
    side = manifest["side"]
    if (side not in ("left", "right") or manifest["backend"] != "tensorrt"
            or manifest["profile"] != "g1.brainco.stage_c.v1"
            or shadow.io.STATS != json.loads((ROOT/"config/n17_stats.json").read_text())):
        raise ValueError("Unexpected Stage C model or statistics")
    # Minimize additional copies of the external weights.
    options = ort.SessionOptions()
    options.intra_op_num_threads = 3
    options.inter_op_num_threads = 1
    options.enable_cpu_mem_arena = False
    options.enable_mem_pattern = False
    options.add_session_config_entry("session.disable_prepacking", "1")
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_DISABLE_ALL
    net = ort.InferenceSession(str(args.model / "stage_c.onnx"), options,
                               providers=["CPUExecutionProvider"])
    lo, hi = [np.asarray(shadow.io.STATS["action"][k]) for k in ("q01", "q99")]
    for case in ("live01", "live02"):
        folder = lab / case
        _, rgb, q = shadow.usb_view(folder)
        full = cv2.resize(rgb, (256, 256), interpolation=cv2.INTER_AREA)
        image = cv2.resize(full[6:249, 6:249], (256, 256), interpolation=cv2.INTER_AREA)
        state = np.zeros((1, 1, 132), np.float32)
        state[0, 0, :26] = shadow.io.normalize(q[None])[0]
        actions, = net.run(["actions"], {"image": image[None].astype(np.float32), "state": state})
        if actions.shape != (1, 40, 26) or not np.isfinite(actions).all():
            raise ValueError("Invalid Stage C action tensor")
        result = lo + (np.clip(actions[0, :16], -1, 1) + 1) * 0.5 * (hi - lo)
        with np.load(folder / "offline.npz", allow_pickle=False) as data:
            reference = data[side + "_targets_rad"]
        np.testing.assert_allclose(result, reference, rtol=0, atol=1e-5, equal_nan=False)
        print(case, side, "max_abs_error_rad", np.abs(result - reference).max(), flush=True)
    if "synthetic_actions" in manifest:
        image = ((np.arange(256*256*3) * 37 + 13) % 256).astype(np.float32).reshape(1, 256, 256, 3)
        state = np.zeros((1, 1, 132), np.float32)
        state[0, 0, :26] = (np.arange(26) - 13) / 16
        actions, = net.run(["actions"], {"image": image, "state": state})
        np.testing.assert_allclose(actions[0], manifest["synthetic_actions"], atol=1e-4, rtol=0,
                                   equal_nan=False)
        print("Synthetic benchmark reference passed.")


if __name__ == "__main__":
    main()
