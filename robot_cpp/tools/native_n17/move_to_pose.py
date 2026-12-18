"""Move the arms gradually to the model's low resting pose through the v1 API.

Small per-step deltas (<= 0.10 rad) respect the 0.12 rad first-step limit and
the 0.35 rad/s writer bound. The operator can stop the robot at any time.
"""
import argparse
import json
import time
import urllib.error
import urllib.request

GOAL = [  # left 7 then right 7; model rest pose (elbows and shoulders down)
    -0.05, -0.01, None, 0.10, -0.05, 0.0, 0.0,
    0.05, -0.02, None, 0.10, 0.05, 0.0, 0.0,
]
STEP = 0.10
TOLERANCE = 0.025


def request(port, token, path, body=None):
    url = f"http://127.0.0.1:{port}/v1/{path}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers={
        "Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as response:
        return json.load(response)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--token-file", required=True)
    args = parser.parse_args()
    token = open(args.token_file).read().strip()
    # The service persists the sequence across calls; keep it monotonic across
    # script restarts by seeding from the wall clock.
    seq = int(time.time())
    for step in range(200):
        state = request(args.port, token, "status")
        if state.get("locked"):
            print(f"step {step}: locked ({state.get('reason')})")
            return 1
        if not state.get("api_available"):
            # Between steps the arm must settle and hold before the next claim.
            print(f"step {step}: settling (mode={state.get('mode')}, "
                  f"hold_confirmed={state.get('hold_confirmed')})")
            time.sleep(0.3)
            continue
        q = list(state["q"])
        target = list(q)
        moved = 0.0
        for i, goal in enumerate(GOAL):
            if goal is None:
                continue
            delta = goal - q[i]
            if abs(delta) <= TOLERANCE:
                target[i] = q[i]
                continue
            target[i] = q[i] + max(-STEP, min(STEP, delta))
            moved = max(moved, abs(target[i] - q[i]))
        seq += 1
        result = request(args.port, token, "api/target",
                         {"epoch": state["epoch"], "sample": state["sample"],
                          "seq": seq, "q": target})
        error = max(abs(q[i] - (GOAL[i] if GOAL[i] is not None else q[i]))
                    for i in range(14))
        print(f"step {step}: seq={seq} max_move={moved:.3f} remaining={error:.3f} "
              f"mode={result.get('mode')}")
        if error <= TOLERANCE:
            print("POSE REACHED")
            return 0
        time.sleep(0.25)
    print("STEP LIMIT")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
