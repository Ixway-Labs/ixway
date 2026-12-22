import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from ci_contract import check_signoffs


class DcoTests(unittest.TestCase):
    def test_only_signoffs_in_the_pr_commit_trailers_count(self):
        with tempfile.TemporaryDirectory() as directory:
            def git(*args):
                return subprocess.check_output(["git", "-C", directory, *args], text=True).strip()

            git("init", "-q")
            git("config", "user.name", "Ixway Tester")
            git("config", "user.email", "tester@example.org")
            git("config", "commit.gpgsign", "false")
            git("commit", "--allow-empty", "-qm", "Existing unsigned base")
            base = git("rev-parse", "HEAD")
            git("commit", "--allow-empty", "-qsm", "Signed contribution")
            git("commit", "--allow-empty", "-qm", "Signed dependency update", "--author",
                "dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>",
                "-m", "Signed-off-by: dependabot[bot] <support@github.com>")
            signed = git("rev-parse", "HEAD")
            git("commit", "--allow-empty", "-qm", "Quoted trailer",
                "-m", "Signed-off-by: Ixway Tester <tester@example.org>", "-m", "More prose.")
            quoted = git("rev-parse", "--short", "HEAD")
            git("commit", "--allow-empty", "-qm", "Wrong signer",
                "-m", "Signed-off-by: Someone Else <someone@example.org>")
            wrong = git("rev-parse", "--short", "HEAD")
            with patch.dict(os.environ, GIT_DIR=directory + "/.git"):
                check_signoffs(base, signed)
                with self.assertRaises(ValueError) as failure:
                    check_signoffs(base, "HEAD")
                self.assertIn(quoted, str(failure.exception))
                self.assertIn(wrong, str(failure.exception))
