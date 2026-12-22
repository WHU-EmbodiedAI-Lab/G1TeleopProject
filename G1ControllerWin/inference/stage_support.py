"""Stage C wire profile and numeric adapter. Keep in sync with robot_cpp/src/n17.cpp."""

import hashlib
import json
import math
from pathlib import Path

import numpy as np


SCHEMA = "g1.brainco.stage_c.v1"
PROFILE = "checkpoint-12000"
MAX_ID = 2**53 - 1
SIDES = ("left", "right")
ARMS = ("shoulder_pitch", "shoulder_roll", "shoulder_yaw", "elbow", "wrist_roll",
        "wrist_pitch", "wrist_yaw")
HANDS = ("thumb_metacarpal", "thumb_proximal", "index_proximal", "middle_proximal",
         "ring_proximal", "pinky_proximal")
NAMES = ([f"{side}_{joint}_joint" for joint in ARMS for side in SIDES] +
         [f"{side}_{joint}_joint" for side in SIDES for joint in HANDS])


class Rejected(Exception):
    """Only these fields may reach the supervising process."""

    def __init__(self, code, **diagnostics):
        super().__init__(code)
        self.fields = dict(error=code, **diagnostics)


def require(condition, code):
    if not condition:
        raise Rejected(code)


def counter(row, key):
    n = row.get(key)
    require(type(n) is int and 0 < n <= MAX_ID, "invalid_counter")
    return n


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read_json(path, code):
    try:
        require(path.is_file() and not path.is_symlink(), code)
        with path.open("rb") as f:
            raw = f.read(1024 * 1024 + 1)
        require(0 < len(raw) <= 1024 * 1024, code)
        obj = json.loads(raw)
        require(isinstance(obj, dict), code)
        return obj, sha(raw)
    except (ValueError, OSError) as exc:
        raise Rejected(code) from exc


def number(x):
    return type(x) in (int, float) and math.isfinite(x) and abs(x) <= 3.4028234663852886e38


def vector(values, size, code):
    require(isinstance(values, list) and len(values) == size and all(map(number, values)), code)
    return np.asarray(values, dtype=np.float64)


class Adapter:
    def __init__(self, folder, wide, fallback):
        path = folder / "n17_stats.json"
        self.custom = path.is_file() or path.is_symlink() or path.exists()
        code = "model_stats_invalid"
        if not self.custom:
            require(not wide, code)
            here = Path(__file__).resolve().parent
            path = fallback or here / "n17_stats.json"
            if not fallback and not path.exists():  # repository checkout
                path = here.parent.parent / "robot_cpp" / "config" / "n17_stats.json"
        stats, _ = read_json(path, code)
        require(stats.get("slot") == "new_embodiment" and
                stats.get("action_rep") == ["ABSOLUTE", "ABSOLUTE"] and
                stats.get("valid_horizon") == 16 and stats.get("padded_horizon") == 40 and
                stats.get("control_hz") == 20 and stats.get("clip_outliers") is True, code)
        require(stats.get("joint_names") == NAMES, "n17_joint_order_mismatch")

        def bounds(kind):
            item = stats.get(kind)
            require(isinstance(item, dict), code)
            lo, hi = (vector(item.get(k), 26, code) for k in ("q01", "q99"))
            require(np.all(hi >= lo), code)
            return lo, hi - lo

        self.low, self.span = bounds("state")
        self.action_low, self.action_span = bounds("action")

    def state(self, obs):
        require(obs.get("simulation") is False and obs.get("shadow_only") is False and
                obs.get("target_supported") is True, "targets_unavailable")
        require(obs.get("schema") == SCHEMA and obs.get("joint_names") == NAMES and
                obs.get("valid_steps") == 16 and obs.get("padded_steps") == 40 and
                obs.get("step_ms") == 50, "profile_mismatch")
        q = vector(obs.get("state_rad"), 26, "invalid_observation")
        normalized = vector(obs.get("normalized_state"), 26, "invalid_observation")
        require(np.all(np.abs(normalized) <= 1), "invalid_observation")
        if self.custom:
            # Round the measured value and the unit coordinate independently.
            usable = self.span > 1e-8 + 1e-5 * np.abs(self.low)
            unit = ((q.astype(np.float32)[usable] - self.low[usable]) / self.span[usable]).astype(np.float32)
            normalized.fill(0)
            normalized[usable] = np.clip(2 * unit - 1, -1, 1)
        state = np.zeros((1, 1, 132), dtype=np.float32)
        state[0, 0, :26] = normalized
        return state, q

    def decode(self, actions):
        unit = (np.clip(actions[:16], -1, 1) + 1) / 2
        return (self.action_low + unit * self.action_span).astype(np.float32)
