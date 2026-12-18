#!/usr/bin/env python3
"""One Stage C offline comparison or one read-only, loopback shadow evaluation."""
import argparse
import base64
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import stat
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ("runtime_id", "epoch", "sample", "image_id", "schema")
PROFILE = "g1.brainco.stage_c.v1"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read_token(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and stat.S_IMODE(info.st_mode) in (0o400, 0o600)
                and info.st_nlink == 1 and info.st_size <= 256,
                "Use an owner-only API token file")
        token = os.read(fd, 257)
    finally:
        os.close(fd)
    require(re.fullmatch(rb"[a-zA-Z0-9._~+/-]{32,128}={0,2}\n?", token), "Invalid API token")
    return token.strip().decode("ascii")


def exchange(port, token, prediction=None):
    """Only these two diagnostic endpoints are reachable, with no redirects or retries."""
    headers = {"Authorization": "Bearer " + token, "Connection": "close"}
    if prediction is None:
        method, path, body = "GET", "/v2/n17/observation", None
    else:
        method, path = "POST", "/v2/n17/prediction"
        body = json.dumps(prediction, allow_nan=False, separators=(",", ":")).encode("ascii")
        headers["Content-Type"] = "application/json"
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, path, body, headers)
        response = conn.getresponse()
        require(response.status == 200, f"{path} returned HTTP {response.status}")
        limit = 8 * 1024 * 1024 if prediction is None else 65536
        data = response.read(limit + 1)
        require(len(data) <= limit, "Oversized response")
        obj = json.loads(data)
        require(type(obj) is dict and obj.get("shadow_only") is True, "Expected a shadow service")
        return obj
    finally:
        conn.close()


def model(shadow, device):
    if device == "mps":
        require(shadow.torch.backends.mps.is_available(), "MPS is unavailable")
        return shadow.Cola()
    # The CPU path is reserved for the fixed-shape ONNX exporter.
    require(device == "cpu" or (device == "cuda" and shadow.torch.cuda.is_available()), "CUDA is unavailable")

    # Cola fixes its constructor to MPS. Use the same native loader, task setter
    # and predict() implementation without modifying the experiment or its files.
    class NativeCola(shadow.Cola):
        def __init__(self):
            self.net = shadow.native.BrainCo(device)
            self.base = self.net.language
            self.prompt = json.loads((shadow.N17 / "prompt.json").read_text())
            self.tok = shadow.Tokenizer.from_file(str(shadow.REPO / "simulation/tokenizer/tokenizer.json"))
            self.ids = shadow.np.asarray(self.prompt["input_ids"])
            require(shadow.np.array_equal(self.tokens(self.prompt["template_output"]), self.ids),
                    "Prompt mismatch")
            self.config = {k: v for k, v in self.net.provenance.items() if k not in ("state", "prompt")}

    return NativeCola()


def predict(net, rgb, q):
    start = time.monotonic()
    actions, features = net.predict(rgb, q)
    return actions, features, round(1000 * (time.monotonic() - start), 3)


def offline(shadow, net, folders, sides, atol):
    np = shadow.np
    results = []
    for folder in folders:
        _, rgb, q = shadow.usb_view(folder)
        reference = json.loads((folder / "diagnosis.json").read_text())
        require(reference["weights"] == net.config, "Experiment weight provenance differs")
        with np.load(folder / "offline.npz", allow_pickle=False) as archive:
            require(np.array_equal(rgb, archive["frame_rgb"]) and np.array_equal(q, archive["q26"]),
                    "Archived observation differs")
            for side in sides:
                task = net.set_task(side)
                require(task == reference["tests"][side]["task"], "Task or tokenizer differs")
                actions, features, elapsed = predict(net, rgb, q)
                expected = archive[f"{side}_targets_rad"]
                require(expected.shape == actions.shape == (16, 26), "Bad action shape")
                error = float(np.max(np.abs(actions - expected)))
                feature_error = float(np.max(np.abs(features - archive[f"{side}_features"])))
                results.append({"case": folder.name, "side": side, "model_ms": elapsed,
                                "max_abs_error_rad": error, "max_abs_feature_error": feature_error,
                                "matches_actions": error <= atol})
    return {"mode": "offline", "executed": False, "atol_rad": atol, "comparisons": results}


