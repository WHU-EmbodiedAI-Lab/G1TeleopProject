"""Exercise the real native client against a private loopback stub and synthetic engine.

Run with Python 3 and C++17, curl, OpenSSL, turbojpeg and cjpeg installed.
Pass --prefix DIR for a non-system toolchain. No model, camera, DDS or robot required.
"""
import argparse
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import tempfile
import threading


ROOT = Path(__file__).resolve().parents[1]
NATIVE = ROOT / "tools/native_n17"
STATS = ROOT / "config/n17_stats.json"
CAMERA = ROOT.parent / "G1Controller/Sources/G1Controller/Model/FrontCamera"
SCHEMA = "g1.brainco.stage_c.v1"
ENGINE = r"""
#include "engine.hpp"
struct StageC::Impl {};
StageC::StageC(const std::string &, const std::string &) {}
StageC::~StageC() = default;
void StageC::set_prompt(const std::string &, const std::vector<int64_t> &) {
    throw std::runtime_error("instruction_incompatible");
}
StageC::Actions StageC::infer(std::vector<unsigned char> &, const State &state) {
    Actions actions{};
    actions[0][0] = state[0];
    return actions;
}
"""


def build(tmp, prefix):
    engine = tmp / "stub.cpp"
    engine.write_text(ENGINE)
    flags = []
    if prefix:
        flags = ["-isystem", prefix / "include", "-L", prefix / "lib", f"-Wl,-rpath,{prefix}/lib"]
    exe = tmp / "test_client"
    subprocess.run([os.environ.get("CXX", "c++"), "-std=c++17", "-I", ROOT / "include", "-I",
                    ROOT / "vendor", "-I", NATIVE, *flags, NATIVE / "client.cpp", ROOT / "src/n17.cpp",
                    engine, "-lcurl", "-lcrypto", "-lturbojpeg", "-o", exe], check=True)
    (tmp / "manifest.json").write_text(json.dumps(dict(side="right", profile=SCHEMA, backend="libtorch",
                                                      device="mps" if sys.platform == "darwin" else "cuda",
                                                      prompt="pick and place")))
    (tmp / "stage_c.pt").touch()
    return [exe, "--model", tmp, "--stats", STATS]


