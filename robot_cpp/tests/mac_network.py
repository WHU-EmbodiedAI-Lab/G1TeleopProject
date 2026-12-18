"""Compile and exercise the unmodified Mac transport against the local replay runtime."""
import argparse
import http.client
import json
from pathlib import Path
import subprocess
import tempfile

from fixture_server import fixture


def check_removed_commands(info):
    """An old console with valid credentials may still read and stop, never grant motion."""
    token = (info["dir"] / "mac.token").read_text().strip()
    for route in ("supervise", "release", "heartbeat", "mode", "reset", "restart"):
        client = http.client.HTTPConnection("127.0.0.1", info["port"], timeout=2)
        try:
            client.request("POST", "/v1/mac/" + route, b"{}", {
                "Authorization": "Bearer " + token, "Content-Type": "application/json"})
            response = client.getresponse()
            assert response.status == 403 and json.loads(response.read())["error"] == "mac_stop_only"
        finally:
            client.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("mac", "build", "assets", "lab-root"):
        parser.add_argument("--" + option, type=Path, required=True)
    args = parser.parse_args()
    sources = args.mac / "Sources" / "G1Controller"
    files = ["Transport.swift", "ControlStatus.swift", "TrafficMeter.swift"]
    # The control-only harness does not open any camera. Current camera sources
    # require app resources and the display calibration store, covered by SwiftPM.
    if not (sources / "CameraDisplaySettings.swift").exists():
        files.append("CameraTransport.swift")
    # Older supervisors predate the restart endpoint and runtime identity field.
    flags = []
    stop_only = "var macStopOnly:" in (sources / "Transport.swift").read_text()
    if stop_only:
        flags += ["-D", "HAS_MAC_STOP_ONLY"]
    if "case restart(" in (sources / "Transport.swift").read_text():
        flags += ["-D", "HAS_RESTART"]
    if "case release(" in (sources / "Transport.swift").read_text():
        flags += ["-D", "HAS_RELEASE"]
    if "var validRuntime:" in (sources / "ControlStatus.swift").read_text():
        flags += ["-D", "HAS_RUNTIME"]
    with tempfile.TemporaryDirectory(prefix="g1-swift-transport-") as tmp:
        executable = Path(tmp) / "check"
        subprocess.run(["swiftc", *flags, *(sources / name for name in files),
                        Path(__file__).with_suffix(".swift"), "-o", executable], check=True)
        with fixture(args.build, args.assets, args.lab_root, mac_stop_only=stop_only,
                     vision_independent=stop_only) as info:
            if stop_only:
                check_removed_commands(info)
            credentials = "".join((info["dir"] / f"{role}.token").read_text() for role in ("mac", "api"))
            subprocess.run([executable, str(info["port"])], input=credentials,
                           text=True, check=True, timeout=20)
        result = info["result"]
        if result["writes"] or result["assessed"]:
            raise RuntimeError("Expected no simulated device writes or model actions")
        print("Replay fixture shut down with zero device writes and zero model actions.")


if __name__ == "__main__":
    main()
