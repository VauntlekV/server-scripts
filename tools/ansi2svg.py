#!/usr/bin/env python3
"""把带颜色码的终端输出（标准输入）画成 SVG 截图（标准输出）。

只认 v 用到的几种颜色码：0 重置、1 粗体、2 暗色、31/32/33/36 红绿黄青。
中日韩文字、全角符号按 2 列算，其余 1 列（与 v 的 str_width 一致），每段文字用 textLength 卡住宽度，
不同字体下也能对齐。用法：tools/ansi2svg.py [标题] <输入 >输出.svg
"""
import html
import re
import sys
import unicodedata

CELL_W, LINE_H, FONT = 8.4, 20, 14
PAD_X, PAD_TOP, PAD_BOTTOM, BAR_H = 20, 18, 18, 34
BG, BAR, FG = "#0d1117", "#161b22", "#c9d1d9"
COLORS = {"31": "#f85149", "32": "#3fb950", "33": "#d29922", "36": "#39c5cf"}
DIM = "#6e7681"
FONTS = "ui-monospace, SFMono-Regular, Menlo, Consolas, 'Noto Sans Mono CJK SC', 'Sarasa Mono SC', monospace"
SGR = re.compile(r"\x1b\[([0-9;]*)m")


def width(ch):
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def runs(line):
    """一行 → [(列, 文字, 颜色, 粗体, 每字列宽)]：同样式、同宽度类的连续非空格字符合成一段，
    空格只用来推进列号（SVG 里的空格会被合并、被 textLength 拉伸，不画）。"""
    out, col = [], 0
    fg, bold, dim = None, False, False
    pos = 0
    for m in list(SGR.finditer(line)) + [None]:
        text = line[pos:m.start()] if m else line[pos:]
        color = DIM if dim else (fg or FG)
        buf, buf_col, buf_w = "", col, None
        for ch in text:
            w = width(ch)
            if buf and (ch == " " or w != buf_w):
                out.append((buf_col, buf, color, bold, buf_w))
                buf = ""
            if ch != " ":
                if not buf:
                    buf_col = col
                buf += ch
                buf_w = w
            col += w
        if buf:
            out.append((buf_col, buf, color, bold, buf_w))
        if not m:
            break
        for code in (m.group(1) or "0").split(";"):
            if code in ("", "0"):
                fg, bold, dim = None, False, False
            elif code == "1":
                bold = True
            elif code == "2":
                dim = True
            elif code in COLORS:
                fg = COLORS[code]
        pos = m.end()
    return out, col


def main():
    title = sys.argv[1] if len(sys.argv) > 1 else ""
    lines = sys.stdin.read().rstrip("\n").split("\n")
    parsed = [runs(l) for l in lines]
    cols = max((c for _, c in parsed), default=0)
    w = int(PAD_X * 2 + cols * CELL_W)
    h = int(BAR_H + PAD_TOP + len(lines) * LINE_H + PAD_BOTTOM)
    o = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" '
        f'font-family="{html.escape(FONTS, quote=True)}" font-size="{FONT}">',
        f'<rect width="{w}" height="{h}" rx="10" fill="{BG}"/>',
        f'<path d="M0 10a10 10 0 0 1 10-10h{w - 20}a10 10 0 0 1 10 10v{BAR_H - 10}h-{w}z" fill="{BAR}"/>',
    ]
    for i, c in enumerate(("#ff5f57", "#febc2e", "#28c840")):
        o.append(f'<circle cx="{20 + i * 20}" cy="{BAR_H / 2}" r="6" fill="{c}"/>')
    if title:
        o.append(f'<text x="{w / 2}" y="{BAR_H / 2 + 5}" fill="{DIM}" text-anchor="middle">{html.escape(title)}</text>')
    o.append('<g>')
    for n, (rs, _) in enumerate(parsed):
        y = BAR_H + PAD_TOP + n * LINE_H + FONT
        for col, text, color, bold, cw in rs:
            x = PAD_X + col * CELL_W
            tl = len(text) * cw * CELL_W
            weight = ' font-weight="700"' if bold else ""
            o.append(f'<text x="{x:.1f}" y="{y}" fill="{color}"{weight} textLength="{tl:.1f}" '
                     f'lengthAdjust="spacingAndGlyphs">{html.escape(text)}</text>')
    o.append("</g></svg>")
    print("\n".join(o))


if __name__ == "__main__":
    main()
