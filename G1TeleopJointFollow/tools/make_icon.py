#!/usr/bin/env python3
"""
生成 G1Teleop 的 App 图标（1024x1024，不透明，无自带圆角）。

设计意图：一只张开的机械手 + 三条追踪弧，对应「手势动捕 → 机械臂跟随」。
配色用深空底 + 青绿高光，和 visionOS 的暗色语言一致。

    python3 tools/make_icon.py
"""
import math
import os

from PIL import Image, ImageChops, ImageDraw, ImageFilter

S = 4                      # 超采样倍率
W = 1024 * S
OUT = os.path.join(os.path.dirname(__file__), "..", "G1Teleop", "Assets.xcassets",
                   "AppIcon.appiconset", "icon-1024.png")

INK_TOP = (238, 250, 255)      # 手部高光
INK_BOT = (52, 199, 184)       # 手部青绿
ARC = (94, 234, 212)           # 追踪弧


def vertical_gradient(size, top, bottom):
    w, h = size
    strip = Image.new("RGB", (1, h))
    px = strip.load()
    for y in range(h):
        t = y / max(h - 1, 1)
        px[0, y] = (round(top[0] + (bottom[0] - top[0]) * t),
                    round(top[1] + (bottom[1] - top[1]) * t),
                    round(top[2] + (bottom[2] - top[2]) * t))
    return strip.resize((w, h), Image.BILINEAR)


def capsule(d, p1, p2, w, fill=255):
    """带圆头的粗线"""
    d.line([p1, p2], fill=fill, width=w)
    for p in (p1, p2):
        d.ellipse([p[0] - w / 2, p[1] - w / 2, p[0] + w / 2, p[1] + w / 2], fill=fill)


def build():
    # ---- 底 ----
    bg = vertical_gradient((W, W), (20, 34, 58), (5, 8, 14))

    # 中心青色柔光
    glow = Image.radial_gradient("L").resize((W, W), Image.BILINEAR)
    glow = ImageChops.invert(glow)                      # 中心亮、边缘暗
    glow = glow.point(lambda v: int(v * 0.42))
    halo = Image.new("RGB", (W, W), (26, 92, 104))
    bg = Image.composite(ImageChops.screen(bg, halo), bg, glow)

    # ---- 追踪弧（画在手的后面） ----
    # 不要给端点补圆头：圆头会在弧末端长出一截小尖钩，比平切口难看得多。
    # 平切口在大半径模糊后是柔的，看起来就是一道环绕的光轨。
    ring_box = (1000, 700, 3096, 3330)
    arc = Image.new("L", (W, W), 0)
    ad = ImageDraw.Draw(arc)
    for start, end in [(112, 244), (296, 68)]:
        ad.arc(ring_box, start, end, fill=150, width=40)
    arc = arc.filter(ImageFilter.GaussianBlur(W // 620))
    bg.paste(Image.new("RGB", (W, W), ARC), (0, 0), arc)

    # ---- 机械手（mask） ----
    hand = Image.new("L", (W, W), 0)
    hd = ImageDraw.Draw(hand)

    # 手掌：比手指展开范围略窄，这样轮廓像手而不是搓衣板
    hd.rounded_rectangle((1560, 1960, 2740, 3105), radius=330, fill=255)

    # 四指：根部落进掌内、指尖扇形张开，长度做成中指最长、无名指次之
    fingers = [
        ((1780, 2060), (1636, 1005), 216),   # 食指
        ((2035, 2045), (2038, 930), 232),    # 中指（最长）
        ((2300, 2060), (2436, 1066), 220),   # 无名指
        ((2515, 2150), (2700, 1408), 196),   # 小指
    ]
    for a, b, w in fingers:
        capsule(hd, a, b, w)

    # 拇指（向左侧上方撇开）
    capsule(hd, (1618, 2500), (1262, 1804), 224)

    # ---- 手部渐变上色 ----
    ink = vertical_gradient((W, W), INK_TOP, INK_BOT)
    bg.paste(ink, (0, 0), hand)

    # ---- 缩放 ----
    bg = bg.resize((1024, 1024), Image.LANCZOS).convert("RGB")
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    bg.save(OUT, "PNG")
    print("已生成", os.path.abspath(OUT), bg.size)


if __name__ == "__main__":
    build()
