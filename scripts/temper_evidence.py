"""Export only history appended by this CI job, before Temper prunes its cache.

Byte offsets retain suite summaries and incomplete failure output without relying
on wall clocks, JSON schema details, or the GitHub run ID (shared by retries).
The restored prefix must still match: a rewritten history is not a valid delta.
"""

import argparse
import hashlib
import json
from pathlib import Path
import shutil


def histories(directory):
    return sorted(Path(directory).glob("history-*.jsonl"))


def baseline(history, destination):
    files = {}
    for path in histories(history):
        content = path.read_bytes()
        files[path.name] = {
            "bytes": len(content),
            "sha256": hashlib.sha256(content).hexdigest(),
        }
    Path(destination).write_text(json.dumps(files), encoding="utf-8")


def appended_history(history, source):
    files = json.loads(Path(source).read_text(encoding="utf-8"))
    paths = {path.name: path for path in histories(history)}
    if files.keys() - paths.keys():
        raise ValueError("Restored history disappeared before evidence export")

    # Validate every prefix before publishing any export. Never include inherited
    # records as if they were fresh when a file was truncated or replaced.
    deltas = {}
    for name, path in paths.items():
        content = path.read_bytes()
        previous = files.get(name)
        offset = previous["bytes"] if previous else 0
        if previous and hashlib.sha256(content[:offset]).hexdigest() != previous["sha256"]:
            raise ValueError("Restored history changed before evidence export")
        if content[offset:]:
            deltas[name] = content[offset:]

    return deltas


def export(history, source, destination, stress=None):
    output = Path(destination)
    output.mkdir(parents=True, exist_ok=False)
    if stress and Path(stress).is_dir():
        shutil.copytree(stress, output / "stress")
    try:
        deltas = appended_history(history, source)
    except (OSError, ValueError) as error:
        (output / "recording.json").write_text(
            json.dumps({"recording_error": type(error).__name__}) + "\n", encoding="utf-8"
        )
        raise
    for name, content in deltas.items():
        (output / name).write_bytes(content)
    (output / "recording.json").write_text(
        json.dumps({"files": len(deltas), "bytes": sum(map(len, deltas.values()))}) + "\n",
        encoding="utf-8",
    )
    if not deltas:
        raise ValueError("Temper recorded no fresh test history in this job")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=["baseline", "export"])
    parser.add_argument("--history", required=True)
    parser.add_argument("--baseline", required=True)
    parser.add_argument("--output")
    parser.add_argument("--stress")
    args = parser.parse_args()
    if args.phase == "baseline":
        baseline(args.history, args.baseline)
    else:
        if not args.output:
            parser.error("export requires --output")
        export(args.history, args.baseline, args.output, args.stress)


if __name__ == "__main__":
    main()
