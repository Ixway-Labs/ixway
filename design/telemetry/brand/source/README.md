Regenerate the kit (needs Python with `skia-pathops` and `Pillow`, and Google Chrome for PNG rendering):

    python render.py OUT_DIR WORK_DIR CHROME_PROFILE_DIR   # SVGs, PNGs, icons, outline check
    python sheet.py OUT_DIR sheet.html                      # then screenshot sheet.html

`build.py` holds the geometry (stroke centrelines, widths, wordmark spacing). Edit there, never the SVGs.
