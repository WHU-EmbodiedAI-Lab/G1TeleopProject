"""Offline tests for the PC2 launcher. Never load a model or contact a server."""
import contextlib
import io
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools/native_n17"))
from jetson_run import CAMERA_ID, ROOT, command


class LauncherTests(unittest.TestCase):
    def test_benchmark_never_reads_credentials(self):
        cmd = command(["benchmark", "right", "8"])
        self.assertEqual(cmd[-2:], ["--benchmark", "8"])
        for arg in ("--token-file", "--port", "--execute", "--allow-live-read-only"):
            self.assertNotIn(arg, cmd)

    def test_shadow_never_executes(self):
        for side in ("left", "right"):
            cmd = command(["shadow", side, "3"])
            self.assertEqual(cmd[cmd.index("--model") + 1], str(ROOT / side))
            self.assertIn("--allow-live-read-only", cmd)
            self.assertEqual(cmd[cmd.index("--samples") + 1], "3")
            self.assertEqual(cmd[cmd.index("--camera-id") + 1], CAMERA_ID)
            for arg in ("--execute", "--expected-runtime", "--expected-epoch"):
                self.assertNotIn(arg, cmd)

    def test_execute_keeps_both_checked_ids(self):
        cmd = command(["execute", "left", "24", "35"])
        self.assertEqual(cmd.count("--execute"), 1)
        self.assertNotIn("--allow-live-read-only", cmd)
        for opt, value in [("--expected-epoch", "24"), ("--expected-runtime", "35"),
                           ("--camera-id", CAMERA_ID), ("--port", "8765")]:
            self.assertEqual(cmd[cmd.index(opt) + 1], value)

    def test_rejects_extra_or_unbound_arguments(self):
        for args in ([], ["execute", "left"], ["execute", "right", "0", "42"],
                     ["execute", "right", "1", str(2**53)], ["execute", "../right", "1", "2"],
                     ["shadow", "right", "--execute"], ["shadow", "left", "1", "--execute"],
                     ["benchmark", "right", "1", "--port", "8765"], ["other", "left", "1"]):
            with self.subTest(args=args), contextlib.redirect_stdout(io.StringIO()) as captured:
                with self.assertRaises(SystemExit):
                    command(args)
                self.assertIs(json.loads(captured.getvalue())["accepted"], False)


if __name__ == "__main__":
    unittest.main()
