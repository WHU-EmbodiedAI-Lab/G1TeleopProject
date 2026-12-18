"""Offline numerical check of Mac Stage C preprocessing against OpenCV, without Torch or a robot."""
import argparse
import copy
import json
import os
from pathlib import Path
import subprocess
import tempfile

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
PROBE = r"""
#include "rgb.hpp"
#include <iostream>
#include <iterator>
int main() try {
    using J = nlohmann::json;
    std::string cfg;
    std::getline(std::cin, cfg);
    auto pair = J::parse(cfg);
    retina::FrontRectifier camera(pair[0], pair[1]);
    const auto jpeg = retina::Bytes(std::istreambuf_iterator<char>(std::cin), {});
    auto raw = retina::prepare(jpeg);
    auto calibrated = retina::prepare(jpeg, &camera);
    std::cout << J::array({camera.origin(), camera.ray(959.5, 539.5), camera.ray(1200., 760.)}) << '\n';
    for (const auto *data : {&raw, &calibrated})
        std::cout.write(reinterpret_cast<const char *>(data->data()), data->size());
} catch (const std::exception &e) {
    std::cerr << e.what();
    return 1;
}
"""


def build(exe, prefix):
    args = [os.environ.get("CXX", "c++"), "-std=c++17", "-O2", "-ffp-contract=off", "-I",
            ROOT / "tools/native_n17", "-I", ROOT / "vendor"]
    if prefix:
        args += ["-isystem", prefix / "include", "-L", prefix / "lib", f"-Wl,-rpath,{prefix}/lib"]
    subprocess.run([*args, "-x", "c++", "-", "-lturbojpeg", "-o", exe], input=PROBE.encode(), check=True)


def prepare(full):
    square = cv2.resize(full[:, 420:1500], (224, 224), interpolation=cv2.INTER_AREA)
    up = cv2.resize(square, (256, 256), interpolation=cv2.INTER_AREA)
    return cv2.resize(up[6:249, 6:249], (256, 256), interpolation=cv2.INTER_AREA)


def probe(exe, pair, jpeg=b""):
    data = json.dumps(pair).encode() + b"\n" + jpeg
    return subprocess.run([exe], input=data, capture_output=True, timeout=10)


def check_frame(exe, pair, jpeg, label):
    result = probe(exe, pair, jpeg)
    assert result.returncode == 0, result.stderr
    header, data = result.stdout.split(b"\n", 1)
    actual = np.frombuffer(data, dtype=np.uint8).reshape(2, 256, 256, 3)
    intrinsics, extrinsics = pair
    pose = np.array(extrinsics["mounts"]["front"]["T_parent_camera"])
    p = np.array(intrinsics["rectified_preview"]["K"], dtype=float)
    reference = [pose[:3, 3]]
    for uv in [(959.5, 539.5), (1200., 760.)]:
        ray = pose[:3, :3] @ np.linalg.solve(p, [*uv, 1.])
        reference.append(ray / np.linalg.norm(ray))
    np.testing.assert_allclose(json.loads(header), reference, rtol=0, atol=1e-12)
    maps = cv2.fisheye.initUndistortRectifyMap(np.array(intrinsics["K"], dtype=float),
                                              np.array(intrinsics["D"], dtype=float),
                                              np.eye(3), p, (1920, 1080), cv2.CV_32FC1)
    rgb = cv2.imdecode(np.frombuffer(jpeg, dtype=np.uint8),
                       cv2.IMREAD_COLOR | cv2.IMREAD_IGNORE_ORIENTATION)[:, :, ::-1]
    corrected = cv2.remap(rgb, *maps, cv2.INTER_LINEAR)
    expected = np.stack([prepare(rgb), prepare(corrected)])
    error = np.abs(actual.astype(int) - expected)
    print(label, "max raw/calibrated error", error.max(axis=(1, 2, 3)).tolist(),
          "differing channels", (error != 0).sum(axis=(1, 2, 3)).tolist())
    assert not np.array_equal(actual[0], actual[1])
    # INTER_AREA can differ in the last round-off bit with SIMD or FMA.
    assert error.max() <= 1 and error.mean() < .001


def check_invalid(exe, pair):
    for side, path, value in [
        (0, ["K", 0, 0], 0), (0, ["K", 0, 0], 1e-30), (0, ["K", 0, 1], 2), (0, ["K", 1, 2], 1080),
        (0, ["K", 2], [0, 0]), (0, ["D"], [0., 0.]), (0, ["D", 0], False),
        (0, ["D", 0], -2.), (0, ["rectified_preview", "K", 0, 0], -1.),
        (0, ["rectified_preview", "D", 0], .1),
        (1, ["translation_unit"], "mm"), (1, ["optical_axes"], ["left", "down", "forward"]),
        (1, ["convention"], "Row vectors"),
        (1, ["mounts", "front", "parent"], "pelvis"),
        (1, ["mounts", "front", "T_parent_camera", 0, 0], 1.),
        (1, ["mounts", "front", "T_camera_parent", 2, 3], 0.),
    ]:
        bad = copy.deepcopy(pair)
        dest = bad[side]
        for key in path[:-1]:
            dest = dest[key]
        dest[path[-1]] = value
        result = probe(exe, bad)
        error = [b"invalid_camera_intrinsics", b"invalid_camera_extrinsics"][side]
        assert result.returncode == 1 and result.stderr == error, (path, result.stderr)
    bad = copy.deepcopy(pair)
    mount = bad[1]["mounts"]["front"]
    mount["T_parent_camera"] = mount["T_camera_parent"] = np.diag([-1, 1, 1, 1]).tolist()
    assert probe(exe, bad).stderr == b"invalid_camera_extrinsics"
    print("Invalid matrices, distortion, coordinate conventions and reflections rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path)
    parser.add_argument("--calibration", type=Path,
                        default=ROOT.parent / "G1Controller/Sources/G1Controller/Model/FrontCamera")
    parser.add_argument("frames", type=Path, nargs="*")
    args = parser.parse_args()
    pair = [json.loads((args.calibration / f).read_text())
            for f in ("front-1920x1080.json", "handeye-extrinsics.json")]
    with tempfile.TemporaryDirectory(prefix="front-rectifier-test-") as tmp:
        exe = Path(tmp) / "probe"
        build(exe, args.prefix)
        check_invalid(exe, pair)
        y, x = np.indices((1080, 1920), dtype=np.uint16)
        pattern = np.stack([x // 8, y // 5, ((x // 41 + y // 31) % 2) * 255], axis=-1).astype(np.uint8)
        jpeg = cv2.imencode(".jpg", pattern)[1].tobytes()
        check_frame(exe, pair, jpeg, "synthetic")
        for path in args.frames:
            check_frame(exe, pair, path.read_bytes(), path)


if __name__ == "__main__":
    main()
