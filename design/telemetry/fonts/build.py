"""Build Telemetry's self-hosted fonts in priv/static/fonts from pinned google/fonts sources.

    python build.py SOURCE_DIR OUT_DIR

SOURCE_DIR receives the downloads; OUT_DIR is normally priv/static/fonts. Needs
fonttools and brotli. See README.md for why each step exists.
"""

import sys
import urllib.request
from pathlib import Path

from fontTools import subset
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

# google/fonts main on 2026-10-16. Bump deliberately, then rebuild and look.
COMMIT = "47d54ca1ebb14fd864695f1d39dc734f39017c33"
BASE = f"https://raw.githubusercontent.com/google/fonts/{COMMIT}/ofl"

SOURCES = {
    "outfit": "outfit/Outfit%5Bwght%5D.ttf",
    "figtree": "figtree/Figtree%5Bwght%5D.ttf",
    "jetbrainsmono": "jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf",
    "ibmplexmono": "ibmplexmono/IBMPlexMono-Medium.ttf",
    "sourcecodepro": "sourcecodepro/SourceCodePro%5Bwght%5D.ttf",
}

LICENCES = {
    "Outfit-OFL.txt": "outfit/OFL.txt",
    "Figtree-OFL.txt": "figtree/OFL.txt",
    "JetBrainsMono-OFL.txt": "jetbrainsmono/OFL.txt",
    "IBMPlexMono-OFL.txt": "ibmplexmono/OFL.txt",
    "SourceCodePro-OFL.txt": "sourcecodepro/OFL.txt",
}

# Google's "latin" subset, plus the arrows and status glyphs Telemetry sets:
# → ↓ ↑ ≈ ✓ ✕ ↷ ◌ (the latin subset carries only ↑ and ↓).
UNICODES = (
    "U+0000-00FF,U+0131,U+0152-0153,U+02BB-02BC,U+02C6,U+02DA,U+02DC,U+0304,"
    "U+0308,U+0329,U+2000-206F,U+20AC,U+2122,U+2212,U+2215,U+FEFF,U+FFFD,"
    "U+2190-2199,U+21B7,U+2248,U+2713,U+2715,U+25CC"
)

# JetBrains Mono lacks these two. Both donors share its 1000-unit em and
# 600-unit advance, so the glyphs drop into the column without rescaling.
# Plex Mono's ✓ has a near-vertical left arm and reads as √, so ✓ comes from
# Source Code Pro. Both are taken at weight 500, the weight status glyphs are
# set at (.ix-badge::before).
BORROWED = {0x2713: ("sourcecodepro", "uni2713"), 0x21B7: ("ibmplexmono", "uni21B7")}
BORROWED_WEIGHT = 500


def fetch(path, dest):
    if not dest.exists():
        urllib.request.urlretrieve(f"{BASE}/{path}", dest)
    return dest


def borrow(font, donors):
    """Copy BORROWED glyphs from their donors into font, decomposed, as static outlines."""
    # Tables decompile lazily against the glyph count; read them all before it changes.
    font.ensureDecompiled()
    order = list(font.getGlyphOrder())

    for code, (key, name) in BORROWED.items():
        assert code not in font.getBestCmap(), f"U+{code:04X} is no longer missing; drop it from BORROWED"
        donor = donors[key]
        donor_glyphs = donor.getGlyphSet()
        source = donor.getBestCmap()[code]
        rec = DecomposingRecordingPen(donor_glyphs)
        donor_glyphs[source].draw(rec)
        pen = TTGlyphPen(None)
        rec.replay(pen)
        glyph = pen.glyph()

        order.append(name)
        font["glyf"].glyphs[name] = glyph
        glyph.recalcBounds(font["glyf"])
        font["hmtx"].metrics[name] = (donor["hmtx"][source][0], glyph.xMin)
        font["gvar"].variations[name] = []
        for table in font["cmap"].tables:
            if table.isUnicode():
                table.cmap[code] = name

    font.setGlyphOrder(order)
    font["glyf"].glyphOrder = order
    # HVAR indexes advance deltas by glyph id; the new ids have no entry, and a
    # mono's advances never vary, so the browser's gvar fallback is exact.
    if "HVAR" in font:
        del font["HVAR"]


def ship(font, out):
    options = subset.Options()
    options.layout_features = ["*"]
    options.flavor = "woff2"
    options.name_IDs = ["*"]
    options.notdef_outline = True
    subsetter = subset.Subsetter(options)
    subsetter.populate(unicodes=subset.parse_unicodes(UNICODES))
    subsetter.subset(font)
    font.flavor = "woff2"
    font.save(out)


def main(source_dir, out_dir):
    source_dir.mkdir(parents=True, exist_ok=True)
    src = {k: fetch(p, source_dir / Path(p).name.replace("%5B", "[").replace("%5D", "]")) for k, p in SOURCES.items()}

    ship(TTFont(src["outfit"]), out_dir / "Outfit-Variable-latin.woff2")
    ship(TTFont(src["figtree"]), out_dir / "Figtree-Variable-latin.woff2")

    mono = TTFont(src["jetbrainsmono"])
    scp = TTFont(src["sourcecodepro"])
    donors = {
        "ibmplexmono": TTFont(src["ibmplexmono"]),
        "sourcecodepro": instantiateVariableFont(scp, {"wght": BORROWED_WEIGHT}),
    }
    borrow(mono, donors)
    ship(mono, out_dir / "JetBrainsMono-Variable-latin.woff2")

    for name, path in LICENCES.items():
        (out_dir / name).write_bytes(fetch(path, source_dir / name).read_bytes())


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
