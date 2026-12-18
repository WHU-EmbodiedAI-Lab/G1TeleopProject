#!/usr/bin/env python3
"""
生成 G1Teleop 的 visionOS App 图标（三层立体图标栈，1024x1024/层）。

设计：深空底 + 青色渐变的张开手掌 + 三段式追踪光环。
语义是「手被头显追踪 → 机器人跟着动」，也就是这个 App 干的事。

visionOS 的 App Icon 必须是 .solidimagestack（Back/Middle/Front 三层），
普通 .appiconset 会被 actool 判为 "unassigned child" 整份丢弃（图标变成空白）。
所以这里按层拆分导出，让图标在系统里有正确的视差层次：
  Back   —— 径向渐变底 + 暗角（铺满、不透明）
  Middle —— 三段断开的追踪光环 + 柔光
  Front  —— 手掌（投影 + 渐变 + 轮廓光）

    python3 tools/make_icon.py
"""

import os

from PIL import Image, ImageChops, ImageDraw, ImageFilter

S = 4                              # 超采样倍率
W = 1024 * S

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
ICONSET = os.path.join(ROOT, "G1Teleop", "Assets.xcassets", "AppIcon.solidimagestack")
PREVIEW = os.path.join(ROOT, "docs", "icon-1024.png")

BG_IN = (18, 40, 68)               # 背景中心
BG_OUT = (4, 7, 14)                # 背景四角
INK_TOP = (240, 253, 255)          # 手掌高光（顶部）
INK_BOT = (44, 198, 182)           # 手掌青绿（底部）
RIM = (150, 255, 240)              # 轮廓光
ARC = (94, 234, 212)               # 追踪环


def s(v):
    return int(round(v * S))


def vertical_gradient(size, top, bottom, y0=0, y1=None):
    """把 top/bottom 映射到 [y0, y1] 这段区间，而不是整幅高度。
    手掌只占画面中间一段，用整幅渐变会让手几乎没有明暗变化，看着像一块塑料。"""
    w, h = size
    if y1 is None:
        y1 = h
    span = max(y1 - y0, 1)
    strip = Image.new("RGB", (1, h))
    px = strip.load()
    for y in range(h):
        t = min(max((y - y0) / span, 0.0), 1.0)
        px[0, y] = (round(top[0] + (bottom[0] - top[0]) * t),
                    round(top[1] + (bottom[1] - top[1]) * t),
                    round(top[2] + (bottom[2] - top[2]) * t))
    return strip.resize((w, h), Image.BILINEAR)


def capsule(d, p1, p2, w, fill=255):
    """圆头粗线，用来画手指"""
    w = s(w)
    d.line([(s(p1[0]), s(p1[1])), (s(p2[0]), s(p2[1]))], fill=fill, width=w)
    for p in (p1, p2):
        r = w / 2
        d.ellipse([s(p[0]) - r, s(p[1]) - r, s(p[0]) + r, s(p[1]) + r], fill=fill)


def radial_background():
    """中心偏亮的径向渐变，比纯线性渐变更像"空间"而不是一块布"""
    # radial_gradient 中心 0 边缘 255，反相成中心亮
    g = ImageChops.invert(Image.radial_gradient("L").resize((W, W), Image.BILINEAR))
    bg = Image.new("RGB", (W, W))
    bp = bg.load()
    gp = g.load()
    for y in range(0, W, 2):
        for x in range(0, W, 2):
            t = (gp[x, y] / 255.0) ** 0.75
            c = (round(BG_OUT[0] + (BG_IN[0] - BG_OUT[0]) * t),
                 round(BG_OUT[1] + (BG_IN[1] - BG_OUT[1]) * t),
                 round(BG_OUT[2] + (BG_IN[2] - BG_OUT[2]) * t))
            bp[x, y] = c
            bp[x + 1, y] = c
            bp[x, y + 1] = c
            bp[x + 1, y + 1] = c
    return bg


def hand_mask():
    hand = Image.new("L", (W, W), 0)
    hd = ImageDraw.Draw(hand)

    # 掌心：收窄到比手指展开范围窄，否则下半身像一把锅铲
    hd.rounded_rectangle([s(418), s(496), s(630), s(692)], radius=s(104), fill=255)

    # 四指：扇形张开，中指最长，小指最短
    capsule(hd, (436, 520), (398, 300), 58)
    capsule(hd, (508, 512), (505, 262), 62)
    capsule(hd, (578, 520), (614, 306), 60)
    capsule(hd, (630, 560), (690, 408), 54)

    # 拇指：往左上撇
    capsule(hd, (422, 604), (316, 494), 56)

    # 整体上提 8px：掌心比指尖沉，视觉重心会偏低
    return ImageChops.offset(hand, 0, -s(8))