def main(tmp, prefix):
    cmd = build(tmp, prefix)
    token = secrets.token_hex(32)
    key = tmp / "fake.token"
    key.write_text(token)
    key.chmod(0o600)
    jpeg = subprocess.check_output([prefix / "bin/cjpeg" if prefix else "cjpeg"],
                                   input=b"P5\n1920 1080\n255\n" + bytes(range(256)) * 8100)
    obs = dict(runtime_id=23, epoch=81, sample=1, simulation=False, shadow_only=False,
               target_supported=True, schema=SCHEMA, image_id=hashlib.sha256(jpeg).hexdigest(),
               jpeg_base64=base64.b64encode(jpeg).decode(), valid_steps=16, padded_steps=40, step_ms=50,
               joint_names=json.loads(STATS.read_text())["joint_names"],
               normalized_state=[0] * 26, state_rad=[0] * 26)
    detail = dict(step=11, selected_joint="left_shoulder_pitch_joint", selected_delta_rad=0.49,
                  limit_rad=0.4)
    calls = []

    class Stub(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, status, body):
            assert self.headers["Authorization"] == "Bearer " + token
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            assert self.path == "/v2/n17/observation"
            calls.append("GET")
            if case == "camera_unavailable":
                return self.reply(409, dict(error=case))
            item = dict(obs, sample=calls.count("GET"))
            if item["sample"] > 1:
                item["epoch"] = 83 if case == "stale_epoch" else 82
                if case == "stale_runtime":
                    item["runtime_id"] += 1
            if case == "corrupt":
                item["image_id"] = "0" * 64
            if case == "shadow":
                item.update(shadow_only=True, simulation=True, target_supported=False)
            self.reply(200, item)

        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert payload["image_id"] == obs["image_id"]
            assert set(payload) == ({"image_id", "epoch", "runtime_id", "sample", "schema", "format", "actions"}
                                    | (set() if case == "shadow" else {"seq"}))
            if case == "shadow":
                assert self.path == "/v2/n17/prediction"
                calls.append("SHADOW")
                return self.reply(200, dict(payload, shadow_only=True, executed=False, age_ms=1,
                                            stale_sample=False, target_expired=False, horizon_elapsed=False,
                                            first_arm_delta_max_rad=0.1))
            assert self.path == "/v2/n17/target"
            calls.append("POST")
            if case == "custom_stats":
                assert abs(payload["actions"][0][0] - (-0.3)) < 1e-6
            assert payload["seq"] == calls.count("POST") == payload["sample"]
            if case in ("api_unavailable", "invalid_finger", "target_too_far"):
                extra = detail if case == "target_too_far" else {}
                return self.reply(409, dict(error=case, unrelated=token, **extra))
            if case == "rejected_200":
                return self.reply(200, dict(accepted=False, error="locked"))
            self.reply(200, dict(accepted=True, seq=payload["seq"], step=11, hands=True, epoch=82,
                                 sample=0 if case == "bad_ack" else payload["sample"]))

    with http.server.HTTPServer(("127.0.0.1", 0), Stub) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        live = cmd + ["--port", str(server.server_port), "--token-file", key]
        assert json.loads(subprocess.check_output(cmd + ["--benchmark", "1"]))["mode"] == "offline"
        assert not calls
        case = "shadow"
        assert json.loads(subprocess.check_output(live))["executed"] is False
        assert calls == ["GET", "SHADOW"]
        calls.clear()
        info = json.loads(subprocess.check_output([cmd[0], "--check-camera", CAMERA]))
        assert info["valid"] and len(info["id"]) == 16 and len(info["center_ray_torso"]) == 3
        opts = ["--camera-calibration", CAMERA, "--camera-id", info["id"]]
        calibrated = json.loads(subprocess.check_output(live + opts))
        assert calls == ["GET", "SHADOW"] and calibrated["camera_id"] == info["id"]
        assert calibrated["camera_view"] == "front_rectified" and len(calibrated["model_rgb_sha256"]) == 64
        calls.clear()
        case = "guarded"
        sample = json.loads(subprocess.check_output(live + opts + ["--execute"]))
        assert calls == ["GET", "POST"] and sample["accepted"]
        assert sample["model_rgb_sha256"] == calibrated["model_rgb_sha256"]
        calls.clear()
        broken = tmp / "mismatched"
        broken.mkdir()
        for path in CAMERA.glob("*.json"):
            (broken / path.name).write_bytes(path.read_bytes())
        with (broken / "front-1920x1080.json").open("ab") as stream:
            stream.write(b"\n")
        mismatch = subprocess.run([cmd[0], "--check-camera", broken], capture_output=True)
        assert mismatch.returncode == 1 and json.loads(mismatch.stdout)["error"] == "camera_pair_mismatch"
        for args in [opts[:-1] + ["wrong"], ["--camera-calibration", broken], ["--camera-id", info["id"]],
                     opts + opts, ["--camera-calibration", tmp / "missing"]]:
            invalid = subprocess.run(live + args + ["--execute"], capture_output=True, timeout=5)
            assert invalid.returncode == 1 and not calls
            assert json.loads(invalid.stdout)["error"] in {"invalid_camera_intrinsics",
                                                            "camera_pair_mismatch", "invalid_camera_calibration"}
        print("calibration validated before GET; identical local input in both modes; wire envelope preserved")
        case = "preflight"
        guarded = ["--expected-runtime", "23", "--expected-epoch", "81"]
        prepare = ["--prepare", *guarded, "--expected-side", "right"]
        for args in [
            guarded,  # Shadow mode cannot request a control lease.
            ["--prepare", *guarded],
            ["--prepare", "--expected-side", "right"],
            [*prepare, "--execute"],
            [*prepare, "--allow-live-read-only"],
            [*prepare, "--expected-side", "right"],
            [*prepare[:-1], "left"],
            ["--execute", *guarded[:2]],
            ["--execute", *guarded[2:]],
            ["--execute", *guarded, *guarded[:2]],
            *[["--execute", *guarded[:3], v] for v in
              ("0", "-1", "1.0", str(2 ** 53), str(2 ** 64))],
        ]:
            result = subprocess.run(live + args, capture_output=True, timeout=5)
            assert result.returncode == 1 and not calls, (args, calls)
        assert subprocess.run(cmd + ["--benchmark", "1", *guarded],
                              capture_output=True, timeout=5).returncode == 1
        dispatch = "execute right 81 23\n"
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb") as stream:
            with os.fdopen(writer, "wb") as sender:
                sender.write(dispatch.encode())
            early = subprocess.run(live + prepare, stdin=stream, capture_output=True, timeout=5)
            assert early.returncode == 1 and json.loads(early.stdout)["error"] == "invalid_dispatch" and not calls

        def prepared(command, error=None, expected_calls=()):
            calls.clear()
            with subprocess.Popen(live + prepare, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  text=True) as child:
                try:
                    assert select.select([child.stdout], [], [], 5)[0]
                    assert json.loads(child.stdout.readline()) == dict(mode="ready", side="right", epoch=81,
                                                                      runtime_id=23, prompt="pick and place")
                    assert child.poll() is None and not calls
                    output, _ = child.communicate(command, timeout=5)
                    assert calls == list(expected_calls)
                    assert child.returncode == (1 if error else 0)
                    if command:
                        outcome = json.loads(output)
                        assert outcome["error"] == error and outcome["accepted"] == (not error)
                    else:
                        assert not output
                finally:
                    if child.poll() is None:
                        child.kill()

        prepared("")
        for invalid in ("execute left 81 23\n", "execute right 81 1\n", "execute right 83 23\n",
                        "execute right 81 23 more\n", dispatch.rstrip(), "\n"):
            prepared(invalid, "invalid_dispatch")
        obs["epoch"] = 82
        prepared(dispatch, "stale_epoch", ["GET"])
        obs["epoch"] = 81
        prepared(dispatch, expected_calls=["GET", "POST"])
        case = "custom_stats"
        custom = json.loads(STATS.read_text())
        custom["state"]["q01"][0], custom["state"]["q99"][0] = 0, 1
        custom["action"]["q01"][0], custom["action"]["q99"][0] = -0.3, 0.3
        stats = tmp / "n17_stats.json"
        stats.write_text(json.dumps(custom))
        prepared(dispatch, expected_calls=["GET", "POST"])
        calls.clear()
        stats.write_text("{}")
        invalid = subprocess.run(live + prepare, stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
        assert invalid.returncode == 1 and json.loads(invalid.stdout)["error"] == "model_stats_invalid" and not calls
        stats.unlink()
        case = "preflight"
        print("prepare waits, validates a single dispatch and binds matching model input/output statistics")
        for runtime, epoch, expected in [(24, 81, "stale_runtime"), (23, 80, "stale_epoch"),
                                         (23, 2 ** 53 - 1, "stale_epoch")]:
            calls.clear()
            result = subprocess.run(live + ["--execute", "--expected-runtime", str(runtime),
                                            "--expected-epoch", str(epoch), "--samples", "3"],
                                    capture_output=True, timeout=5)
            assert result.returncode == 1 and calls == ["GET"] and json.loads(result.stdout)["error"] == expected
        print("startup expectations validated; no POST on stale or invalid session")
        for case, expected, posts in [
            ("granted", None, 3),
            ("guarded", None, 3),
            ("stale_epoch", "stale_epoch", 1),
            ("stale_runtime", "stale_runtime", 1),
            ("bad_ack", "invalid_counter", 1),
            ("corrupt", "invalid_observation", 0),
            ("camera_unavailable", "camera_unavailable", 0),
            ("api_unavailable", "api_unavailable", 1),
            ("invalid_finger", "invalid_finger", 1),
            ("target_too_far", "target_too_far", 1),
            ("rejected_200", "locked", 1),
        ]:
            calls.clear()
            args = [] if case == "granted" else guarded
            result = subprocess.run(live + ["--samples", "3", "--execute", *args], capture_output=True,
                                    text=True, timeout=5)
            assert result.returncode == (1 if expected else 0), (case, result)
            assert token not in result.stdout and token not in result.stderr
            lines = [json.loads(line) for line in result.stdout.splitlines()]
            assert len(lines) == calls.count("GET") == (3 if not expected else
                                                      2 if case.startswith("stale_") else 1)
            assert calls.count("POST") == posts, (case, calls)
            assert all(line["accepted"] for line in lines[:-1])
            row = lines[-1]
            assert row["error"] == expected and row["accepted"] == (not expected), (case, row)
            if case == "target_too_far":
                assert all(row[k] == v for k, v in detail.items())
                assert row["first_step_limit_rad"] == .4 and row["first_step_rad"] > 0
            print(case, calls, row["error"])
        server.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path)
    with tempfile.TemporaryDirectory(prefix="native-client-test-") as folder:
        main(Path(folder), parser.parse_args().prefix)
