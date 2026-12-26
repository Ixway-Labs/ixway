# /// script
# requires-python = ">=3.11"
# dependencies = ["fonttools==4.60.1", "brotli==1.1.0", "uharfbuzz==0.51.6"]
# ///
"""Draws the README's graphics. Run `uv run docs/readme/build.py` from the repository root.

Each figure is written four times, in light and dark: `<name>-<theme>.svg` for a
desktop column (838 px on GitHub) and `<name>-phone-<theme>.svg` for a 324 px one.

The order of the README's `<source>` elements matters. Once a reader has picked a
GitHub theme, GitHub replaces the whole `media` of every source that names a
colour scheme, and the width beside it is lost. With the wide dark picture first,
such a reader gets that one at any width, never a phone picture on a desktop.

An SVG shown as an image loads no fonts, so text is drawn as outlines of the
app's own faces, each glyph defined once. Colours come from the Telemetry
tokens. The figure without animation is the complete picture: motion is CSS
only, inside `prefers-reduced-motion: no-preference`, and every loop starts
from its finished state.

Every name and number is made up. The amounts add up to one another.
"""

import json
import math
import re
from io import BytesIO
from pathlib import Path

import uharfbuzz as hb
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.ttLib import TTFont

HERE = Path(__file__).parent
ROOT = HERE.parent.parent
BRAND = ROOT / "design/telemetry/brand/svg"

TOKENS = {
    token["name"]: token["value"]
    for token in json.loads((ROOT / "design/telemetry/tokens.json").read_text())["color"]["tokens"]
}
# CSS variable -> Telemetry token.
PALETTE = {
    "ground": "base-200",
    "card": "base-100",
    "well": "base-150",
    "rule": "base-300",
    "ink": "base-content",
    "muted": "base-content-muted",
    "accent": "primary-text",
    "local": "route-local",
    "cloud": "route-cloud",
    "waste": "flame-overhead-line",
}
# Amber as text needs more contrast on white than the token's line value has.
WASTE_TEXT = {"light": "#935600", "dark": "#e0a030"}


def palette(theme):
    values = {name: TOKENS[token][theme] for name, token in PALETTE.items()}
    values["wastetext"] = WASTE_TEXT[theme]
    return "".join(f"--{name}:{value};" for name, value in values.items())


def n(value):
    text = f"{value:.2f}".rstrip("0").rstrip(".")
    return "0" if text in ("-0", "") else text


# Digits of one width, and no code ligatures (they pull "https://" apart).
FEATURES = {"tnum": True, "calt": False, "liga": False}


class Face:
    def __init__(self, key, filename, weight):
        self.key = key
        font = TTFont(ROOT / "priv/static/fonts" / filename)
        font.flavor = None
        plain = BytesIO()
        font.save(plain)
        self.upem = font["head"].unitsPerEm
        self.order = font.getGlyphOrder()
        self.glyphs = font.getGlyphSet(location={"wght": weight})
        self.shaper = hb.Font(hb.Face(plain.getvalue()))
        self.shaper.set_variations({"wght": weight})

    def shape(self, text, features):
        buffer = hb.Buffer()
        buffer.add_str(text)
        buffer.guess_segment_properties()
        hb.shape(self.shaper, buffer, features)
        x, placed = 0, []
        for info, position in zip(buffer.glyph_infos, buffer.glyph_positions):
            assert info.codepoint != 0, f"{self.key} has no glyph for part of {text!r}"
            placed.append((info.codepoint, x + position.x_offset))
            x += position.x_advance
        return placed, x

    def outline(self, glyph):
        pen = SVGPathPen(self.glyphs, ntos=lambda v: str(round(v)))
        self.glyphs[self.order[glyph]].draw(TransformPen(pen, (1, 0, 0, -1, 0, 0)))
        return pen.getCommands()


FACES = {
    "display": Face("d", "Outfit-Variable-latin.woff2", 700),
    "body": Face("b", "Figtree-Variable-latin.woff2", 450),
    "strong": Face("s", "Figtree-Variable-latin.woff2", 650),
    "mono": Face("m", "JetBrainsMono-Variable-latin.woff2", 450),
    "monob": Face("n", "JetBrainsMono-Variable-latin.woff2", 650),
}


