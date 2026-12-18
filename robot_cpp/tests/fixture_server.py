"""Start the test-only C++ runtime with archived inputs, never a live device."""
import argparse
import contextlib
import json
from pathlib import Path
import secrets
import select
import socket
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]


def setup_keys(directory):
    (directory / "fixture-only").touch(mode=0o600)
    for name in ("token", "mac.token", "api.token"):
        path = directory / name
        path.write_text(secrets.token_hex(32) + "\n")
        path.chmod(0o600)
    config = directory / "openssl.cnf"
    config.write_text("[req]\ndistinguished_name=dn\nx509_extensions=ext\n"
                      "[dn]\n[ext]\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n"
                      "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
    subprocess.run(["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-x509",
                    "-days", "1", "-config", config, "-subj", "/CN=localhost",
                    "-keyout", directory/"key.pem", "-out", directory/"cert.pem"],
                   stderr=subprocess.PIPE, check=True)
    (directory/"key.pem").chmod(0o600)


def reserve_ports(usb_port):
    result = {}
    with contextlib.ExitStack() as stack:
        for key in ("usb_port", "launcher_port", "vuer_port"):
            sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
            if key == "usb_port" and usb_port == 8102:
                # USBCameraStream pins port 8102. Match Boost.Asio's listener
                # so a just-closed fixture's TIME_WAIT does not block a rerun.
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("127.0.0.1", (usb_port or 0) if key == "usb_port" else 0))
            result[key] = sock.getsockname()[1]
    return result


def read_line(process):
    if not select.select([process.stdout], [], [], 15)[0]:
        raise TimeoutError("Fixture startup or shutdown timeout")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError("Fixture exited unexpectedly")
    return json.loads(line)


@contextlib.contextmanager
def fixture(build, assets, lab_root, vision_peer=False, usb_port=0, case="live01", reference=None,
            vision_independent=True, previous_boot=False, mac_stop_only=True):
    """The optional simulated Vision Pro peer affects only launcher authorization in tests."""
    if case not in ("live01", "live02"):
        raise ValueError("Unknown fixture")
    archive = Path(lab_root).resolve() / "G1Cola" / case
    exe = Path(build).resolve() / "g1_fixture"
    with tempfile.TemporaryDirectory(prefix="g1-replay-") as tmp:
        folder = Path(tmp)
        setup_keys(folder)
        ports = reserve_ports(usb_port)
        config = {**ports, "assets": str(Path(assets).resolve()), "vision_peer": bool(vision_peer),
                  "vision_independent": bool(vision_independent),
                  "mac_stop_only": bool(mac_stop_only),
                  "archive": str(archive), "dir": str(folder), "boot_id": str(uuid.uuid4()),
                  "n17_stats": str(ROOT / "config/n17_stats.json")}
        if reference is not None:
            config["reference"] = reference
        if previous_boot:
            config["previous_boot_id"] = str(uuid.uuid4())
        with subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
            try:
                proc.stdin.write(json.dumps(config, allow_nan=False) + "\n")
                proc.stdin.flush()
                info = read_line(proc)
                if info.get("simulation") is not True:
                    raise RuntimeError("Test process is not isolated")
                runtime = {**ports, **info, "dir": folder, "archive": archive}
                yield runtime
                proc.stdin.write("stop\n")
                proc.stdin.flush()
                runtime["result"] = read_line(proc)
                if proc.wait(timeout=15) != 0:
                    raise RuntimeError("Fixture failed on shutdown")
            finally:
                if proc.poll() is None:
                    proc.stdin.close()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, default=ROOT/"build")
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--lab-root", type=Path, default=ROOT.parent)
    parser.add_argument("--case", choices=("live01", "live02"), default="live01")
    parser.add_argument("--side", choices=("left", "right"), default="right")
    parser.add_argument("--device", choices=("mps", "cuda"), default="mps")
    parser.add_argument("--native-client", type=Path, help="Use a C++ g1_stage_c executable")
    parser.add_argument("--model", type=Path, help="Directory exported for this task and device")
    args = parser.parse_args()
    if bool(args.native_client) != bool(args.model):
        parser.error("--native-client and --model are a pair")
    import numpy as np
    with np.load(args.lab_root/"G1Cola"/args.case/"offline.npz", allow_pickle=False) as z:
        reference = z[args.side+"_targets_rad"].tolist()
    with fixture(args.build, args.assets, args.lab_root, case=args.case, reference=reference) as f:
        if args.native_client:
            command = [args.native_client, "--model", args.model, "--stats", ROOT/"config/n17_stats.json"]
        else:
            command = [sys.executable, "-B", ROOT/"tools/n17_infer.py", "--lab-root", args.lab_root,
                       "--device", args.device, "--side", args.side]
        run = subprocess.run(command + ["--port", str(f["port"]), "--token-file", f["dir"]/"api.token"],
                             stdout=subprocess.PIPE, text=True, check=True, timeout=180)
        report = json.loads(run.stdout)
        if report.get("simulation") is not True or report.get("executed") is not False:
            raise RuntimeError("Not a shadow reply")
    result = f["result"]
    if result["writes"] or result["assessed"] != 1 or result["max_abs_error_rad"] > 1e-5:
        raise RuntimeError("Unexpected fixture output")
    print(json.dumps({"case": args.case, **result, **report}, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
