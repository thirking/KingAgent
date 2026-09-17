#!/usr/bin/env python3
"""图标管线：SVG 源 → PDF vector → Resources/*.pdf（bundle 资源）

上游 SVG 存在 Design/Icons/，品牌标记归各自所有者所有：
  Claude  ← simple-icons "Claude"      (CC0)
  Grok    ← gilbarbara/logos grok-icon
  Codex   ← gilbarbara/logos openai-icon
  MacOS   ← simple-icons "Apple"       (CC0)
  Windows ← svgl windows

不用 Assets.xcassets：SwiftPM 不会对 .xcassets 调 actool（只原样拷贝目录），
而 PDF 本身就是 vector，NSImage 能直接吃，少一层编译产物。

归一化到正方形 viewBox：Grok/Codex 的源是非方形 viewBox，SwiftUI 的
`.resizable().frame(w,h)` 会按 frame 拉伸，不平方就会变形。

依赖 rsvg-convert (brew install librsvg)。用法：scripts/build_icons.py
"""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from lxml import etree

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "Design" / "Icons"
OUT_DIR = ROOT / "Sources" / "KingAgent" / "Resources"

BOX = 192

# name: (源文件, 墨迹占方框比例, 填充色)
# 比例沿用搬迁前 PNG 的实测值，让侧栏图标的视觉大小不变。
ICONS = {
    "Claude": ("Claude.svg", 1.000, "#D97757"),
    "Grok": ("Grok.svg", 0.995, "#000000"),
    "Codex": ("Codex.svg", 0.917, "#000000"),
    "MacOS": ("MacOS.svg", 0.990, "#000000"),
    "Windows": ("Windows.svg", 0.990, "#000000"),
}

SVG_NS = "http://www.w3.org/2000/svg"


def view_box(root):
    raw = root.get("viewBox")
    if not raw:
        sys.exit("错误：源 SVG 缺少 viewBox")
    return [float(v) for v in raw.replace(",", " ").split()]


def normalize(filename, ink_ratio, fill):
    """把源 SVG 重写成 BOX×BOX 的正方形，字形按 ink_ratio 居中缩放。"""
    tree = etree.parse(str(SRC_DIR / filename))
    root = tree.getroot()

    vx, vy, vw, vh = view_box(root)
    scale = (ink_ratio * BOX) / max(vw, vh)
    tx = (BOX - vw * scale) / 2 - vx * scale
    ty = (BOX - vh * scale) / 2 - vy * scale

    # 去掉子元素自带的 fill/stroke：填充色由外层统一给，避免上游配色漏进来。
    for el in root.iter():
        if el is root:
            continue
        for attr in [a for a in el.attrib if a == "fill" or a.startswith("stroke")]:
            del el.attrib[attr]

    out = etree.Element(f"{{{SVG_NS}}}svg", nsmap={None: SVG_NS})
    out.set("viewBox", f"0 0 {BOX} {BOX}")
    out.set("width", str(BOX))
    out.set("height", str(BOX))
    group = etree.SubElement(out, f"{{{SVG_NS}}}g")
    group.set("transform", f"translate({tx:.4f},{ty:.4f}) scale({scale:.6f})")
    group.set("fill", fill)
    for child in list(root):
        if isinstance(child.tag, str) and etree.QName(child).localname in (
            "title",
            "desc",
            "metadata",
        ):
            continue
        group.append(child)

    with tempfile.NamedTemporaryFile(suffix=".svg", delete=False) as tmp:
        tmp.write(etree.tostring(out, xml_declaration=True, encoding="UTF-8"))
        return Path(tmp.name)


def main():
    if not shutil.which("rsvg-convert"):
        sys.exit("错误：找不到 rsvg-convert，请先 brew install librsvg")

    for asset, (filename, ink_ratio, fill) in ICONS.items():
        normalized = normalize(filename, ink_ratio, fill)
        try:
            subprocess.run(
                [
                    "rsvg-convert",
                    "-f",
                    "pdf",
                    "-o",
                    str(OUT_DIR / f"{asset}.pdf"),
                    str(normalized),
                ],
                check=True,
            )
        finally:
            normalized.unlink()
        print(f"  {asset:8} ← {filename}")


if __name__ == "__main__":
    main()