def paint(layer, color, mask):
    """把 color 按 mask 涂到 RGBA 图层上（保留既有 alpha）"""
    layer.paste(Image.new("RGB", (W, W), color), (0, 0), mask)


def build_back():
    bg = radial_background()
    # 暗角：四角再压一点，避免图标在浅色背景上飘起来
    vig = Image.radial_gradient("L").resize((W, W), Image.BILINEAR)
    vig = vig.point(lambda v: int(v * 0.45))
    bg.paste(Image.new("RGB", (W, W), (0, 0, 0)), (0, 0), vig)
    return bg.convert("RGBA")


def build_middle():
    """追踪光环：三段断开，带柔光"""
    layer = Image.new("RGBA", (W, W), (0, 0, 0, 0))

    r = 330
    box = (s(512 - r), s(512 - r), s(512 + r), s(512 + r))
    arc = Image.new("L", (W, W), 0)
    ad = ImageDraw.Draw(arc)
    for start, end in [(188, 320), (20, 92), (110, 158)]:
        ad.arc(box, start, end, fill=210, width=s(20))

    # 柔光：同一形状模糊后垫底
    glow = arc.filter(ImageFilter.GaussianBlur(s(16))).point(lambda v: int(v * 0.75))
    paint(layer, ARC, glow)
    paint(layer, ARC, arc.filter(ImageFilter.GaussianBlur(s(1.6))))
    return layer


def build_front():
    """手掌：投影（在半透明层内部，落在环的上方）+ 渐变 + 轮廓光"""
    layer = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    hand = hand_mask()

    # 投影
    shadow = hand.filter(ImageFilter.GaussianBlur(s(14)))
    shadow = ImageChops.offset(shadow, 0, s(10)).point(lambda v: int(v * 0.55))
    paint(layer, (2, 6, 12), shadow)

    # 渐变只映射到手的包围盒，指尖亮到掌根深
    ink = vertical_gradient((W, W), INK_TOP, INK_BOT, y0=s(250), y1=s(710))
    layer.paste(ink, (0, 0), hand)

    # 轮廓光：mask 减去收缩后的 mask 得到一圈边
    inner = hand.filter(ImageFilter.MinFilter(s(3) | 1))
    edge = ImageChops.subtract(hand, inner).filter(ImageFilter.GaussianBlur(s(0.8)))
    paint(layer, RIM, edge.point(lambda v: int(v * 0.85)))
    return layer


def downscale_rgba(layer):
    """按预乘 alpha 缩放再还原，避免半透明边缘出现黑边"""
    return layer.convert("RGBa").resize((1024, 1024), Image.LANCZOS).convert("RGBA")


def write_layer(name, image):
    base = os.path.join(ICONSET, f"{name}.solidimagestacklayer")
    imageset = os.path.join(base, "Content.imageset")
    os.makedirs(imageset, exist_ok=True)
    with open(os.path.join(base, "Contents.json"), "w") as f:
        f.write('{\n  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  }\n}\n')
    with open(os.path.join(imageset, "Contents.json"), "w") as f:
        f.write('{\n  "images" : [\n    {\n'
                '      "filename" : "layer.png",\n'
                '      "idiom" : "vision",\n'
                '      "scale" : "2x"\n'
                '    }\n  ],\n  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  }\n}\n')
    image.save(os.path.join(imageset, "layer.png"), "PNG")


def build():
    back = downscale_rgba(build_back())
    middle = downscale_rgba(build_middle())
    front = downscale_rgba(build_front())

    os.makedirs(ICONSET, exist_ok=True)
    with open(os.path.join(ICONSET, "Contents.json"), "w") as f:
        f.write('{\n  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  },\n'
                '  "layers" : [\n'
                '    {\n      "filename" : "Front.solidimagestacklayer"\n    },\n'
                '    {\n      "filename" : "Middle.solidimagestacklayer"\n    },\n'
                '    {\n      "filename" : "Back.solidimagestacklayer"\n    }\n'
                '  ]\n}\n')

    write_layer("Back", back)
    write_layer("Middle", middle)
    write_layer("Front", front)

    # 合成一张平铺预览（视觉稿，系统和文档用）
    flat = back.copy()
    flat.alpha_composite(middle)
    flat.alpha_composite(front)
    os.makedirs(os.path.dirname(PREVIEW), exist_ok=True)
    flat.convert("RGB").save(PREVIEW, "PNG")
    print("已生成图标栈", os.path.abspath(ICONSET))
    print("预览图", os.path.abspath(PREVIEW))


if __name__ == "__main__":
    build()
