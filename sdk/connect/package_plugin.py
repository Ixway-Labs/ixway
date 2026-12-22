"""Package only the reviewed plugin files, including compatibility manifests."""

import argparse
import json
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
ENTRIES = (
    "plugin.json",
    ".claude-plugin/plugin.json",
    ".codex-plugin/plugin.json",
    "skills/ixway/SKILL.md",
)


def validate():
    plugin = ROOT / "plugins/ixway"
    primary = json.loads((plugin / "plugin.json").read_text())
    for name in ENTRIES:
        path = plugin / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Missing or symlinked package member: {name}")
        if name.endswith("plugin.json"):
            other = json.loads(path.read_text())
            for field in ("name", "version", "description", "author"):
                if other[field] != primary[field]:
                    raise ValueError(f"Manifest {field} mismatch: {name}")
    if len(primary["extensions"]["com.openai"]["interface"]["shortDescription"]) > 30:
        raise ValueError("Plugin subtitle exceeds 30 characters")
    if (plugin / "skills/ixway/SKILL.md").read_bytes() != (
        ROOT / "ixway_connect/SKILL.md"
    ).read_bytes():
        raise ValueError("Plugin skill differs from the CLI's canonical skill")
    return plugin


def package(destination):
    plugin = validate()
    destination = Path(destination).resolve()
    if destination.is_relative_to(plugin):
        raise ValueError("Write the archive outside the plugin directory")
    with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name in ("LICENSE", "NOTICE"):
            archive.write(ROOT / name, "ixway/" + name)
        for entry in ENTRIES:
            archive.write(plugin / entry, "ixway/" + entry)
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    print(package(args.destination))
