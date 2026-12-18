"""Offline CLI checks only. No service, external network, DDS, or real credentials."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
from fixture_server import setup_keys, ROOT


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, default=Path("build"))
    parser.add_argument("--assets", type=Path, default=ROOT / "assets")
    args = parser.parse_args()
    server = args.build.resolve() / "g1_server"
    with tempfile.TemporaryDirectory(prefix="g1-config-") as temporary:
        folder = Path(temporary)
        setup_keys(folder)
        keys = folder / "keys"
        subprocess.run([server, "--init-keys", keys], check=True)
        first = (keys / "mac.token").read_bytes()
        assert (keys / "api.token").read_bytes() != first
        assert subprocess.run([server, "--init-keys", keys], capture_output=True).returncode == 1
        assert (keys / "mac.token").read_bytes() == first
        peers = keys / "peers.json"
        peers.write_bytes((ROOT / "config/peers.example.json").read_bytes())
        peers.chmod(0o600)
        cfg = json.loads((ROOT / "config/server.example.json").read_text())
        cfg.update(keys=str(keys), assets=str(args.assets.resolve()), usb_dir=str(folder),
                   n17_stats=str(ROOT/"config/n17_stats.json"),
                   vuer_cert=str(folder/"cert.pem"), vuer_key=str(folder/"key.pem"))
        filename = folder / "service.json"

        def check(expected):
            filename.write_text(json.dumps(cfg))
            result = subprocess.run([server, "--check", filename], capture_output=True)
            assert result.returncode == expected, result.stderr
            assert first.strip() not in result.stdout + result.stderr

        check(0)
        assert cfg["mac_stop_only"] is True and cfg["vision_independent"] is True
        assert cfg["n17_targets"] is False
        for key, value in (("devices", {"front": "relative"}), ("devices", {}),
                           ("converter", "relative"), ("usb_port", -1), ("vuer_port", 8102),
                           ("mac_stop_only", "true"), ("vision_independent", 0),
                           ("launcher_port", 65536), ("ipc", "off"),
                           ("ipc_hb", "tcp://localhost"), ("ipc_data", "ipc://@xr_teleoperate_hb.ipc")):
            old = cfg.get(key)
            cfg[key] = value
            check(1)
            if old is None:
                del cfg[key]
            else:
                cfg[key] = old
        token = folder / "token"
        original = token.read_bytes()
        token.write_text("z" * 64)
        check(1)
        token.write_bytes(original)
        cfg["n17_targets"] = True
        check(1)
        cfg["n17_enabled"] = True
        check(0)
        cfg["mac_stop_only"] = False
        check(0)
        peers.chmod(0o644)
        check(1)
        peers.chmod(0o600)
        cfg["calibrated_hand_ranges"] = [[0, 1]] * 11
        check(1)
        del cfg["calibrated_hand_ranges"]
        cfg["vuer_key"] = str(folder / "missing.pem")
        check(1)
    print("Offline startup checks passed. Temporary credentials removed.")


if __name__ == "__main__":
    main()