class Figure:
    """One drawing. `t` is the length of its loop in seconds."""

    def __init__(self, width, height, label, t=12):
        self.w, self.h, self.label, self.t = width, height, label, t
        self.defs, self.body, self.css, self.ids = {}, [], [], 0

    def add(self, markup):
        self.body.append(markup)

    def next_id(self):
        self.ids += 1
        return f"k{self.ids}"

    # -- text --------------------------------------------------------------

    def measure(self, text, size, face="body", track=0):
        placed, advance = FACES[face].shape(text, FEATURES)
        return advance * size / FACES[face].upem + track * size * len(placed)

    def text(self, x, y, text, size=13, face="body", fill="ink", anchor="start", track=0, attrs=""):
        kind = FACES[face]
        placed, _ = kind.shape(text, FEATURES)
        width = self.measure(text, size, face, track)
        x -= {"start": 0, "middle": width / 2, "end": width}[anchor]
        assert -0.5 <= x and x + width <= self.w + 0.5, f"{text!r} runs off the figure"
        uses = []
        for index, (glyph, at) in enumerate(placed):
            outline = kind.outline(glyph)
            if not outline:
                continue
            key = f"{kind.key}{glyph}"
            self.defs[key] = f'<path id="{key}" d="{outline}"/>'
            uses.append(f'<use href="#{key}" x="{round(at + index * track * kind.upem)}"/>')
        scale = f"{size / kind.upem:.5f}".lstrip("0")
        self.add(
            f'<g fill="var(--{fill})" transform="translate({n(x)} {n(y)}) scale({scale})"{attrs}>'
            f'{"".join(uses)}</g>'
        )
        return x + width

    def label_text(self, x, y, text, fill="muted", anchor="start", size=11):
        return self.text(x, y, text.upper(), size, "mono", fill, anchor, track=0.05)

    # -- shapes ------------------------------------------------------------

    def rect(self, x, y, w, h, fill="none", stroke=None, r=0, sw=1.5, attrs=""):
        line = f' stroke="var(--{stroke})" stroke-width="{sw}"' if stroke else ""
        paint = "none" if fill == "none" else f"var(--{fill})"
        self.add(
            f'<rect x="{n(x)}" y="{n(y)}" width="{n(w)}" height="{n(h)}"'
            f'{f" rx={chr(34)}{r}{chr(34)}" if r else ""} fill="{paint}"{line}{attrs}/>'
        )

    def line(self, d, stroke="rule", sw=1.5, attrs=""):
        self.add(f'<path d="{d}" fill="none" stroke="var(--{stroke})" stroke-width="{sw}"{attrs}/>')

    def ground(self):
        self.rect(0.75, 0.75, self.w - 1.5, self.h - 1.5, "ground", "rule", 6)

    # -- motion ------------------------------------------------------------

    def keyframes(self, prop, stops):
        """An animation class over the loop. `stops` is [(second, value)]."""
        name = self.next_id()
        frames = "".join(f"{n(100 * at / self.t)}%{{{prop}:{value}}}" for at, value in stops)
        self.css.append(f"@keyframes {name}{{{frames}}}.{name}{{animation:{name} {n(self.t)}s infinite}}")
        return name

    def appear(self, start, end=None, fade=0.5, low=0):
        """Dim until `start`, then shown until the loop fades out for its restart."""
        end = end or self.t - 0.6
        return self.keyframes(
            "opacity", [(0, low), (start, low), (start + fade, 1), (end, 1), (self.t, low)]
        )

    def during(self, start, end, rest=0):
        """Shown only between two moments; `rest` is its opacity in a still picture."""
        step = 0.01
        stops = [(0, 1 if start <= 0 else 0)]
        if start > 0:
            stops += [(start - step, 0), (start, 1)]
        stops += [(end - step, 1), (end, 0), (self.t, 0)] if end < self.t else [(self.t, 1)]
        return self.keyframes("opacity", stops), f' opacity="{rest}"'

    def group(self, classes="", attrs=""):
        self.add(f'<g{f" class={chr(34)}{classes}{chr(34)}" if classes else ""}{attrs}>')

    def end(self):
        self.add("</g>")

    # -- output ------------------------------------------------------------

    def render(self, theme, hold=0):
        root = f"svg{{{palette(theme)}}}"
        # Start inside the finished state, so a reader arrives at a whole picture.
        delay = f"g,path,rect,circle{{animation-delay:-{n(hold)}s!important}}" if hold else ""
        motion = f"@media(prefers-reduced-motion:no-preference){{{''.join(self.css)}{delay}}}" if self.css else ""
        return (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {n(self.w)} {n(self.h)}" '
            f'width="{n(self.w)}" height="{n(self.h)}" role="img"><title>{self.label}</title>'
            f"<style>{root}{motion}</style><defs>{''.join(self.defs.values())}</defs>"
            f"{''.join(self.body)}</svg>\n"
        )


def artwork(name):
    source = (BRAND / f"{name}.svg").read_text()
    return re.search(r' d="([^"]+)"', source).group(1)


# -- the flowing mark ------------------------------------------------------

GRID = {"TL": (8, 10), "BL": (8, 38), "TR": (40, 10), "BR": (40, 38), "J1": (16.083, 24), "J2": (31.917, 24)}


def bezier(p0, p1, p2, p3, steps=60):
    points = []
    for i in range(steps + 1):
        t = i / steps
        u = 1 - t
        points.append(tuple(
            u**3 * a + 3 * u * u * t * b + 3 * u * t * t * c + t**3 * d
            for a, b, c, d in zip(p0, p1, p2, p3)
        ))
    return points


def length(points):
    return sum(math.dist(a, b) for a, b in zip(points, points[1:]))


