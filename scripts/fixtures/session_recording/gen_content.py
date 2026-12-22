#!/usr/bin/env python3
"""Deterministic synthetic content for the two recording work repos.

    python3 -I gen_content.py notes  <dir>   # session 1 repo (catalogue-notes)
    python3 -I gen_content.py guides <dir>  # session 2 repo (catalogue-guides)

All text is invented, plain prose or plain code: no JSON, no diffs, no
personal data. Sizes are tuned to the recording scripts:

notes:  NOTES.txt ~25 KB (one `cat` result >= 16 KiB), src/inventory.py ~9 KB,
        a few small files, 4 TODO markers.
guides: docs/guide-1..5.txt of ~2.4, 3.8, 5.5, 7.2, 9.0 KB, docs/motd.txt ~350 B,
        paste-opener.txt of ~25,000 chars (the session 2 opening message).
"""
import os
import sys

WORDS = ("shelf catalogue title edition patron loan hold return branch supplier order shipment "
         "receipt stocktake barcode label reading program event room booking budget invoice fund "
         "archive volume series subject author reviewer schedule policy renewal fine notice "
         "service desk counter trolley sorting cart aisle bay range tag record update audit "
         "report summary quarter season display exhibit donation sponsor volunteer workshop").split()

def prose(n_chars, seed, title=None):
    """Plain paragraphs of pseudo-prose, exactly n_chars long (newline-terminated)."""
    out, size, x, para = [], 0, seed * 7919 + 13, 0
    if title:
        out.append(title + "\n" + "=" * len(title) + "\n\n")
        size = len(out[0])
    while size < n_chars:
        sentences = []
        for _ in range(3 + (x % 3)):
            ln = 8 + (x % 9)
            ws = []
            for _ in range(ln):
                x = (x * 1103515245 + 12345) & 0x7FFFFFFF
                ws.append(WORDS[(x >> 8) % len(WORDS)])
            sentences.append(" ".join(ws).capitalize() + ".")
            x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        para += 1
        chunk = "%d. " % para + " ".join(sentences) + "\n\n"
        out.append(chunk)
        size += len(chunk)
    text = "".join(out)
    text = text[:n_chars - 1].rstrip() 
    return text.ljust(n_chars - 1) .rstrip() + "\n" if len(text) < n_chars - 1 else text + "\n"

def inventory_py(n_chars):
    parts = ['"""Toy inventory helpers for the catalogue-notes sample project."""\n\n']
    i = 0
    while sum(map(len, parts)) < n_chars:
        i += 1
        todo = "    # TODO: handle the case where shelf %d is empty\n" % i if i % 6 == 0 else ""
        parts.append(
            "def shelf_count_%d(items, floor=%d):\n"
            '    """Count the items on shelf %d at or above floor %d."""\n'
            "%s"
            "    total = 0\n"
            "    for item in items:\n"
            "        if item.get('shelf') == %d and item.get('floor', 0) >= floor:\n"
            "            total += item.get('copies', 1)\n"
            "    return total\n\n\n" % (i, i % 4, i, i % 4, todo, i))
    return "".join(parts)

def write(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as fh:
        fh.write(text)

def notes(d):
    write(d + "/README.md", "# catalogue-notes\n\nSmall sample project used to practice reading a codebase. "
          "It holds a toy inventory module and a long running notes file. MIT licensed.\n")
    write(d + "/LICENSE", "MIT License\n\nCopyright (c) 2025 Sample Project Authors\n\n"
          "Permission is hereby granted, free of charge, to any person obtaining a copy of this software "
          "to deal in the software without restriction.\n")
    write(d + "/NOTES.txt", prose(25000, 1, "Catalogue working notes"))
    write(d + "/src/inventory.py", inventory_py(9000))
    write(d + "/src/__init__.py", "")
    write(d + "/docs/todo.txt", "Open items\n\n- label the new shelves\n- TODO: review the loan policy wording\n- plan the spring reading program\n")
    write(d + "/.gitignore", "__pycache__/\n")

def guides(d):
    write(d + "/README.md", "# catalogue-guides\n\nA set of short plain-text guides for a sample library. MIT licensed.\n")
    write(d + "/LICENSE", "MIT License\n\nCopyright (c) 2025 Sample Project Authors\n")
    for n, size in enumerate([2400, 3800, 5500, 7200, 9000], 1):
        write(d + "/docs/guide-%d.txt" % n, prose(size, 10 + n, "Guide %d" % n))
    write(d + "/docs/motd.txt", prose(350, 99))
    write(d + "/paste-opener.txt", prose(25000, 77, "Shared reference text"))

if __name__ == "__main__":
    kind, target = sys.argv[1], sys.argv[2]
    {"notes": notes, "guides": guides}[kind](target)