def observation_input(shadow, obs, live):
    np, cv2 = shadow.np, shadow.cv2
    require(obs.get("simulation") is True or (live and obs.get("simulation") is False),
            "Live or unidentified source. Use --allow-live-read-only only for an identified live source")
    require(obs["schema"] == PROFILE and obs["joint_names"] == list(shadow.io.JOINT_NAMES)
            and obs["step_ms"] == 50 and obs["valid_steps"] == 16 and obs["padded_steps"] == 40,
            "Incompatible Stage C profile")
    require(all(type(obs[k]) is int and 1 <= obs[k] < 2**53 for k in SOURCE[:3]),
            "Invalid observation identifiers")
    data = base64.b64decode(obs["jpeg_base64"], validate=True)
    require(hashlib.sha256(data).hexdigest() == obs["image_id"] and data.startswith(b"\xff\xd8"),
            "JPEG digest or encoding mismatch")
    bgr = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_COLOR)
    require(bgr is not None and bgr.shape == (1080, 1920, 3), "Expected 1920x1080 front USB JPEG")
    rgb = cv2.resize(bgr[:, 420:1500, ::-1], (224, 224), interpolation=cv2.INTER_AREA)
    for key in ("state_rad", "normalized_state"):
        require(type(obs[key]) is list and len(obs[key]) == 26 and
                all(type(v) in (int, float) for v in obs[key]), "Invalid state vector")
    q = np.asarray(obs["state_rad"], np.float32)
    expected = shadow.io.normalize(q[None])[0]
    require(np.array_equal(expected, np.asarray(obs["normalized_state"], np.float32)),
            "State profile differs from local GR00T preprocessing")
    return rgb, q


def online(shadow, net, args):
    token = read_token(args.token_file)
    net.set_task(args.side)
    obs = exchange(args.port, token)
    rgb, q = observation_input(shadow, obs, args.allow_live_read_only)
    actions, _, elapsed = predict(net, rgb, q)
    prediction = {key: obs[key] for key in SOURCE}
    prediction.update(format="absolute_rad", actions=actions.tolist())
    result = exchange(args.port, token, prediction)
    require(result.get("executed") is False and all(result[k] == obs[k] for k in SOURCE),
            "Mismatched shadow assessment")
    # Do not print images, joint vectors, credentials or arbitrary server-supplied strings.
    keys = ("age_ms", "stale_sample", "target_expired", "horizon_elapsed",
            "first_arm_delta_max_rad", "peak_arm_delta_rad", "first_arm_offset_exceeded")
    return {"mode": "shadow", "executed": False, "simulation": obs["simulation"],
            "side": args.side, "model_ms": elapsed, **{k: result[k] for k in keys}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lab-root", type=Path, default=ROOT.parent,
                        help="Directory containing G1Cola and gr00t-n17-mac")
    parser.add_argument("--device", choices=["mps", "cuda"], default="mps")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--offline", nargs="+", type=Path, help="Archived G1Cola observations")
    group.add_argument("--port", type=int, help="Loopback port or authenticated SSH tunnel")
    parser.add_argument("--token-file", type=Path)
    parser.add_argument("--allow-live-read-only", action="store_true")
    parser.add_argument("--side", choices=["right", "left"], help="Offline defaults to both, shadow to right")
    parser.add_argument("--atol", type=float, default=1e-5, help="Offline action tolerance in radians")
    args = parser.parse_args()
    if args.port is not None and (not 1 <= args.port <= 65535 or not args.token_file):
        parser.error("Use --port 1..65535 with --token-file")
    if args.offline and (args.token_file or args.allow_live_read_only):
        parser.error("Network options are unavailable in offline mode")
    if not 0 <= args.atol < float("inf"):
        parser.error("Invalid tolerance")
    sys.dont_write_bytecode = True
    os.environ["OPENCV_IO_MAX_IMAGE_PIXELS"] = str(1920 * 1080)
    source = args.lab_root.resolve() / "G1Cola"
    require((source / "shadow.py").is_file(), "Missing G1Cola/shadow.py. Set --lab-root")
    sys.path.insert(0, str(source))
    import shadow
    require(shadow.io.STATS == json.loads((ROOT / "config/n17_stats.json").read_text()),
            "Local statistics do not match the configured profile")
    with contextlib.redirect_stdout(sys.stderr):
        net = model(shadow, args.device)
        if args.offline:
            sides = [args.side] if args.side else ["right", "left"]
            result = offline(shadow, net, args.offline, sides, args.atol)
        else:
            args.side = args.side or "right"
            result = online(shadow, net, args)
    result["device"] = args.device
    print(json.dumps(result, allow_nan=False, indent=2))
    if any(not row["matches_actions"] for row in result.get("comparisons", [])):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