class Flow:
    """Requests enter the mark's left arms as dashes and leave its right arms as dots."""

    SPEED = 62

    def __init__(self, figure, cx, cy, scale):
        self.f, self.s = figure, scale
        self.ox, self.oy = cx - 24 * scale, cy - 24 * scale
        self.at = {k: (self.ox + x * scale, self.oy + y * scale) for k, (x, y) in GRID.items()}
        self.ins, self.outs, self.packets = {}, {}, []

    def rail(self, arm, x, y):
        tip = self.at[arm]
        side = 1 if x > tip[0] else -1
        rise = -1 if arm[0] == "T" else 1
        near = (tip[0] + side * 9 * self.s / 3, tip[1] + rise * 15.6 * self.s / 3)
        far = (x + (tip[0] - x) * 0.55, y)
        curve = [(x, y), far, near, tip]
        store = self.ins if side < 0 else self.outs
        store[(arm, y)] = curve
        d = "M{} {}C{} {} {} {} {} {}".format(*(n(v) for p in curve for v in p))
        self.f.line(d, "rule", 1.5)
        return arm, y

    def send(self, start, finish, phase, gap, colour):
        a, b = self.ins[start], self.outs[finish]
        j1, j2 = self.at["J1"], self.at["J2"]
        points = bezier(*a) + [j1, j2] + bezier(*reversed(b))
        d = "M{} {}C{} {} {} {} {} {}".format(*(n(v) for p in a for v in p))
        d += f"L{n(j1[0])} {n(j1[1])}L{n(j2[0])} {n(j2[1])}L{n(b[3][0])} {n(b[3][1])}"
        d += "C{} {} {} {} {} {}".format(*(n(v) for p in (b[2], b[1], b[0]) for v in p))
        self.packets.append((d, length(points), phase, gap, colour))

    def stroke(self, packet, dash, width, colour, clip):
        d, _total, phase, gap, _ = packet
        f = self.f
        name = f.next_id()
        offset = dash / 2 - phase
        f.css.append(
            f"@keyframes {name}{{from{{stroke-dashoffset:{n(offset)}}}to{{stroke-dashoffset:{n(offset - gap)}}}}}"
            f".{name}{{animation:{name} {n(gap / self.SPEED)}s linear infinite}}"
        )
        f.add(
            f'<path class="{name}" clip-path="url(#{clip})" d="{d}" fill="none" stroke="var(--{colour})" '
            f'stroke-width="{n(width)}" stroke-linecap="round" stroke-linejoin="round" '
            f'stroke-dasharray="{n(dash)} {n(gap - dash)}" stroke-dashoffset="{n(offset)}"/>'
        )

    def draw(self, dash, width):
        f, s = self.f, self.s
        left, right = self.at["J1"][0], self.at["J2"][0]
        mark = artwork("ixway-mark-ink")
        place = f"translate({n(self.ox + 5.3 * s)} {n(self.oy + 7.3 * s)}) scale({n(s)})"
        f.defs["in"] = f'<clipPath id="in"><rect width="{n(left)}" height="{f.h}"/></clipPath>'
        f.defs["out"] = f'<clipPath id="out"><rect x="{n(right)}" width="{n(f.w - right)}" height="{f.h}"/></clipPath>'
        f.defs["mk"] = f'<clipPath id="mk"><path transform="{place}" d="{mark}"/></clipPath>'
        for packet in self.packets:
            self.stroke(packet, dash, width, "ink", "in")
            self.stroke(packet, 0.01, width + 0.6, packet[4], "out")
        f.add(f'<path transform="{place}" d="{mark}" fill="var(--ink)"/>')
        for packet in self.packets:
            self.stroke(packet, dash * 0.45, 2.1 * s, "ground", "mk")


# -- figures ---------------------------------------------------------------


