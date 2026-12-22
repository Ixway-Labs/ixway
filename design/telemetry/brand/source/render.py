"""Render PNG/ICO exports from the built SVGs and verify outlines against strokes.

usage: render.py OUT_DIR WORK_DIR CHROME_PROFILE
"""
import os, subprocess, sys, time
from PIL import Image, ImageChops

OUT, WORK, PROFILE = sys.argv[1:4]
sys.argv = ["build.py", OUT]
import build as B  # writes the SVGs

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def shoot(html, png, w, h):
    page = os.path.join(WORK, html)
    p = subprocess.Popen([CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars",
                          f"--user-data-dir={PROFILE}", "--default-background-color=00000000",
                          "--force-device-scale-factor=1", f"--window-size={w},{h}",
                          f"--screenshot={png}", "file://" + page],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(60):
        if p.poll() is not None:
            break
        time.sleep(0.5)
    else:
        p.kill()
    return Image.open(png).convert("RGBA")


def sheet_page(name, items):
    """items: (svg_path, w, h). Lays out top to bottom; returns page size and boxes."""
    y, boxes, html, maxw = 0, [], [], 0
    for src, w, h in items:
        html.append(f'<img src="file://{src}" style="position:absolute;left:0;top:{y}px;'
                    f'width:{w}px;height:{h}px">')
        boxes.append((0, y, w, y + h))
        y += h + 8
        maxw = max(maxw, w)
    with open(os.path.join(WORK, name), "w") as fh:
        fh.write("<!doctype html><meta charset=utf-8><style>html,body{margin:0;"
                 "background:transparent}</style>" + "".join(html))
    return max(maxw, 600), y, boxes


# ── exports ───────────────────────────────────────────────────────────────
svg = lambda rel: os.path.join(OUT, rel)
EXPORTS = []  # (out_rel, svg_rel, width)
for art in ("lockup", "lockup-stacked"):
    for col in ("ink", "paper"):
        for w in (512, 1024, 2048):
            EXPORTS.append((f"png/ixway-{art}-{col}-{w}w.png", f"svg/ixway-{art}-{col}.svg", w))
for col in ("ink", "paper", "lime"):
    for w in (256, 512, 1024):
        EXPORTS.append((f"png/ixway-mark-{col}-{w}w.png", f"svg/ixway-mark-{col}.svg", w))
ICON_PNGS = [("icons/favicon-16.png", "icons/favicon.svg", 16),
             ("icons/favicon-32.png", "icons/favicon.svg", 32),
             ("icons/favicon-48.png", "icons/favicon.svg", 48),
             ("icons/apple-touch-icon.png", "icons/apple-touch-icon.svg", 180),
             ("icons/icon-192.png", "icons/icon-lime.svg", 192),
             ("icons/icon-512.png", "icons/icon-lime.svg", 512),
             ("icons/icon-dark-512.png", "icons/icon-dark.svg", 512),
             ("icons/icon-maskable-512.png", "icons/icon-maskable.svg", 512),
             ("icons/avatar-1024.png", "icons/apple-touch-icon.svg", 1024)]

items, outs = [], []
for out_rel, src_rel, w in EXPORTS:
    aw, ah = B.ARTS[src_rel.split("ixway-")[1].rsplit("-", 1)[0]].size
    items.append((svg(src_rel), w, round(w * ah / aw)))
    outs.append(out_rel)
for out_rel, src_rel, w in ICON_PNGS:
    items.append((svg(src_rel), w, w))
    outs.append(out_rel)

# split across shots to stay well under Chrome's capture limits
shots, cur, acc = [], [], 0
for it, o in zip(items, outs):
    if acc + it[2] > 6000 and cur:
        shots.append(cur); cur, acc = [], 0
    cur.append((it, o)); acc += it[2] + 8
shots.append(cur)
for i, shot in enumerate(shots):
    w, h, boxes = sheet_page(f"exp{i}.html", [it for it, _ in shot])
    img = shoot(f"exp{i}.html", os.path.join(WORK, f"exp{i}.png"), w, h)
    for box, (_, o) in zip(boxes, shot):
        path = os.path.join(OUT, o)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        crop = img.crop(box)
        if crop.getchannel("A").getextrema()[1] == 0:
            raise SystemExit(f"empty render: {o}")
        crop.save(path, optimize=True)

ico = [Image.open(os.path.join(OUT, f"icons/favicon-{s}.png")) for s in (16, 32, 48)]
ico[2].save(os.path.join(OUT, "icons/favicon.ico"), sizes=[(16, 16), (32, 32), (48, 48)],
            append_images=ico[:2])

# ── verification: outline vs original strokes, 1600px wide, black on white ─
def stroked_svg(lines, sw, box, ring=None, dot=None, extra=""):
    x0, y0, x1, y1 = box
    body = "".join(f'<polyline points="{" ".join(f"{x},{y}" for x, y in l)}"/>' for l in lines)
    if ring:
        body += f'<circle cx="{ring[0][0]}" cy="{ring[0][1]}" r="{ring[1]}"/>'
    dotsvg = f'<circle cx="{dot[0][0]}" cy="{dot[0][1]}" r="{dot[1]}"/>' if dot else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{x0} {y0} {x1 - x0} {y1 - y0}">'
            f'<g fill="none" stroke="#000" stroke-width="{sw}" stroke-linecap="round" '
            f'stroke-linejoin="round">{body}</g><g fill="#000">{dotsvg}</g></svg>')


checks = {
    "mark": stroked_svg(B.MARK_LINES, B.MARK_SW, B.ARTS["mark"].box),
    "mark-small": stroked_svg(B.MARK_LINES, B.MARK_SM_SW, B.ARTS["mark-small"].box),
    "wordmark": stroked_svg(B.WM_LINES, B.WM_SW, B.ARTS["wordmark"].box, B.WM_RING, B.WM_DOT),
}
vitems = []
for name, ref in checks.items():
    ref_path = os.path.join(WORK, f"ref-{name}.svg")
    with open(ref_path, "w") as fh:
        fh.write(ref)
    out_path = os.path.join(WORK, f"out-{name}.svg")
    with open(out_path, "w") as fh:
        fh.write(B.svg_logo(B.ARTS[name], "#000", "x"))
    aw, ah = B.ARTS[name].size
    h = round(1600 * ah / aw)
    vitems += [(ref_path, 1600, h), (out_path, 1600, h)]
w, h, boxes = sheet_page("verify.html", vitems)
img = shoot("verify.html", os.path.join(WORK, "verify.png"), w, h)
report = []
for i, name in enumerate(checks):
    a = img.crop(boxes[2 * i]).getchannel("A")
    b = img.crop(boxes[2 * i + 1]).getchannel("A")
    diff = ImageChops.difference(a, b)
    hist = diff.histogram()
    big = sum(hist[64:])
    worst = max(i for i, v in enumerate(hist) if v)
    ink = sum(1 for v in a.getdata() if v > 127)
    report.append(f"{name}: {big} px differ by >25% (of {ink} ink px), worst {worst}/255")
print("\n".join(report))
