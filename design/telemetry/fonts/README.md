Telemetry's three faces are built from pinned google/fonts sources, not downloaded from the Google Fonts CSS API. That API serves only unicode-range subsets, and none of them carries `→` (ADR-0218).

Rebuild (needs Python with `fonttools` and `brotli`):

    python build.py SOURCE_DIR ../../../priv/static/fonts

It writes these files:

- `Outfit-Variable-latin.woff2` (display, weights 100–900)
- `Figtree-Variable-latin.woff2` (interface, weights 300–900)
- `JetBrainsMono-Variable-latin.woff2` (data, weights 100–800)
- each source's OFL licence

Each font gets Google's latin set plus the arrows and status glyphs Telemetry sets (`→ ↓ ↑ ≈ ✓ ✕ ↷ ◌`).

JetBrains Mono lacks `✓` and `↷`, so the build copies them from other fonts:

- `✓` from Source Code Pro. Plex Mono's `✓` has a near-vertical left arm and reads as `√`.
- `↷` from IBM Plex Mono.

That is why `SourceCodePro-OFL.txt` and `IBMPlexMono-OFL.txt` ship. Both donors use a 1000-unit em and a 600-unit advance, so the copied glyphs keep the column. They are static outlines at weight 500, the weight status glyphs are set at, and they do not follow the weight axis. The merged font keeps the name JetBrains Mono, because both donor licences reserve their names ("Source", "Plex"). The build asserts that each copied glyph is still missing from JetBrains Mono, so an upstream release that adds one fails the build rather than being silently shadowed.

The build pins a google/fonts commit (`COMMIT` in `build.py`). To bump it, change the commit, rebuild, and look at `/dev/design` in both themes before committing the fonts.
