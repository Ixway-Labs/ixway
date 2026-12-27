"""Exercise the hosted-runner cleanup and qualification disk reports without deleting anything."""
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_actions_trust_boundary import WORKFLOWS, Yaml

ROOT = Path(__file__).resolve().parents[1]
CLEANUP = "bash scripts/free-hosted-runner-disk.sh"
HOSTED = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted", "SYSTEM": "Linux", "MACHINE": "x86_64"}
# Functions replace every command the script runs, and PATH is empty, so a
# broken guard still cannot reach a real rm.
STUBS = r"""
uname() { case "$1" in -s) echo "$SYSTEM" ;; -m) echo "$MACHINE" ;; esac; }
df() { echo "df $*"; return 1; }
sudo() { echo "sudo $*"; }
docker() { echo "docker $*"; }
for tool in python3 jq git gh curl; do
  if [[ "$tool" != "${MISSING:-}" ]]; then eval "$tool() { :; }"; fi
done
source "$0"
"""
# A build that fails still has to report the space it left.
QUALIFY = r"""
bash() { echo "build $2"; return "$BUILD"; }
cat() { echo digest; }
df() { echo "df $*"; return 1; }
docker() { echo "docker ${*: -1}"; }
source "$0"
"""


class RunnerDiskTest(unittest.TestCase):
    def cleanup(self, **env):
        with tempfile.TemporaryDirectory() as empty:
            return subprocess.run(["/bin/bash", "-c", STUBS, ROOT / "scripts/free-hosted-runner-disk.sh"],
                                  env={**HOSTED, **env, "PATH": empty}, text=True, capture_output=True)

    def test_a_hosted_amd64_runner_loses_only_the_listed_toolchains(self):
        result = self.cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            "df -h /",
            "sudo rm -rf -- /usr/local/lib/android /usr/local/.ghcup /usr/share/dotnet /usr/share/swift",
            "df -h /",
            "docker buildx version",
        ])

    def test_every_other_machine_is_left_alone(self):
        for env in ({"RUNNER_ENVIRONMENT": "self-hosted"}, {"RUNNER_ENVIRONMENT": ""}, {"GITHUB_ACTIONS": ""},
                    {"SYSTEM": "Darwin"}, {"MACHINE": "aarch64"}):
            with self.subTest(env=env):
                result = self.cleanup(**env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "Not a GitHub-hosted amd64 runner; nothing removed\n")

    def test_a_missing_tool_fails_before_the_build(self):
        result = self.cleanup(MISSING="jq")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing jq", result.stderr)

    def test_both_image_jobs_clean_up_before_the_daemon_starts(self):
        for workflow, job in (("wolfi-platform.yml", "build"), ("release-scan.yml", "scan")):
            with self.subTest(workflow=workflow):
                steps = Yaml.load(WORKFLOWS / workflow)["jobs"][job]["steps"]
                runs = [step.get("run", "") for step in steps]
                cleanup = runs.index(CLEANUP)
                self.assertEqual(steps[cleanup]["if"],
                                 "runner.environment == 'github-hosted' && runner.arch == 'X64'")
                self.assertLess(cleanup, runs.index('bash scripts/start-container-daemon.sh "$GITHUB_ENV"'))

    def test_qualification_reports_free_space_before_and_after_even_when_it_fails(self):
        for build in ("0", "7"):
            with self.subTest(build=build):
                env = {"BUILD": build, "IXWAY_PARENT_DOCKER_HOST": "unix:///parent.sock",
                       "IXWAY_QUALIFICATION_DAEMON": "daemon", "GITHUB_WORKSPACE": "/work", "GITHUB_SHA": "commit"}
                result = subprocess.run(["/bin/bash", "-c", QUALIFY, ROOT / "scripts/qualify-native-release.sh",
                                         "ixway:test"], env=env, text=True, capture_output=True)
                self.assertEqual(result.returncode, int(build), result.stderr)
                log = result.stdout.splitlines()
                self.assertEqual(log[:3], ["Free space before the build", "df -h . /tmp", "build ixway:test"])
                self.assertEqual(log[-2:], ["Free space at the end of qualification", "df -h . /tmp"])
                self.assertEqual("docker tmp/campaign-sanity" in log, build == "0")


if __name__ == "__main__":
    unittest.main()