def hero(phone):
    label = (
        "Claude Code, Codex, Cursor and OpenCode send requests through Ixway to cloud and local models. "
        "Below, Ixway lists two of them with their estimated cost, $0.1934 in the cloud and $0.00 on a local "
        "model, and marks $0.0595 of the first as tokens sent again above the cache rate. Illustrative figures."
    )
    f = Figure(324, 444, label) if phone else Figure(838, 448, label)
    f.ground()
    if phone:
        flow = Flow(f, 162, 116, 2.1)
        edge, size, ys = 14, 11, (58, 90, 146, 178)
        heads = 26
    else:
        flow = Flow(f, 419, 134, 3.7)
        edge, size, ys = 28, 14, (72, 110, 176, 214)
        heads = 34
    far = f.w - edge
    f.label_text(edge, heads, "Your agents", size=10.5 if phone else 11.5)
    f.label_text(far, heads, "Models", anchor="end", size=10.5 if phone else 11.5)
    arms = ("TL", "TL", "BL", "BL"), ("TR", "TR", "BR", "BR")
    ins = [flow.rail(arm, edge, y) for arm, y in zip(arms[0], ys)]
    outs = [flow.rail(arm, far, y) for arm, y in zip(arms[1], ys)]
    names = ("Claude Code", "Codex", "Cursor", "OpenCode")
    models = (("Anthropic", "cloud"), ("OpenAI", "cloud"), ("vLLM", "local"), ("Ollama", "local"))
    for y, name, (model, where) in zip(ys, names, models):
        f.text(edge, y - 7, name, size, "strong")
        end = f.text(far, y - 7, model, size, "strong", anchor="end")
        if not phone:
            f.text(end - f.measure(model, size, "strong") - 10, y - 7, where, 12, "mono", where, "end")
    routes = (
        (0, 0, 60, 330, "cloud"), (0, 2, 215, 410, "local"), (1, 1, 140, 360, "cloud"),
        (2, 3, 30, 390, "local"), (3, 2, 170, 350, "local"), (3, 0, 300, 430, "cloud"),
    )
    shrink = 0.55 if phone else 1
    for a, b, phase, gap, colour in routes:
        flow.send(ins[a], outs[b], phase * shrink, gap * (0.6 if phone else 0.72), colour)
    flow.draw(14 if phone else 24, 5 if phone else 7)

    # The ledger: what the same traffic looks like once it has been recorded.
    rows = (
        ("Plan the payments refactor", "Claude Code", "claude-fable-5-1", "cloud", "$0.1934", 1.2),
        ("Fix the failing test", "OpenCode", "qwen3-coder", "local", "$0.00", 3.4),
    )
    waste = "6,100 tokens sent again above the cache rate"
    if phone:
        x, w, top = 12, 300, 206
        f.rect(x, top, w, 204, "card", "rule", 6)
        f.label_text(x + 12, top + 21, "Recorded", size=10.5)
        f.label_text(x + w - 12, top + 21, "Est. cost", anchor="end", size=10.5)
        y = top + 32
        for ask, agent, model, where, cost, at in rows:
            f.line(f"M{x} {y}h{w}")
            f.group(f.appear(at))
            f.text(x + 12, y + 22, ask, 13.5, "strong")
            f.text(x + w - 12, y + 22, cost, 13.5, "monob", anchor="end")
            f.text(x + 12, y + 41, agent, 11.5, "body", "muted")
            f.text(x + w - 12, y + 41, f"{model} · {where}", 11, "mono", where, "end")
            f.end()
            y += 54
        f.line(f"M{x} {y}h{w}")
        f.group(f.appear(5.6))
        f.rect(x + 12, y + 14, 3, 36, "waste")
        f.text(x + 24, y + 26, "Of that, waste", 13.5, "strong", "wastetext")
        f.text(x + w - 12, y + 26, "$0.0595", 13.5, "monob", "wastetext", "end")
        f.text(x + 24, y + 46, waste, 11.5, "body", "muted")
        f.end()
        f.text(162, 431, "Illustrative figures", 11, "body", "muted", "middle")
    else:
        x, w, top = 28, 782, 252
        f.rect(x, top, w, 154, "card", "rule", 6)
        columns = x + 18, x + 300, x + 440, x + w - 18
        for at, head, anchor in zip(columns, ("Request", "From", "Answered by", "Est. cost"),
                                    ("start", "start", "start", "end")):
            f.label_text(at, top + 24, head, anchor=anchor)
        y = top + 36
        for ask, agent, model, where, cost, at in rows:
            f.line(f"M{x} {y}h{w}")
            f.group(f.appear(at))
            f.text(columns[0], y + 25, ask, 15, "strong")
            f.text(columns[1], y + 25, agent, 14, "body", "muted")
            end = f.text(columns[2], y + 25, model, 13, "mono")
            f.text(end + 12, y + 25, where, 13, "mono", where)
            f.text(columns[3], y + 25, cost, 14, "monob", anchor="end")
            f.end()
            y += 39
        f.line(f"M{x} {y}h{w}")
        f.group(f.appear(5.6))
        f.rect(x + 18, y + 12, 3, 17, "waste")
        end = f.text(columns[0] + 12, y + 25, "Of that, waste", 15, "strong", "wastetext")
        f.text(columns[1], y + 25, waste, 14, "body", "muted")
        f.text(columns[3], y + 25, "$0.0595", 14, "monob", "wastetext", "end")
        f.end()
        f.text(419, 430, "Illustrative figures", 12, "body", "muted", "middle")
    return f, 7.5


# second in the loop -> (place on the track, clock, who, did what, cost so far, tag)
BEATS = (
    (0.03, "0:02", "you", "Add idempotency keys to the payments API", "$1.75"),
    (0.22, "0:17", "agent · read", "payments/handler.ex, 6.9k characters back", "$3.42"),
    (0.42, "0:33", "agent · delegate", "Started a test runner on a local model", "$5.60"),
    (0.59, "0:46", "test runner · bash", "Ran 12 tests, 1 failed", "$7.05"),
    (0.80, "1:02", "agent · edit", "Scoped the key lookup in idempotency.ex", "$8.91"),
    (0.97, "1:16", "agent · bash", "All 12 tests pass, pull request opened", "$11.34"),
)


