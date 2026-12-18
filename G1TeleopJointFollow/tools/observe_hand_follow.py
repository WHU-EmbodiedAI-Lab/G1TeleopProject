#!/usr/bin/env python3
"""在 G1 PC2 的 tv 环境运行，只订阅 DDS，观察已有遥操会话。

    python observe_hand_follow.py --interface br0 --seconds 15

如果现有遥操以 --motion 启动，观察时也加 --motion，改读 rt/arm_sdk。
"""

import argparse
from functools import partial
import math
import threading
import time


class Observation:
    def __init__(self, topic, field, indices):
        self.topic = topic
        self.field = field
        self.indices = indices
        self.count = 0
        self.invalid = 0
        self.low = []
        self.high = []
        self.last_time = None
        self.longest_gap = 0.0

    def record(self, message, now, start):
        try:
            motors = getattr(message, self.field)
            values = [float(motors[i].q) for i in self.indices]
        except (AttributeError, IndexError, TypeError, ValueError, OverflowError):
            self.invalid += 1
            return
        if not all(map(math.isfinite, values)):
            self.invalid += 1
            return

        previous = self.last_time if self.last_time is not None else start
        self.longest_gap = max(self.longest_gap, now - previous)
        self.last_time = now
        if self.count == 0:
            self.low = values.copy()
            self.high = values.copy()
        else:
            self.low = list(map(min, self.low, values))
            self.high = list(map(max, self.high, values))
        self.count += 1

    def report(self, end):
        if not self.count:
            status = "仅收到无效数据" if self.invalid else "未收到 DDS 数据"
            return f"{self.topic:23} {status} (无效 {self.invalid})"
        gap = max(self.longest_gap, end - self.last_time)
        spans = " ".join(f"{hi - lo:.4f}" for lo, hi in zip(self.low, self.high))
        return (f"{self.topic:23} {self.count:5d} 帧  无效 {self.invalid}  "
                f"最长无有效样本 {gap:.2f}s  各轴变化幅度  {spans}")


def observe(interface, duration, motion):
    from unitree_sdk2py.core.channel import ChannelFactoryInitialize, ChannelSubscriber
    from unitree_sdk2py.idl.unitree_go.msg.dds_ import MotorCmds_, MotorStates_
    from unitree_sdk2py.idl.unitree_hg.msg.dds_ import LowCmd_, LowState_

    ChannelFactoryInitialize(0, networkInterface=interface)
    wrists = (19, 20, 21, 26, 27, 28)
    streams = [
        (LowCmd_, Observation("rt/arm_sdk" if motion else "rt/lowcmd", "motor_cmd", wrists)),
        (LowState_, Observation("rt/lowstate", "motor_state", wrists)),
    ]
    for side in ("left", "right"):
        streams.extend([
            (MotorCmds_, Observation(f"rt/brainco/{side}/cmd", "cmds", range(6))),
            (MotorStates_, Observation(f"rt/brainco/{side}/state", "states", range(6))),
        ])

    lock = threading.Lock()
    start = end = None

    def receive(stream, message):
        with lock:
            now = time.monotonic()
            if start is not None and start <= now <= end:
                stream.record(message, now, start)

    subscribers = []
    try:
        for data_type, stream in streams:
            subscriber = ChannelSubscriber(stream.topic, data_type)
            subscriber.Init(partial(receive, stream), 16)
            subscribers.append(subscriber)
        print(f"已订阅 {interface}，开始观察 {duration:g} 秒。", flush=True)
        with lock:
            start = time.monotonic()
            end = start + duration
        try:
            time.sleep(duration)
        except KeyboardInterrupt:
            with lock:
                end = min(end, time.monotonic())
    finally:
        for subscriber in subscribers:
            subscriber.Close()

    print("每列为观测窗口内最大值减最小值。单帧不足以判断运动。")
    print("腕部顺序为左侧滚转、俯仰、偏航，再右侧滚转、俯仰、偏航，单位 rad。")
    print("每只手顺序为拇指、拇指辅助、食指、中指、无名指、小指，单位为归一化行程。")
    for _, stream in streams:
        print(stream.report(end))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--interface", default="br0", help="机器人现有 DDS 网卡（默认 br0）")
    parser.add_argument("--seconds", type=float, default=15, help="观察时长（默认 15 秒）")
    parser.add_argument("--motion", action="store_true", help="现有遥操使用 --motion 时选择")
    args = parser.parse_args()
    if not math.isfinite(args.seconds) or args.seconds <= 0:
        parser.error("--seconds 必须是有限正数")
    observe(args.interface, args.seconds, args.motion)
