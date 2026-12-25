"""Run the Prepare release PR script against real Git refs and a stub GitHub CLI."""
from contextlib import chdir
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import prepare_release as source

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ("scripts/prepare_release.py", "scripts/prepare-release-pr.sh")
# Report the remote release branch as merged so the script stops after one poll.
GH = """#!/bin/sh
case "$1 $2" in
  "pr list") echo 7 ;;
  "pr view") printf '{"headRefOid":"%s","mergeStateStatus":"CLEAN","state":"MERGED"}' \\
    "$(git ls-remote origin 'refs/heads/release/*' | cut -f1)" ;;
  *) exit 64 ;;
esac
"""
JQ = f"""#!{sys.executable}
import json, sys
print(json.load(sys.stdin)[sys.argv[-1].lstrip(".")])
"""


class PrepareReleasePrTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.enterContext(chdir(self.root))
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        tools = {"gh": GH} | ({} if shutil.which("jq") else {"jq": JQ})
        for name, body in tools.items():
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.env = os.environ | {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
        self.git("init", "--quiet", "--bare", "--initial-branch=main", "origin.git")
        self.git("init", "--quiet", "--initial-branch=main", "main")
        self.git("remote", "add", "origin", "../origin.git", cwd="main")
        for name in ("mix.exs", "CHANGELOG.md", *source.LOCAL_DEFAULTS, *SCRIPTS):
            path = self.root / "main" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, path)
        self.land("source")
        # Before the first release, changelog comparisons start from the last legacy nightly tag.
        self.git("tag", "--annotate", "--message", "nightly", "v2000.1.0-nightly.1", cwd="main")
        # The copied source may be prepared but not released yet. Here it counts as released.
        with chdir("main"):
            if source.RELEASE.fullmatch(source.checked_in()):
                self.git("tag", "--annotate", "--message", "current", "v" + source.checked_in())
        self.git("push", "--quiet", "origin", "--tags", cwd="main")
        self.runs = 0

    def git(self, *args, cwd=None):
        return subprocess.check_output(["git", "-c", "user.name=Release Test",
                                        "-c", "user.email=release@example.invalid", *args],
                                       cwd=cwd, text=True).strip()

    def land(self, message, files=()):
        for name in files:
            (self.root / "main" / name).write_text(message + "\n")
        self.git("add", ".", cwd="main")
        self.git("commit", "--quiet", "--signoff", "-m", message, cwd="main")
        self.git("push", "--quiet", "origin", "HEAD:main", cwd="main")

    def prepare(self):
        """Run the script from a fresh checkout of main, as the workflow does."""
        self.runs += 1
        checkout = f"run{self.runs}"
        self.git("clone", "--quiet", "origin.git", checkout)
        result = subprocess.run(["bash", "scripts/prepare-release-pr.sh"], cwd=checkout, env=self.env,
                                capture_output=True, text=True)
        return checkout, result

    def release_branch(self):
        refs = self.git("ls-remote", "origin.git", "refs/heads/release/*").splitlines()
        self.assertEqual(len(refs), 1, refs)
        sha, ref = refs[0].split("\t")
        return sha, ref

    def assert_succeeded(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rerun_resumes_the_branch_after_main_moves(self):
        _, first = self.prepare()
        self.assert_succeeded(first)
        original, ref = self.release_branch()
        version = ref.removeprefix("refs/heads/release/version-")
        self.assertTrue(source.RELEASE.fullmatch(version), ref)

        self.land("unrelated", files=("NOTES.md",))
        _, rerun = self.prepare()
        self.assert_succeeded(rerun)
        resumed, _ = self.release_branch()
        main = self.git("rev-parse", "HEAD", cwd="main")
        self.assertNotEqual(resumed, original)
        for ancestor in (original, main):
            self.git("merge-base", "--is-ancestor", ancestor, resumed, cwd="origin.git")
        self.assertIn(f'@source_version "{version}"', self.git("show", f"{resumed}:mix.exs", cwd="origin.git"))
        self.assertEqual(self.git("show", f"{resumed}:NOTES.md", cwd="origin.git"), "unrelated")
        self.assertIn("Signed-off-by:", self.git("log", "-1", "--format=%B", resumed, cwd="origin.git"))

    def test_rerun_on_unchanged_main_leaves_the_branch_alone(self):
        self.assert_succeeded(self.prepare()[1])
        original, _ = self.release_branch()
        self.assert_succeeded(self.prepare()[1])
        self.assertEqual(self.release_branch()[0], original)

    def test_rerun_refuses_a_branch_carrying_other_edits(self):
        checkout, first = self.prepare()
        self.assert_succeeded(first)
        _, ref = self.release_branch()
        (self.root / checkout / "README.md").write_text("not a release change\n")
        self.git("add", "README.md", cwd=checkout)
        self.git("commit", "--quiet", "--signoff", "-m", "extra", cwd=checkout)
        self.git("push", "--quiet", "origin", f"HEAD:{ref}", cwd=checkout)
        tampered, _ = self.release_branch()

        self.land("unrelated", files=("NOTES.md",))
        _, rerun = self.prepare()
        self.assertNotEqual(rerun.returncode, 0)
        self.assertIn("README.md", rerun.stdout)
        self.assertEqual(self.release_branch()[0], tampered)


if __name__ == "__main__":
    unittest.main()
