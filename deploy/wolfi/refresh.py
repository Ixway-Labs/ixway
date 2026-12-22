"""Resolve a reviewed OTP major and regenerate its exact native APK closures."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

RECIPE = Path(__file__).resolve().parent
ROOT = RECIPE.parents[1]


def lock(directory, name):
    subprocess.run(["apko", "lock", name + ".yaml", "--output", name + ".lock.json"],
                   cwd=directory, check=True)


def refresh():
    versions = (ROOT / ".tool-versions").read_text()
    current = re.search(r"^erlang ([0-9.]+)$", versions, re.MULTILINE).group(1)
    major = current.split(".")[0]
    with tempfile.TemporaryDirectory() as temporary:
        staged = Path(temporary)
        for filename in ("runtime.yaml", "builder.yaml", "wolfi-signing.rsa.pub"):
            shutil.copyfile(RECIPE / filename, staged / filename)
        recipe = (staged / "runtime.yaml").read_text()
        pattern = rf"(?m)^(    - erlang-{major})=[0-9.]+-r[0-9]+$"
        unlocked, count = re.subn(pattern, r"\1", recipe)
        if count != 1:
            raise ValueError("Expected a single pinned OTP runtime")
        (staged / "runtime.yaml").write_text(unlocked)
        lock(staged, "runtime")
        packages = json.loads((staged / "runtime.lock.json").read_bytes())["contents"]["packages"]
        otp, = {p["version"] for p in packages if p["name"] == "erlang-" + major}
        patch = otp.split("-r")[0]
        if tuple(map(int, patch.split("."))) < tuple(map(int, current.split("."))):
            raise ValueError("Wolfi refresh would downgrade OTP")
        (staged / "runtime.yaml").write_text(re.sub(pattern, r"\1=" + otp, recipe))
        builder = (staged / "builder.yaml").read_text()
        pinned, count = re.subn(rf"(?m)^(    - erlang-{major}-dev)=[0-9.]+-r[0-9]+$", r"\1=" + otp, builder)
        if count != 1:
            raise ValueError("Expected a single pinned OTP development package")
        (staged / "builder.yaml").write_text(pinned)
        for stage in ("runtime", "builder"):
            lock(staged, stage)
        from build import check_locks
        check_locks(*(json.loads((staged / (stage + ".lock.json")).read_bytes())
                      for stage in ("builder", "runtime")), patch)
        for stage in ("runtime", "builder"):
            for suffix in (".yaml", ".lock.json"):
                shutil.copyfile(staged / (stage + suffix), RECIPE / (stage + suffix))
        (ROOT / ".tool-versions").write_text(versions.replace("erlang " + current + "\n", "erlang " + patch + "\n"))


if __name__ == "__main__":
    refresh()
