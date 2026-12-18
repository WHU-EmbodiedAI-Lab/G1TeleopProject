"""Exercise the offline exporter with synthetic data. Optional legacy parity check."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import cv2
import numpy as np
import pyarrow.parquet as parquet


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE, **kwargs).stdout


def check(condition, message):
    if not condition:
        raise ValueError(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("writer_test", type=Path)
    parser.add_argument("converter", type=Path)
    parser.add_argument("--ffmpeg", type=Path, required=True)
    parser.add_argument("--legacy", type=Path, help="Optional original convert_to_lerobot.py")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        raw, out = root / "raw", root / "out"
        raw.mkdir()
        exe = root / "ffmpeg"
        exe.symlink_to(args.ffmpeg.resolve(strict=True))
        run(exe, "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=96x64:rate=30",
            "-frames:v", "1", root / "fixture.jpg")
        run(args.writer_test, raw, root / "fixture.jpg")
        (raw / "episode_0002").mkdir()
        (raw / "episode_0002/data.json").write_text('{"data":[')
        cli = [args.converter, "--raw", raw, "--out", out, "--task", "验收", "--ffmpeg", exe]
        check("EPISODES=2 FRAMES=22" in run(*cli, "--dry-run") and not out.exists(), "Dry run wrote files")
        for switch in [[], [], ["--force"]]:
            check("EPISODES=2 FRAMES=22" in run(*cli, *switch), "Incremental conversion failed")
        meta = out / "meta"
        check(json.loads((meta/"source_map.json").read_text()) == {"episode_0000": 0, "episode_0001": 1},
              "Incorrect source map")
        data = sorted(out.rglob("*.parquet"))
        videos = sorted(out.rglob("*.mp4"))
        check(len(data) == len(videos) == 2, "Missing or duplicate outputs")
        counts = [12, 10]
        for i, (path, video, count) in enumerate(zip(data, videos, counts)):
            t = parquet.read_table(path)
            check(t.num_rows == count and t.num_columns == 8, "Parquet schema")
            for column in ("observation.state", "action"):
                np.testing.assert_array_equal(t[column].to_pylist(),
                                              np.tile((np.arange(41)/100).astype(np.float32), (count, 1)))
            np.testing.assert_array_equal(t["index"].to_pylist(), sum(counts[:i]) + np.arange(count))
            np.testing.assert_array_equal(t["next.done"].to_pylist(), np.arange(count) == count - 1)
            cap = cv2.VideoCapture(str(video))
            decoded = 0
            while True:
                ok, frame = cap.read()
                if not ok:
                    break
                check(frame.shape == (64, 96, 3), "Unexpected resolution")
                decoded += 1
            cap.release()
            check(decoded == count, "Incorrect decoded video length")
        if args.legacy:
            legacy = root / "legacy"
            # FFmpeg 9 removed -vsync, which the original script still passes.
            # Use its built-in OpenCV fallback. Only metadata and Parquet depend
            # on the old converter. Decode and count the new MP4s independently.
            env = {**os.environ, "PATH": ""}
            run(sys.executable, "-B", args.legacy, "--raw", raw, "--out", legacy, "--task", "验收", env=env)
            for p in meta.iterdir():
                expected = (legacy / "meta" / p.name).read_text()
                rows = lambda contents: ([json.loads(line) for line in contents.splitlines()]
                                         if p.suffix == ".jsonl" else json.loads(contents))
                check(rows(p.read_text()) == rows(expected), f"Metadata differs in {p.name}")
            for p in data:
                check(parquet.read_table(p).equals(parquet.read_table(legacy / p.relative_to(out))),
                      "Legacy Parquet data differs")
            print("Legacy Parquet and all five metadata files matched")
        print("Episode export passed: 22 decoded frames, two episodes, dry run, repeat and force")


if __name__ == "__main__":
    main()
