#!/usr/bin/env python3
"""生成 iOS App 图标：复用 Mac 版 RelayMic 图标图案，透明区域填白。

iOS 主屏图标不允许含 alpha 通道或透明像素，因此输出 RGB（无 alpha）的
1024x1024 正方形 PNG，系统会自动叠加圆角遮罩。
仅用标准库，不依赖 Pillow。
"""
import sys
import zlib
import struct

SIZE = 1024
OUT = sys.argv[1] if len(sys.argv) > 1 else "AppIcon.png"

# 与 tools/RelayMicApp/make_icon.py 保持一致的几何参数。
XA, YA, XB, YB = 56, 56, 968, 968
CORNER = 210
heights = [250, 410, 560, 410, 250]


def round_rect(x, y, x0, y0, x1, y1, r):
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    dx, dy = x - cx, y - cy
    return dx * dx + dy * dy <= r * r


bar_boxes = []
bar_at = [-1] * SIZE
for index, height in enumerate(heights):
    left = 276 + index * 102
    right = left + 63
    top = 512 - height // 2
    bottom = 512 + height // 2 - 1
    bar_boxes.append((left, top, right, bottom, 31))
    for px in range(left, right + 1):
        bar_at[px] = index

buf = bytearray((SIZE * 3 + 1) * SIZE)
pos = 0
for y in range(SIZE):
    buf[pos] = 0  # filter type: None
    pos += 1
    in_vertical = YA <= y <= YB
    for x in range(SIZE):
        if not in_vertical or x < XA or x > XB or not round_rect(x, y, XA, YA, XB, YB, CORNER):
            red, green, blue = 255, 255, 255  # 白色底，避免透明像素
        else:
            t = (x + y) / (2.0 * SIZE)
            red = int(46 - 36 * t)
            green = int(160 - 76 * t)
            blue = int(255 - 55 * t)
            index = bar_at[x]
            if index >= 0 and round_rect(x, y, *bar_boxes[index]):
                red, green, blue = 255, 255, 255
        buf[pos] = red
        buf[pos + 1] = green
        buf[pos + 2] = blue
        pos += 3


def chunk(tag, data):
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))  # color type 2 = RGB
       + chunk(b"IDAT", zlib.compress(bytes(buf), 6))
       + chunk(b"IEND", b""))
with open(OUT, "wb") as handle:
    handle.write(png)
print("iOS 图标已生成: " + OUT)