def replay(phone):
    label = (
        "One coding session replayed. A playhead crosses 1 hour 18 minutes of messages, model activity, tool calls "
        "and context size while the estimated cost climbs from $1.75 to $11.34, and a tape says what the agent did "
        "at each point. Illustrative figures."
    )
    f = Figure(324, 549, label, 18) if phone else Figure(838, 462, label, 18)
    lanes = json.loads((HERE / "heartbeat.json").read_text())
    f.ground()
    pad = 14 if phone else 28
    left = pad + (0 if phone else 84)
    span = f.w - pad - left
    hold = 3.2  # seconds at the end with the whole session played
    run = f.t - hold
    moments = [0] + [run * beat[0] / BEATS[-1][0] for beat in BEATS[1:]] + [f.t]

    f.label_text(pad, 28 if phone else 36, "Session · 47 turns · 1h 18m active", size=10.5 if phone else 11.5)
    title = "Add idempotency keys to the payments API"
    if phone:
        f.text(pad, 50, title, 14, "strong")
        cost_x, cost_y, cost_size, anchor = pad, 88, 30, "start"
    else:
        f.text(pad, 64, title, 20, "display")
        cost_x, cost_y, cost_size, anchor = f.w - pad, 64, 34, "end"
        f.label_text(f.w - pad, 30, "Est. cost so far", anchor="end", size=11.5)
    for index, beat in enumerate(BEATS):
        last = index == len(BEATS) - 1
        name, attrs = f.during(moments[index], moments[index + 1], 1 if last else 0)
        f.group(name, attrs)
        end = f.text(cost_x, cost_y, beat[4], cost_size, "display", anchor=anchor)
        if phone:
            f.text(end + 8, cost_y, "est. cost so far", 12, "body", "muted")
        f.end()

    top = 112 if phone else 96
    f.line(f"M{pad} {top - 6 if not phone else top - 8}H{f.w - pad}")
    scale = span / 1000
    row = 25 if phone else 28
    names = ("You", "Model", "Tools", "Context")
    ys = [top + 12 + i * row for i in range(4)]
    if not phone:
        for y, name in zip(ys, names):
            f.label_text(pad, y + 11, name, size=11)

    def draw_lanes():
        for x in lanes["you"]:
            at = left + x * scale
            f.add(f'<path d="M{n(at - 4)} {ys[0] + 3}h8l-4 7z" fill="var(--ink)"/>')
        for kind, fill, opacity in (("o", "muted", 0.4), ("w", "muted", 1)):
            d = "".join(f"M{n(left + x * scale)} {ys[1]}h{n(w * scale)}v13h-{n(w * scale)}z"
                        for x, w, k in lanes["model"] if k == kind)
            f.add(f'<path d="{d}" fill="var(--{fill})" opacity="{opacity}"/>')
        d = "".join(f"M{n(left + x * scale)} {ys[2]}h{n(max(0.8, w * scale))}v14h-{n(max(0.8, w * scale))}z"
                    for x, w in lanes["tools"])
        f.add(f'<path d="{d}" fill="var(--ink)"/>')
        base = ys[3] + 18
        points = [(left + x * scale, base - y * 0.85) for x, y in lanes["context"]]
        f.line("M" + "L".join(f"{n(x)} {n(y)}" for x, y in points), "ink", 1.5)

    # Ahead of the playhead the session is faint; a clip uncovers it.
    f.group(attrs=' opacity=".28"')
    draw_lanes()
    f.end()
    first = BEATS[0][0]
    shift = f.keyframes(
        "transform",
        [(0, f"translateX({n(-(1 - first) * span)}px)"), (run, "translateX(0)"), (f.t, "translateX(0)")],
    )
    f.css.append(f".{shift}{{animation-timing-function:linear}}")
    f.defs["pl"] = (
        f'<clipPath id="pl"><rect class="{shift}" x="{n(left - 6)}" y="{top - 2}" width="{n(span + 6)}" height="{row * 4 + 20}"/></clipPath>'
    )
    f.group(attrs=' clip-path="url(#pl)"')
    draw_lanes()
    f.end()
    bottom = ys[3] + 24
    f.group(shift)
    f.rect(f.w - pad - 1, top, 2, bottom - top, "accent")
    f.end()
    if phone:
        x = pad
        for mark, name in (("you", "You"), ("model", "Model"), ("tools", "Tools"), ("ctx", "Context")):
            y = bottom + 16
            if mark == "you":
                f.add(f'<path d="M{x} {y - 8}h8l-4 7z" fill="var(--ink)"/>')
            elif mark == "model":
                f.rect(x, y - 9, 9, 9, "muted")
            elif mark == "tools":
                f.add(f'<path d="M{x} {y - 9}h2v9h-2zM{x + 3.5} {y - 9}h2v9h-2zM{x + 7} {y - 9}h2v9h-2z" fill="var(--ink)"/>')
            else:
                f.line(f"M{x} {y - 1}l9 -7", "ink", 1.5)
            x = f.text(x + 14, y, name, 11.5, "body", "muted") + 14
        tape = bottom + 34
    else:
        tape = bottom + 18
        for minute in range(0, 79, 26):
            f.text(left + span * minute / 78, bottom + 12, f"{minute // 60}:{minute % 60:02d}", 11, "mono", "muted",
                   "start" if minute == 0 else "end" if minute == 78 else "middle")
        tape += 14

    # The tape: one line for each beat, newest lit.
    pitch = 43 if phone else 30
    for index, (_, clock, who, did, cost) in enumerate(BEATS):
        y = tape + index * pitch
        last = index == len(BEATS) - 1
        f.line(f"M{pad} {n(y)}H{f.w - pad}")
        name, attrs = f.during(moments[index], moments[index + 1], 1 if last else 0)
        f.rect(pad, y + 0.75, f.w - 2 * pad, pitch - 1.5, "card", attrs=f' class="{name}"{attrs}')
        f.rect(pad, y + 0.75, 3, pitch - 1.5, "accent", attrs=f' class="{name}"{attrs}')
        if index:
            shown = f.keyframes("opacity", [(0, 0.35), (moments[index] - 0.01, 0.35), (moments[index], 1), (f.t, 1)])
            f.group(shown)
        else:
            f.group()
        if phone:
            f.text(pad + 12, y + 17, who, 11, "mono", "muted")
            f.text(f.w - pad - 10, y + 17, cost, 11.5, "monob", anchor="end")
            f.text(pad + 12, y + 34, did, 13, "body")
        else:
            f.text(pad + 14, y + 20, clock, 13, "mono", "muted")
            f.text(left, y + 20, who, 13, "mono")
            f.text(left + 176, y + 20, did, 14.5, "body")
            f.text(f.w - pad - 14, y + 20, cost, 13, "monob", anchor="end")
        f.end()
    end = tape + len(BEATS) * pitch
    f.line(f"M{pad} {n(end)}H{f.w - pad}")
    f.text(f.w / 2, end + 21, "Illustrative figures", 11 if phone else 12, "body", "muted", "middle")
    assert round(end + 34) == f.h, round(end + 34)
    return f, run + 1


