"""离线测试：在工程目录运行 python3 tools/test_simulator.py -v。"""

import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

if __package__:  # 兼容 python3 -m unittest tools.test_simulator
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import simulator
from mock_local import MockRobot

if __package__:
    sys.path.pop(0)


class OfflineTest(unittest.TestCase):
    def setUp(self):
        # 即使以后改动实现，单元测试也不能启动外部进程或打开网络连接。
        for target in ("socket.socket", "subprocess.Popen"):
            guard = patch(target, side_effect=AssertionError(f"离线测试禁止调用 {target}"))
            guard.start()
            self.addCleanup(guard.stop)


class SimulatorTests(OfflineTest):
    def test_only_supported_vision_runtimes_in_numeric_order(self):
        inventory = {"runtimes": [
            dict(name="iOS 27.2", version="27.2", isAvailable=True),
            dict(name="visionOS 1.2", version="1.2", isAvailable=True),
            dict(name="visionOS 27.2", version="27.2", isAvailable=False),
            dict(name="xrOS 2.0", version="2.0", isAvailable=True),
            dict(name="visionOS 26.9", version="26.9", isAvailable=True),
            dict(name="visionOS 26.10", version="26.10", isAvailable=True),
        ]}
        versions = [r["version"] for r in simulator.vision_runtimes(inventory)]
        self.assertEqual(versions, ["26.10", "26.9", "2.0"])

    def test_booted_phone_is_never_selected(self):
        inventory = {
            "runtimes": [dict(name="iOS 27.2", version="27.2", identifier="ios", isAvailable=True),
                         dict(name="visionOS 27.2", version="27.2", identifier="xr", isAvailable=True)],
            "devices": {
                "ios": [dict(udid="phone", state="Booted", isAvailable=True)],
                "xr": [dict(udid="inactive", state="Shutdown", isAvailable=True),
                       dict(udid="active", state="Booted", isAvailable=True)],
            },
        }
        with patch.object(simulator, "output", return_value=json.dumps(inventory)) as output:
            self.assertEqual(simulator.choose_device(False), "active")
            output.assert_called_once_with("xcrun", "simctl", "list", "-j")

    def test_simulator_launch_forces_loopback(self):
        with patch.object(sys, "argv", ["simulator.py", "--immersive"]), \
             patch.dict(os.environ, SIMCTL_CHILD_G1_HOST="example.invalid", G1_SIM_SSID="Office",
                        G1_SIM_HANDS="1", G1_SIM_WINDOW_CHECK="1", G1_SIM_VR_CYCLE_CHECK="1"), \
             patch.object(simulator, "choose_device", return_value="test-sim"), \
             patch.object(simulator, "build_install", return_value="test.bundle"), \
             patch.object(simulator, "local_services"), patch.object(simulator, "Event"), \
             patch.object(simulator, "run") as run:
            simulator.main()
        run.assert_called_once()
        self.assertEqual(run.call_args.args, ("xcrun", "simctl", "launch", "--terminate-running-process",
                                               "test-sim", "test.bundle"))
        env = run.call_args.kwargs["env"]
        self.assertEqual(env["SIMCTL_CHILD_G1_HOST"], "127.0.0.1")
        self.assertEqual(env["SIMCTL_CHILD_G1_AUTO_IMMERSIVE"], "1")
        self.assertEqual(env["SIMCTL_CHILD_G1_SIM_SSID"], "Office")
        self.assertEqual(env["SIMCTL_CHILD_G1_SIM_HANDS"], "1")
        self.assertEqual(env["SIMCTL_CHILD_G1_SIM_WINDOW_CHECK"], "1")
        self.assertEqual(env["SIMCTL_CHILD_G1_SIM_VR_CYCLE_CHECK"], "1")


class MockRobotTests(OfflineTest):
    def setUp(self):
        super().setUp()
        self.robot = MockRobot()

    def request(self, path, method="GET", panel=False):
        status, reply = self.robot.dispatch(method, path, panel)
        self.assertEqual(status, 200)
        return reply

    def test_repeated_start_stop_counts_one_episode(self):
        self.assertFalse(self.request("/record/start", "POST")["ok"])
        self.request("/cmd?c=CMD_START")
        for _ in range(2):
            self.assertTrue(self.request("/record/start", "POST")["ok"])
        self.assertTrue(self.request("/state", panel=True)["RECORD_RUNNING"])
        for _ in range(2):
            self.assertTrue(self.request("/record/stop", "POST")["ok"])
        state = self.request("/state")
        self.assertFalse(state["recording"])
        self.assertEqual((state["raw_episodes"], state["lerobot_episodes"]), (1, 1))

    def test_legacy_panel_shares_state_and_stop_clears_following(self):
        self.request("/cmd?c=CMD_START", panel=True)
        self.request("/cmd?c=CMD_RECORD_TOGGLE", panel=True)
        self.assertTrue(self.request("/state")["recording"])
        self.request("/cmd?c=CMD_RECORD_TOGGLE", panel=True)
        self.assertEqual(self.request("/state")["raw_episodes"], 1)
        self.request("/stop", "POST")
        self.assertTrue(self.request("/state", panel=True)["STOP"])
        self.assertFalse(self.request("/cmd?c=CMD_START", panel=True)["ok"])
        self.request("/start", "POST")
        self.assertFalse(self.request("/state")["following"])


if __name__ == "__main__":
    unittest.main(buffer=True)
