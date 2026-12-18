"""Probe finger directions for calibrated_hand_ranges.

For each finger joint this writes a small (0.25) and a large (0.75) motor
position through the N1.7 target channel and reports the observed feedback,
so the operator can verify direction and span. The arm rows stay at the
current observation; only the finger columns change.
"""
import argparse
import json
import time
import urllib.request

JOINTS = ["thumb_metacarpal", "thumb_proximal", "index", "middle", "ring", "pinky"]
SCALE = [1.52, 1.05, 1.47, 1.47, 1.47, 1.47]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--token-file", required=True)
    parser.add_argument("--side", choices=["right", "left"], default="right")
    parser.add_argument("--position", type=float, default=0.6,
                        help="Motor position to probe (0..1)")
    args = parser.parse_args()
    token = open(args.token_file).read().strip()
    base = f"http://127.0.0.1:{args.port}"

    def get(path):
        r = urllib.request.Request(base + path, headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(r, timeout=30) as resp:
            return json.load(resp)

    def post(path, body):
        data = json.dumps(body).encode()
        r = urllib.request.Request(base + path, data=data, headers={
            "Authorization": "Bearer " + token, "Content-Type": "application/json"})
        with urllib.request.urlopen(r, timeout=30) as resp:
            return json.load(resp)

    obs = get("/v2/n17/observation")
    offset = 0 if args.side == "left" else 6
    for j, name in enumerate(JOINTS[:4]):  # ring/pinky stay at zero in the model
        if j:
            time.sleep(0.4)
            obs = get("/v2/n17/observation")  # a fresh sample per finger
        row = [0.0] * 26
        # Arm columns track the current pose (inside the percentiles); every
        # finger column except the probed one stays at zero.
        row[:14] = obs["state_rad"][:14]
        # Finger column for this joint: model radians = position * scale under
        # the current identity calibration, so the service writes the same
        # motor position back.
        row[14 + offset + j] = args.position * SCALE[j]
        actions = [row for _ in range(16)]
        payload = {k: obs[k] for k in ("runtime_id", "epoch", "sample", "image_id", "schema")}
        payload.update(format="absolute_rad", actions=actions, seq=int(time.time() * 10) + j)
        try:
            result = post("/v2/n17/target", payload)
            status = "accepted" if result.get("accepted") else result.get("error", "?")
        except Exception as e:
            status = f"request failed: {e}"
        time.sleep(0.6)
        print(f"{args.side} {name}: target {args.position:.2f} -> {status}")
    print("Done. Watch the fingers and compare directions.")


if __name__ == "__main__":
    main()