def waste(phone):
    label = (
        "Where one session's $11.34 went. $3.52 paid for context sent again above the cache rate, $0.36 for tool "
        "definitions on turns that called no tool, and $0.20 for output from interrupted streams: $4.08 worth a "
        "look. The other $7.26 is everything else. Illustrative figures."
    )
    rows = (
        ("Sent again above the cache rate", "361,000 tokens the session had already sent", 3.52, 1.6),
        ("Unused tool definitions", "Included on turns that called no tool", 0.36, 3.6),
        ("Discarded output", "Billed on streams the client cut off", 0.20, 5.6),
    )
    total, found = 11.34, 4.08
    f = Figure(324, 430, label) if phone else Figure(838, 364, label)
    f.ground()
    pad = 14 if phone else 28
    span = f.w - 2 * pad
    f.label_text(pad, 28 if phone else 36, "One session, estimated cost", size=10.5 if phone else 11.5)
    y = 60 if phone else 72
    size = 28 if phone else 34
    f.text(pad, y, "$11.34", size, "display")
    f.group(f.appear(7.2))
    if phone:
        f.text(f.w - pad, y, "$4.08", size, "display", "wastetext", "end")
        f.text(f.w - pad, y - 32, "worth a look", 12, "body", "wastetext", "end")
    else:
        end = f.w - pad
        f.text(end, y, "$4.08", size, "display", "wastetext", "end")
        f.text(end - f.measure("$4.08", size, "display") - 12, y, "worth a look", 16, "strong", "wastetext", "end")
    f.end()

    # The whole bill as one bar; each kind of waste lights its own share.
    top, tall = (76, 22) if phone else (92, 26)
    f.rect(pad, top, span, tall, "ink")
    x = f.w - pad
    for _, _, amount, at in rows:
        width = span * amount / total
        x -= width
        f.group(f.appear(at))
        f.rect(x, top, width, tall, "waste")
        f.rect(x - 0.75, top, 1.5, tall, "ground")
        f.end()
    y = top + tall + (18 if phone else 20)
    pitch = 76 if phone else 54
    widest = 296 if phone else 250
    for name, why, amount, at in rows:
        f.line(f"M{pad} {y}H{f.w - pad}")
        f.group(f.appear(at, low=0.3))
        width = max(4, widest * amount / rows[0][2])
        if phone:
            f.text(pad, y + 23, name, 14, "strong")
            f.text(f.w - pad, y + 23, f"${amount:.2f}", 14, "monob", "wastetext", "end")
            f.text(pad, y + 42, why, 12.5, "body", "muted")
            f.rect(pad, y + 53, width, 8, "waste")
        else:
            f.text(pad, y + 23, name, 16, "strong")
            f.text(pad, y + 42, why, 13.5, "body", "muted")
            f.rect(440, y + 20, width, 14, "waste")
            f.text(f.w - pad, y + 32, f"${amount:.2f}", 16, "monob", "wastetext", "end")
        f.end()
        y += pitch
    f.line(f"M{pad} {y}H{f.w - pad}")
    if phone:
        f.text(pad, y + 22, "Everything else", 13, "body", "muted")
        f.text(f.w - pad, y + 22, "$7.26", 13, "mono", "muted", "end")
        f.text(162, y + 60, "Leads to check, not proven savings.", 11, "body", "muted", "middle")
        f.text(162, y + 76, "Illustrative figures", 11, "body", "muted", "middle")
    else:
        f.text(pad, y + 24, "Everything else", 14, "body", "muted")
        f.text(f.w - pad, y + 24, "$7.26", 14, "mono", "muted", "end")
        f.text(419, y + 53, "Leads to check, not proven savings. Illustrative figures.", 12, "body", "muted", "middle")
    assert abs(sum(row[2] for row in rows) - found) < 1e-9 and round(total - found, 2) == 7.26
    return f, 9


