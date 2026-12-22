"""Calibrated JPEG inputs matching native_n17/front_rectifier.hpp and rgb.hpp."""

import base64
import io
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np
from PIL import Image

from stage_support import PROFILE, number, read_json, require, sha, vector


SIZE = [1920, 1080]
PORTS = {"front": "3.4", "left": "2.1.2", "right": "2.1.4"}
CONVENTION = ("p_parent_h = T_parent_camera @ [x_camera, y_camera, z_camera, 1]. "
              "Column vectors. Matrices stored by row.")
INTR = "invalid_camera_intrinsics"
EXTR = "invalid_camera_extrinsics"


def matrix(rows, n, code):
    require(isinstance(rows, list) and len(rows) == n, code)
    return np.stack([vector(row, n, code) for row in rows])


def check_mount(ext, key, digest):
    mount = ext["mounts"][key]
    require(mount["parent"] == ("torso_link" if key == "front" else f"{key}_wrist_yaw_link") and
            mount["optical_frame"] == f"{key}_usb_optical" and mount["port"] == PORTS[key] and
            mount["intrinsics_file"] == f"{key}-1920x1080.json", EXTR)
    require(mount["intrinsics_sha256"] == digest, "camera_pair_mismatch")
    pose, inverse = (matrix(mount[k], 4, EXTR) for k in ("T_parent_camera", "T_camera_parent"))
    rotation = pose[:3, :3]
    require(np.array_equal(pose[3], [0, 0, 0, 1]) and np.array_equal(pose[3], inverse[3]) and
            np.max(np.abs(rotation.T - inverse[:3, :3])) <= 1e-6 and
            np.max(np.abs(rotation.T @ pose[:3, 3] + inverse[:3, 3])) <= 1e-6 and
            np.max(np.abs(rotation @ rotation.T - np.eye(3))) <= 1e-6 and
            np.max(np.abs(np.cross(rotation[0], rotation[1]) - rotation[2])) <= 1e-6, EXTR)


def lens(config):
    k = matrix(config["K"], 3, INTR)
    require(k[0, 0] > 0 and k[1, 1] > 0 and 0 <= k[0, 2] < SIZE[0] and
            0 <= k[1, 2] < SIZE[1] and k[0, 1] == k[1, 0] == 0 and
            np.array_equal(k[2], [0, 0, 1]), INTR)
    return k[0, 0], k[1, 1], k[0, 2], k[1, 2]


