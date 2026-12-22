"""Exercise image export and scan ordering without a Docker daemon."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
DAEMON = "ixway-qualification-daemon-1797847200-441"
# Run the real shell script with stand-ins for the builder, daemon and scanner.
STUBS = r"""
git() { echo commit; }
bash() { :; }
python3() { if [[ "$1" == */verify_index.py ]]; then echo verified; fi; }
docker() {
  case "$*" in
    *Descriptor.Digest*) printf 'sha256:%064d\n' 1 ;;
    *image.revision*) echo commit ;;
    *image.version*) echo version ;;
    "image save "*) echo candidate > "$4" ;;
    *) echo "$*" ;;
  esac
}
grype() {
  test "$(cat "${1#oci-archive:}")" = candidate
  echo "scan $*"
}
source "$0"
"""


class ImageExportTest(unittest.TestCase):
    def build(self, archive, daemon):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "saved.tar"
            env = {"DOCKER_HOST": "unix:///stub.sock",
                   "IXWAY_PARENT_DOCKER_HOST": "unix:///parent.sock", "IXWAY_QUALIFICATION_DAEMON": daemon,
                   "IXWAY_BUILD_VERSION": "version", "CONTAINER_EVIDENCE_DIR": tmp}
            if archive:
                env["CONTAINER_OCI_ARCHIVE"] = str(output)
            log = subprocess.check_output(["bash", "-c", STUBS, ROOT / "scripts/build-container.sh", "ixway:test"],
                                          env=env, text=True)
            if archive:
                self.assertEqual(output.read_text(), "candidate\n")
            self.assertIn("--fail-on high", log)
            *before, scan = log.splitlines()
            self.assertTrue(scan.startswith("scan oci-archive:"))
            return before

    def test_private_export_reclaims_only_the_disposable_build_cache_before_the_scan(self):
        self.assertEqual(self.build(True, DAEMON), [
            "verified",
            f"--host unix:///parent.sock exec {DAEMON} docker --host unix:///var/run/docker.sock "
            "builder prune --all --force",
        ])

    def test_release_and_local_builds_leave_daemon_caches_untouched(self):
        for archive, daemon in [(False, DAEMON), (True, ""), (True, "other-daemon")]:
            with self.subTest(archive=archive, daemon=daemon):
                self.assertEqual(self.build(archive, daemon), ["verified"])