def routing(phone):
    label = (
        "Two routing profiles. ixway/plan asks for Frontier quality, so the local Standard model is passed over and "
        "claude-fable-5-1 answers in the cloud. ixway/tests accepts Standard quality and lists the local model "
        "first, so qwen3-coder answers on your own hardware, with a cloud model next if it fails. Illustrative."
    )
    lanes = (
        ("ixway/plan", "Plan the payments refactor", "Frontier", 0.8, 1, (
            ("qwen3-coder", "local", "Standard", "below the minimum quality"),
            ("claude-fable-5-1", "cloud", "Frontier", "answers · est. $0.1934"),
        )),
        ("ixway/tests", "Run the tests, fix the failure", "Standard", 5.2, 0, (
            ("qwen3-coder", "local", "Standard", "answers · $0.00"),
            ("claude-sonnet-5-5", "cloud", "Standard", "next if the first one fails"),
        )),
    )
    f = Figure(324, 432, label) if phone else Figure(838, 336, label)
    f.ground()
    pad = 14 if phone else 28
    tall = 196 if phone else 146
    for index, (profile, ask, quality, start, chosen, models) in enumerate(lanes):
        y = 14 + index * tall if phone else 22 + index * tall
        if index:
            f.line(f"M{pad} {y - 4 if phone else y - 6}H{f.w - pad}")
        if phone:
            f.text(pad, y + 22, f"“{ask}”", 14, "strong")
            f.text(pad, y + 44, profile, 13, "monob", "accent")
            f.text(f.w - pad, y + 44, f"minimum: {quality}", 12, "body", "muted", "end")
            gate, right = (pad + 8, y + 58), pad + 40
            rows = (y + 86, y + 140)
        else:
            f.text(pad, y + 34, f"“{ask}”", 16, "strong")
            f.text(pad, y + 60, profile, 14, "monob", "accent")
            f.text(pad, y + 82, f"Minimum quality: {quality}", 13.5, "body", "muted")
            gate, right = (330, y + 56), 420
            rows = (y + 30, y + 94)
            f.line(f"M270 {gate[1]}H{gate[0]}")
        paths = []
        for at in rows:
            mid = at - 5
            if phone:
                path = f"M{gate[0]} {gate[1]}V{mid - 8}q0 8 8 8H{right - 6}"
            elif mid < gate[1]:
                path = f"M{gate[0]} {gate[1]}H{gate[0] + 20}q8 0 8 -8V{mid + 8}q0 -8 8 -8H{right - 8}"
            else:
                path = f"M{gate[0]} {gate[1]}H{gate[0] + 20}q8 0 8 8V{mid - 8}q0 8 8 8H{right - 8}"
            f.line(path, "rule")
            paths.append(path)
        for order, ((model, where, grade, note), at, path) in enumerate(zip(models, rows, paths)):
            pick = order == chosen
            mid = at - 5
            if pick:
                whole = path if phone else f"M270 {gate[1]}H{gate[0]}" + path[path.index("H"):]
                drawn = f.keyframes(
                    "stroke-dashoffset",
                    [(0, 1), (start, 1), (start + 1.6, 0), (f.t - 0.6, 0), (f.t, 0)],
                )
                fade = f.keyframes("opacity", [(0, 0), (start, 0), (start + 0.1, 1), (f.t - 0.6, 1), (f.t, 0)])
                f.group(fade)
                f.line(whole, "accent", 3, f' pathLength="1" stroke-dasharray="1 1" class="{drawn}"')
                f.end()
            dim = "muted" if not pick else "ink"
            f.add(f'<circle cx="{right}" cy="{mid}" r="5" fill="var(--ground)" stroke="var(--rule)" stroke-width="1.5"/>')
            if pick:
                f.group(f.appear(start + 1.5, fade=0.3))
                f.add(f'<circle cx="{right}" cy="{mid}" r="6" fill="var(--accent)"/>')
                f.end()
            size = 13 if phone else 14.5
            end = f.text(right + 16, at, model, size, "monob" if pick else "mono", dim)
            f.text(end + 10, at, where, size - 1.5, "mono", where)
            f.text(f.w - pad, at, grade, size - 1, "body", "muted", "end")
            f.group(f.appear(start + (1.8 if pick else 0.4)))
            f.text(right + 16, at + (19 if phone else 21), note, 12.5 if phone else 13.5,
                   "strong" if pick else "body", "accent" if pick else "muted")
            f.end()
    y = f.h - 14
    f.text(f.w / 2, y, "Illustrative figures", 11 if phone else 12, "body", "muted", "middle")
    return f, 8.6


