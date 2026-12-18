"""Differential test against local experiment files, which are never copied here."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
STATS = ROOT / "config/n17_stats.json"


def run(exe, records):
    proc = subprocess.run(
        [exe, STATS, "--jsonl"], input="".join(json.dumps(r, allow_nan=False) + "\n" for r in records),
        capture_output=True, text=True, check=True)
    rows = [json.loads(line) for line in proc.stdout.splitlines()]
    if len(rows) != len(records):
        raise ValueError("Incorrect number of replies")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--lab-root", type=Path, default=ROOT.parent)
    args = parser.parse_args()
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(args.lab_root.resolve() / "G1Cola"))
    import shadow
    sys.path.insert(0, str(ROOT / "tools"))
    import n17_infer

    if shadow.io.STATS != json.loads(STATS.read_text()):
        raise ValueError("Unexpected profile")
    rng = np.random.default_rng(12)
    records, references = [], []
    for sample, name in enumerate(("live01", "live02"), 1):
        folder = args.lab_root / "G1Cola" / name
        raw, frame, q = shadow.usb_view(folder)
        jpeg = (folder / "front.jpg").read_bytes()
        state = {"q": raw["body"]["q"][15:29], "hand_left": raw["left"]["q"],
                 "hand_right": raw["right"]["q"], "epoch": 1, "sample": sample, "runtime_id": 42}
        expected = json.loads((folder / "diagnosis.json").read_text())
        with np.load(folder / "offline.npz", allow_pickle=False) as z:
            np.testing.assert_array_equal(frame, z["frame_rgb"])
            np.testing.assert_array_equal(q, z["q26"])
            for side in ("right", "left"):
                actions = z[side + "_targets_rad"]
                timing = expected["tests"][side]
                records.append({"state": state, "image_id": hashlib.sha256(jpeg).hexdigest(),
                                "format": "absolute_rad", "actions": actions.tolist(),
                                "now": 12.0 + timing["model_wall_ms"]/1000})
                references.append((q, frame, jpeg, actions, expected, side))
        lo, hi = (np.array(shadow.io.STATS["action"][k]) for k in ("q01", "q99"))
        for _ in range(4):
            raw_actions = rng.uniform(-2, 2, size=(40, 26)).astype(np.float32)
            actions = ((np.clip(raw_actions[:16], -1, 1)+1)/2*(hi-lo)+lo).astype(np.float32)
            records.append({"state": state, "image_id": raw["jpeg_sha256"], "format": "normalized",
                            "actions": raw_actions.tolist(), "now": 12.1})
            references.append((q, frame, jpeg, actions, expected, None))

    for result, (q, frame, jpeg, actions, expected, side) in zip(run(args.executable.resolve(), records), references):
        obs, report = result["observation"], result["report"]
        np.testing.assert_array_equal(obs["state_rad"], q)
        np.testing.assert_array_equal(obs["normalized_state"], shadow.io.normalize(q[None])[0])
        np.testing.assert_array_equal(result["decoded"], actions)
        if obs["outside_q01_q99"] != expected["outside_q01_q99"] or report["executed"] is not False:
            raise ValueError("Invalid report")
        if side:
            np.testing.assert_allclose(report["first_arm_error"][side]["delta_deg"],
                                       expected["tests"][side]["largest_delta_deg"], atol=2e-5)
            if not report["stale_sample"] or not report["target_expired"]:
                raise ValueError("Missed deadline")
            obs.update(simulation=True, jpeg_base64=base64.b64encode(jpeg).decode("ascii"))
            rgb2, q2 = n17_infer.observation_input(shadow, obs, False)
            np.testing.assert_array_equal(rgb2, frame)
            np.testing.assert_array_equal(q2, q)
    print(f"Stage C parity passed: {len(records)} chunks, {len(records)*16*26} action values, two JPEG inputs")


if __name__ == "__main__":
    main()