def projection(intr, key, wide):
    preview = intr["rectified_preview"]
    require(intr["camera"] == key and intr["port"] == PORTS[key] and intr["model"] == "fisheye" and
            intr["image_size"] == preview["image_size"] == SIZE and preview["model"] == "pinhole" and
            preview["D"] == [0] * 5 and intr["distortion_order"] == ["k1", "k2", "k3", "k4"], INTR)
    fx, fy, cx, cy = lens(intr)
    px, py, u0, v0 = lens(preview)
    k1, k2, k3, k4 = vector(intr["D"], 4, INTR)
    # Compute the training crop directly in the rectified plane. No guessed depth.
    u = np.arange(1, 1920, 3) if wide else np.arange(420, 1500)
    v = np.arange(1, 1080, 3) if wide else np.arange(1080)
    x, y = (u - u0) / px, (v[:, None] - v0) / py
    r = np.sqrt(x*x + y*y)
    theta = np.arctan(r)
    t2 = theta * theta
    t4 = t2 * t2
    t6, t8 = t4 * t2, t4 * t4
    require(np.all(1 + 3*k1*t2 + 5*k2*t4 + 7*k3*t6 + 9*k4*t8 > 0), INTR)
    warped = theta * (1 + k1*t2 + k2*t4 + k3*t6 + k4*t8)
    scale = np.divide(warped, r, out=np.ones_like(r), where=r != 0)
    a, b = fx*x*scale + cx, fy*y*scale + cy
    require(a.min() >= 0 and b.min() >= 0 and a.max() <= 1919 and b.max() <= 1079, INTR)
    ax = np.rint(a[len(v)//2, [0, -1]].astype(np.float32) * 32)
    by = np.rint(b[[0, -1], len(u)//2].astype(np.float32) * 32)
    require(ax[1] - ax[0] >= 32 and by[1] - by[0] >= 32, INTR)
    return cv2.convertMaps(a.astype(np.float32), b.astype(np.float32), cv2.CV_16SC2)


def prepared(encoded, digest, mapping, wide):
    data = base64.b64decode(encoded, validate=True)
    require(sha(data) == digest, "frame_hash_mismatch")
    with Image.open(io.BytesIO(data), formats=["JPEG"]) as jpeg:
        require(jpeg.size == tuple(SIZE), "invalid_camera_frame")
        rgb = np.asarray(jpeg.convert("RGB"))
    rect = cv2.remap(rgb, *mapping, interpolation=cv2.INTER_LINEAR)
    if wide:
        resized = cv2.resize(rect, (455, 256), interpolation=cv2.INTER_AREA)
        crop = cv2.resize(resized[6:249, 11:443], (455, 256), interpolation=cv2.INTER_AREA)
        return np.asarray(Image.fromarray(crop).resize((448, 256), Image.Resampling.BICUBIC))
    square = cv2.resize(rect, (224, 224), interpolation=cv2.INTER_AREA)
    resized = cv2.resize(square, (256, 256), interpolation=cv2.INTER_AREA)
    return cv2.resize(resized[6:249, 6:249], (256, 256), interpolation=cv2.INTER_AREA)


class Camera:
    def __init__(self, args, wide):
        directory = args.camera_calibration
        ext, mount_sha = read_json(directory / "handeye-extrinsics.json", EXTR)
        require(ext["schema"] == "g1-usb-handeye-v1" and ext["image_size"] == SIZE and
                ext["translation_unit"] == "m" and ext["body_reference"] == "torso_link" and
                ext.get("convention", CONVENTION) == CONVENTION and
                ext["optical_axes"] == ["right", "down", "forward"], EXTR)
        self.maps = []
        sources = {"front": (directory, args.camera_id)}
        if wide:
            sources.update(left=(args.left_calibration, args.left_camera_id),
                           right=(args.right_calibration, args.right_camera_id))
        for key, (folder, expected) in sources.items():
            # UI imports store a pair of JSONs per camera. All selected intrinsics
            # must be bound by the same hand-eye calibration as the front view.
            require(folder and folder.is_absolute() and expected, "invalid_camera_calibration")
            if folder != directory:
                _, other_sha = read_json(folder / "handeye-extrinsics.json", EXTR)
                require(other_sha == mount_sha, "camera_pair_mismatch")
            intr, digest = read_json(folder / f"{key}-1920x1080.json", INTR)
            check_mount(ext, key, digest)
            require(expected == sha((digest + mount_sha).encode())[:16], "camera_pair_mismatch")
            if key == "front":
                self.id = expected
            self.maps.append(projection(intr, key, wide))
        self.wide = wide
        self.route = "observation12000" if wide else "observation"
        self.pool = ThreadPoolExecutor(max_workers=3) if wide else None

    def images(self, obs, row):
        row.update(camera_id=self.id, camera_view="front_rectified")
        if not self.wide:
            return prepared(obs["jpeg_base64"], obs["image_id"], self.maps[0], False)[None]
        spread = obs["camera_spread_ms"]
        require(obs["profile"] == PROFILE, "profile_mismatch")
        require(number(spread) and 0 <= spread < 50, "camera_not_synchronized")
        hashes = [obs[f"{key}_image_id"] for key in PORTS]
        require(all(len(h) == 64 for h in hashes) and sha("".join(hashes).encode()) == obs["image_id"],
                "frame_hash_mismatch")
        row.update(num_images=3, camera_spread_ms=spread, profile=PROFILE, camera_view="front_left_right_rectified")
        fields = ("jpeg_base64", "left_jpeg_base64", "right_jpeg_base64")
        frames = [self.pool.submit(prepared, obs[k], h, m, True) for k, h, m in zip(fields, hashes, self.maps)]
        return np.stack([f.result() for f in frames])
