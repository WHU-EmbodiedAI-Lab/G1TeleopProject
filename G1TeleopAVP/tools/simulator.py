"""由 run_simulator.sh 调用，只选择 visionOS 模拟器。"""

import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
from threading import Event
from time import sleep

from mock_local import local_services


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def run(*args, **options):
    subprocess.run(args, check=True, **options)


def vision_runtimes(inventory):
    candidates = [r for r in inventory["runtimes"] if r["isAvailable"]
                  and r["name"].lower().startswith(("visionos", "xros"))
                  and int(r["version"].split(".")[0]) >= 2]
    return sorted(candidates, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True)


def choose_device(setup):
    inventory = json.loads(output("xcrun", "simctl", "list", "-j"))
    runtimes = vision_runtimes(inventory)
    if setup and not runtimes:
        print("正在下载 visionOS 模拟器运行时…")
        run("xcodebuild", "-downloadPlatform", "visionOS")
        # 下载完成后，仍需等待 CoreSimulator 挂载并注册新运行时。
        for _ in range(30):
            inventory = json.loads(output("xcrun", "simctl", "list", "-j"))
            runtimes = vision_runtimes(inventory)
            if runtimes:
                break
            sleep(2)
        if not runtimes:
            sys.exit("CoreSimulator 暂未识别下载的 visionOS，请检查 Xcode 的组件安装状态。")
    if not runtimes:
        sys.exit("缺少 visionOS 2.0 或更高版本运行时。请执行 bash tools/run_simulator.sh --setup")

    devices = [d for r in runtimes for d in inventory["devices"].get(r["identifier"], [])
               if d["isAvailable"]]
    if devices:
        return next((d for d in devices if d["state"] == "Booted"), devices[0])["udid"]

    runtime = runtimes[0]
    types = runtime.get("supportedDeviceTypes") or inventory["devicetypes"]
    headset = next((t for t in types if t["name"].startswith("Apple Vision Pro")), None)
    if not headset:
        sys.exit("没有匹配的 Apple Vision Pro 机型，请在 Xcode 的设备管理中创建模拟器。")
    return output("xcrun", "simctl", "create", "G1 Vision Pro", headset["identifier"], runtime["identifier"])


def build_install(device):
    print(f"正在构建 G1Teleop · visionOS Simulator（{device}）…")
    build = Path("build-sim/DerivedData").resolve()
    run("xcodebuild", "-quiet", "-project", "G1Teleop.xcodeproj", "-scheme", "G1Teleop",
        "-configuration", "Debug", "-destination", f"platform=visionOS Simulator,id={device}",
        "-derivedDataPath", build, "build")
    app = build / "Build/Products/Debug-xrsimulator/G1Teleop.app"
    bundle = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
    run("xcrun", "simctl", "bootstatus", device, "-b")
    developer = Path(output("xcode-select", "-p"))
    hub = developer.parent / "Applications/DeviceHub.app"
    if hub.exists():
        # Xcode 27 起由 Device Hub 显示已经启动的模拟器窗口。
        run("open", "-a", hub, f"devices://device/open?id={device}")
    else:
        run("open", "-a", developer / "Applications/Simulator.app", "--args", "-CurrentDeviceUDID", device)
    run("xcrun", "simctl", "install", device, app)
    return bundle


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--setup", action="store_true")
    parser.add_argument("--immersive", action="store_true")
    parser.add_argument("--mock-only", action="store_true")
    args = parser.parse_args()
    if args.mock_only and (args.setup or args.immersive):
        parser.error("--mock-only 不能与 --setup 或 --immersive 同时使用")
    if not args.mock_only:
        device = choose_device(args.setup)
    with local_services():
        if not args.mock_only:
            bundle = build_install(device)
            env = dict(os.environ, SIMCTL_CHILD_G1_HOST="127.0.0.1", SIMCTL_CHILD_G1_PORT="8012",
                       SIMCTL_CHILD_G1_PANEL_PORT="8090", SIMCTL_CHILD_G1_ROBOT_PORT="8099",
                       SIMCTL_CHILD_G1_AUTOCONNECT="1", SIMCTL_CHILD_G1_AUTO_LAUNCH="0",
                       SIMCTL_CHILD_G1_AUTO_IMMERSIVE="1" if args.immersive else "0",
                       SIMCTL_CHILD_G1_SIM_WINDOW_CHECK=os.environ.get("G1_SIM_WINDOW_CHECK", "0"),
                       SIMCTL_CHILD_G1_SIM_VR_CYCLE_CHECK=os.environ.get("G1_SIM_VR_CYCLE_CHECK", "0"),
                       SIMCTL_CHILD_G1_SIM_HANDS=os.environ.get("G1_SIM_HANDS", ""),
                       SIMCTL_CHILD_G1_SIM_SSID=os.environ.get("G1_SIM_SSID", "g1_robot_pc2"))
            run("xcrun", "simctl", "launch", "--terminate-running-process", device, bundle, env=env)
        print("本机模拟服务运行中，录制仅更新内存计数。按 Ctrl+C 停止服务。")
        Event().wait()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n已停止。")
    except (subprocess.CalledProcessError, OSError) as exc:
        sys.exit(f"无法启动模拟环境，{exc}")
