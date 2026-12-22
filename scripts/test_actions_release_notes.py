"""The GitHub Release notes record a promoted release's exact bytes and how to recover."""
from contextlib import chdir
from pathlib import Path
import subprocess
import tempfile
import unittest

import release_notes

REPOSITORY = "Example-Org/ixway"
CHANGELOG = """# Changelog

## Unreleased

- **Not yet released:** stays out of the notes.

## 2099.12.2

[All changes on GitHub](https://github.com/Example-Org/ixway/compare/abc...v2099.12.2)

- **Upgrade: set a cookie:** see [Clustering](docs/deployment.md#clustering),
  [the API](https://example.invalid/api), [above](#unreleased) and
  [Releasing](docs/releasing.md "How releases work").

## 2099.12.1

- **Earlier:** also stays out.
"""


def digest(char):
    return "sha256:" + char * 64


class ReleaseNotesTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.enterContext(chdir(tmp.name))
        self.git("init", "--quiet")
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "release@example.invalid")
        Path("CHANGELOG.md").write_text(CHANGELOG)
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "release")
        self.sha = self.git("rev-parse", "HEAD")
        self.index = {
            "annotations": {"org.ixway.sdk.digest": digest("b")},
            "manifests": [
                {"digest": digest("1"), "platform": {"os": "linux", "architecture": "amd64"}},
                {"digest": digest("2"), "platform": {"os": "linux", "architecture": "arm64"}},
                {"digest": digest("3"), "platform": {"os": "unknown", "architecture": "unknown"},
                 "annotations": {"vnd.docker.reference.type": "attestation-manifest",
                                 "vnd.docker.reference.digest": digest("1")}},
            ],
        }

    def git(self, *args):
        return subprocess.check_output(["git", *args], text=True).strip()

    def tag(self, name, image=None):
        trailers = ["--trailer", f"Image-Digest: {image}"] if image else []
        self.git("tag", "--annotate", name, "--message", name, *trailers)

    def render(self, version="2099.12.2", prior=None, **changes):
        index = {**self.index, **changes}
        return release_notes.notes(REPOSITORY, version, self.sha, digest("a"), digest("b"), index, prior)

    def test_notes_record_the_section_digests_verification_and_rollback(self):
        text = self.render(prior=("2099.12.1", digest("9")))
        self.assertIn("**Upgrade: set a cookie:**", text)
        self.assertNotIn("Not yet released", text)
        self.assertNotIn("Earlier", text)
        self.assertIn("[Clustering](https://github.com/Example-Org/ixway/blob/v2099.12.2/docs/deployment.md#clustering)",
                      text)
        self.assertIn("[the API](https://example.invalid/api)", text)
        self.assertIn("[above](#unreleased)", text)
        self.assertIn('[Releasing](https://github.com/Example-Org/ixway/blob/v2099.12.2/docs/releasing.md '
                      '"How releases work")', text)
        for row in (f"| `ghcr.io/example-org/ixway:2099.12.2` (index) | `{digest('a')}` |",
                    f"| linux/amd64 | `{digest('1')}` |", f"| linux/arm64 | `{digest('2')}` |",
                    f"| `ghcr.io/example-org/ixway:sdk-2099.12.2` (SDK bundle) | `{digest('b')}` |"):
            self.assertIn(row, text)
        self.assertNotIn(digest("3"), text, "attestation manifests are not runtime platforms")
        self.assertIn("--certificate-identity https://github.com/Example-Org/ixway/.github/workflows/promote.yml"
                      "@refs/heads/main", text)
        self.assertIn(f"-a kind=release -a version=2099.12.2 -a source={self.sha}", text)
        self.assertIn(f"IXWAY_IMAGE_REF=ghcr.io/example-org/ixway@{digest('9')}", text)
        self.assertIn("return to 2099.12.1", text)

    def test_the_first_release_says_there_is_nothing_to_roll_back_to(self):
        self.assertIn("2099.12.2 is the first release", self.render())

    def test_previous_release_skips_candidates_newer_releases_and_legacy_tags(self):
        self.assertIsNone(release_notes.previous("2099.12.2"))
        self.tag("v2026.37.0")
        self.tag("v2099.11.4", digest("4"))
        self.tag("v2099.12.1-rc.1", digest("5"))
        self.tag("v2099.12.1", digest("6"))
        self.tag("v2099.12.3", digest("7"))
        self.assertEqual(release_notes.previous("2099.12.2"), ("2099.12.1", digest("6")))
        self.assertEqual(release_notes.previous("2099.12.1"), ("2099.11.4", digest("4")))

    def test_previous_release_must_carry_its_digest(self):
        self.tag("v2099.12.1")
        with self.assertRaisesRegex(ValueError, "Image-Digest"):
            release_notes.previous("2099.12.2")

    def test_refuse_an_index_that_does_not_match_the_release(self):
        cases = {
            "another SDK": {"annotations": {"org.ixway.sdk.digest": digest("c")}},
            "one platform": {"manifests": self.index["manifests"][:1]},
        }
        for name, changes in cases.items():
            with self.subTest(name), self.assertRaises(ValueError):
                self.render(**changes)
        for version in ("2099.12.9", "2099.12.2-rc.1", "2099.13.1"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                self.render(version=version)


if __name__ == "__main__":
    unittest.main()