def tools(phone):
    label = (
        "Keep the tools you use: Claude Code, Codex, Cursor, OpenCode, Gemini CLI, Copilot CLI, Aider, Continue, Pi, "
        "Lemieux, Cline and Zed. Two settings change, the base URL and the key. The tool, its commands and, for "
        "Claude Code and Codex, your own subscription login can stay."
    )
    names = ("Claude Code", "Codex", "Cursor", "OpenCode", "Gemini CLI", "Copilot CLI",
             "Aider", "Continue", "Pi", "Lemieux", "Cline", "Zed")
    f = Figure(324, 460, label) if phone else Figure(838, 296, label)
    f.ground()
    pad = 14 if phone else 28
    f.label_text(pad, 28 if phone else 36, "Works with", size=10.5 if phone else 11.5)
    columns, pitch, first = (2, 27, 50) if phone else (2, 32, 66)
    width = 148 if phone else 164
    for index, name in enumerate(names):
        x = pad + (index % columns) * width
        y = first + (index // columns) * pitch
        f.rect(x, y - 8.5, 7, 7, "ink")
        f.text(x + 16, y, name, 14 if phone else 16, "strong")
    f.text(pad, first + 6 * pitch + (0 if phone else 4), "and more", 13 if phone else 14, "body", "muted")
    if phone:
        x, y, w = pad, 238, 296
        f.add(f'<path d="M162 206v18m-5 -6l5 6l5 -6" fill="none" stroke="var(--ink)" stroke-width="1.5"/>')
    else:
        x, y, w = 420, 28, 390
        f.add('<path d="M366 140h30m-7 -6l7 6l-7 6" fill="none" stroke="var(--ink)" stroke-width="1.5"/>')
    size = 12.5 if phone else 14
    f.rect(x, y, w, 102 if phone else 112, "card", "rule", 6)
    f.label_text(x + 14, y + 24, "Two settings change", "accent", size=10.5 if phone else 11.5)
    for index, (key, value) in enumerate((("Base URL", "https://ixway.example.com"), ("Key", "ixk_…"))):
        at = y + (52 if phone else 58) + index * (28 if phone else 32)
        f.text(x + 14, at, key, size + 0.5, "strong")
        f.text(x + (88 if phone else 110), at, value, size - (0.5 if phone else 0), "mono")
    y += 114 if phone else 126
    f.rect(x, y, w, 92 if phone else 114, "none", "rule", 6)
    f.label_text(x + 14, y + 24, "The rest can stay", size=10.5 if phone else 11.5)
    for index, line in enumerate(("Your commands, skills and project files",
                                  "Your own Claude or ChatGPT login")):
        f.text(x + 14, y + (49 if phone else 56) + index * (23 if phone else 28), line, 13 if phone else 15, "body")
    return f, 0


def overview(phone):
    label = "Watch the overview on ixway.ai, 37 seconds. You know what you spent on AI last month. Do you know where it went?"
    f = Figure(324, 236, label) if phone else Figure(838, 300, label)
    f.ground()
    mid = f.w / 2
    # The film's opening frame: requests go in, and nothing says where they went.
    y0, y1 = (112, 176) if phone else (138, 232)
    gap = 40 if phone else 84
    for y, bend in ((y0, 1), (y1, -1)):
        lean = 14 if phone else 22
        for spread in (0, 10 if phone else 16):
            a = y + spread * -bend
            f.line(f"M2 {n(a)}C{n(mid * 0.5)} {n(a)} {n(mid - gap - 40)} {n(y)} {n(mid - gap)} {n(y + bend * lean)}")
            f.line(f"M{f.w - 2} {n(a)}C{n(f.w - mid * 0.5)} {n(a)} {n(mid + gap + 40)} {n(y)} {n(mid + gap)} {n(y + bend * lean)}",
                   attrs=' opacity=".5"')
    dashes = ((0.05, y0 - 10, 26), (0.2, y0 - 9, 40), (0.12, y1 + 10, 34)) if phone else (
        (0.05, y0 - 16, 40), (0.13, y0 - 15.6, 66), (0.24, y0 - 0.5, 34), (0.06, y1 + 16, 44), (0.2, y1 + 0.5, 60))
    for at, y, w in dashes:
        f.rect(f.w * at, y - 3.5, w, 7, "ink", r=3.5)
    if phone:
        f.text(mid, 38, "You know what you spent", 19, "display", anchor="middle")
        f.text(mid, 62, "on AI last month.", 19, "display", anchor="middle")
        f.text(mid, 218, "Watch the overview · 37 seconds", 12.5, "strong", anchor="middle")
        cy, r = 134, 26
    else:
        f.text(mid, 56, "You know what you spent", 30, "display", anchor="middle")
        f.text(mid, 92, "on AI last month.", 30, "display", anchor="middle")
        f.text(mid, 278, "Watch the overview · 37 seconds", 15, "strong", anchor="middle")
        cy, r = 184, 38
    lime = TOKENS["primary"]["light"]
    edge = TOKENS["primary-content"]["light"]
    f.add(f'<circle cx="{mid}" cy="{cy}" r="{r}" fill="{lime}" stroke="{edge}" stroke-width="1.5"/>')
    f.add(f'<path d="M{n(mid - r * 0.26)} {n(cy - r * 0.42)}L{n(mid + r * 0.46)} {cy}L{n(mid - r * 0.26)} {n(cy + r * 0.42)}z" fill="{edge}" stroke="{edge}" stroke-width="2" stroke-linejoin="round"/>')
    return f, 0


FIGURES = {"hero": hero, "replay": replay, "waste": waste, "routing": routing, "tools": tools, "overview": overview}

if __name__ == "__main__":
    for name, draw in FIGURES.items():
        for size in ("", "-phone"):
            figure, hold = draw(bool(size))
            for theme in ("light", "dark"):
                path = HERE / f"{name}{size}-{theme}.svg"
                path.write_text(figure.render(theme, hold))
                print(f"{path.relative_to(ROOT)}  {path.stat().st_size / 1000:.1f} kB")
