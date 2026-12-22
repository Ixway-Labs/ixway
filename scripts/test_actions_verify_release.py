"""Verify published releases against an in-memory registry, Git remote, Cosign and Docker."""
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import verify_release as verifier

VERSION = "2026.12.1"
COMMIT = "1f" * 20
TAG_OBJECT = "a7" * 20
OTHER = "sha256:" + "e" * 64
TITLE = "org.opencontainers.image.title"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def ok(stdout=b""):
    return 0, stdout if isinstance(stdout, bytes) else stdout.encode(), ""


def split(reference):
    """Name, tag and digest of an OCI reference (no registry ports in these tests)."""
    if "@" in reference:
        name, digest = reference.split("@")
        return name, None, digest
    name, _, tag = reference.rpartition(":") if ":" in reference.rsplit("/", 1)[1] else (reference, "", None)
    return name, tag, None


class World:
    """A public GHCR package, its private neighbours, a public Git remote, Cosign and Docker."""

    def __init__(self, repository="Ixway-Labs/ixway"):
        self.repository = repository
        self.image = "ghcr.io/" + repository.lower()
        owner = repository.lower().split("/")[0]
        self.blobs = {}
        self.tags = {self.image: {},
                     self.image + "-candidates": {VERSION + "-rc.1": OTHER},
                     f"ghcr.io/{owner}/ixway-archive": {"2026.50.0-nightly.4": OTHER}}
        self.anonymous = {self.image}
        self.git_refs = {f"refs/tags/v{VERSION}": TAG_OBJECT, f"refs/tags/v{VERSION}^{{}}": COMMIT}
        self.signed = {"identity": f"https://github.com/{repository}/.github/workflows/promote.yml@refs/heads/main",
                       "annotations": {"kind=release", "version=" + VERSION, "source=" + COMMIT}}
        self.native = "linux/arm64"
        self.shipped_version = VERSION
        self.calls = []
        self.docker_configs = []
        self.local_images = {}
        self.cosign_verify = None

    # Content

    def put(self, data):
        digest = "sha256:" + sha256(data)
        self.blobs[digest] = data
        return {"digest": digest, "size": len(data)}

    def put_json(self, document, media_type):
        return dict(self.put(json.dumps(document, sort_keys=True).encode()), mediaType=media_type)

    def statement(self, predicate_type, subject, predicate):
        layer = self.put_json({"_type": "https://in-toto.io/Statement/v1", "predicateType": predicate_type,
                               "subject": [{"name": self.image, "digest": {"sha256": subject}}],
                               "predicate": predicate}, "application/vnd.in-toto+json")
        return dict(layer, annotations={verifier.PREDICATE_TYPE: predicate_type})

    def sdk_files(self):
        packages = {"ixway_client.tar": b"elixir client", "ixway-2026.12.1-py3-none-any.whl": b"python client",
                    "ixway-client-2026.12.1.tgz": b"typescript client", "ixway-plugin.zip": b"plugin"}
        sums = "".join(f"{sha256(data)}  {name}\n" for name, data in packages.items())
        return {**packages, "SHA256SUMS": sums.encode()}

    def publish(self, architectures=verifier.ARCHITECTURES, extra=(), provenance_subject=None,
                labels=None, sdk_files=None):
        images, attestations = [], []
        self.statements = {}
        for arch in architectures:
            config = self.put_json({"architecture": arch, "os": "linux", "config": {"Labels": {
                "org.opencontainers.image.source": "https://github.com/" + self.repository,
                "org.opencontainers.image.version": VERSION,
                "org.opencontainers.image.revision": COMMIT, **(labels or {})}}},
                "application/vnd.oci.image.config.v1+json")
            layer = dict(self.put(b"filesystem " + arch.encode()), mediaType="application/vnd.oci.image.layer.v1.tar")
            image = self.put_json({"schemaVersion": 2, "mediaType": verifier.OCI_MANIFEST, "config": config,
                                   "layers": [layer]}, verifier.OCI_MANIFEST)
            subject = image["digest"].split(":")[1]
            sbom = self.statement(verifier.SBOM, subject, {"spdxVersion": "SPDX-2.3", "packages": [{"name": "erts"}]})
            provenance = self.statement(verifier.PROVENANCE, provenance_subject or subject,
                                        {"buildDefinition": {"resolvedDependencies": [{"uri": "pkg:docker/wolfi"}]}})
            self.statements[arch] = {"sbom": sbom["digest"], "provenance": provenance["digest"]}
            attestation = self.put_json({"schemaVersion": 2, "mediaType": verifier.OCI_MANIFEST,
                                         "config": self.put_json({}, "application/vnd.oci.image.config.v1+json"),
                                         "layers": [sbom, provenance]}, verifier.OCI_MANIFEST)
            images.append(dict(image, platform={"architecture": arch, "os": "linux"}))
            attestations.append(dict(attestation, platform=verifier.ATTESTATION_PLATFORM, annotations={
                "vnd.docker.reference.digest": image["digest"],
                "vnd.docker.reference.type": "attestation-manifest"}))
        self.platforms = {d["platform"]["architecture"]: d["digest"] for d in images}
        self.attestations = {arch: d["digest"] for arch, d in zip(architectures, attestations)}
        self.sdk = self.put_sdk(sdk_files or self.sdk_files())
        self.index = self.put_json({"schemaVersion": 2, "mediaType": verifier.OCI_INDEX,
                                    "manifests": images + attestations + list(extra),
                                    "annotations": {verifier.SDK_ANNOTATION: self.sdk}},
                                   verifier.OCI_INDEX)["digest"]
        signature = "sha256-" + self.index.split(":")[1]
        self.tags[self.image].update({"2026.11.1": OTHER, "sdk-2026.11.1": OTHER, VERSION: self.index,
                                      "sdk-" + VERSION: self.sdk, "latest": self.index,
                                      signature: OTHER, signature + ".sig": OTHER})

    def put_sdk(self, files):
        layers = [dict(self.put(data), mediaType="application/octet-stream", annotations={TITLE: name})
                  for name, data in files.items()]
        return self.put_json({"schemaVersion": 2, "mediaType": verifier.OCI_MANIFEST,
                              "artifactType": "application/vnd.ixway.sdks.v1",
                              "config": self.put_json({}, "application/vnd.oci.empty.v1+json"),
                              "layers": layers}, verifier.OCI_MANIFEST)["digest"]

    # Child processes

    def run(self, *args, env, cwd):
        self.calls.append((args, env, cwd))
        # The scratch configuration is gone once verification ends, so read it now.
        self.docker_configs.append(json.loads(Path(env["DOCKER_CONFIG"], "config.json").read_text()))
        tool, *rest = args
        return {"git": self.git, "oras": self.oras, "cosign": self.cosign, "docker": self.docker}[tool](rest)

    def git(self, args):
        match args:
            case ["--version"]:
                return ok("git version 2.47.1\n")
            case ["-c", "credential.helper=", "ls-remote", url, ref, peeled]:
                if url != f"https://github.com/{self.repository}.git":
                    return 128, b"", "fatal: repository not found"
                return ok("".join(f"{sha}\t{name}\n" for name, sha in self.git_refs.items() if name in (ref, peeled)))
        raise AssertionError(args)

    def oras(self, args):
        if args == ["version"]:
            return ok("Version:        1.2.2\nGo version:     go1.23.4\n")
        if "--registry-config" not in args:
            raise AssertionError(f"oras without --registry-config: {args}")
        position = args.index("--registry-config")
        if json.loads(Path(args[position + 1]).read_text()) != {}:
            raise AssertionError("oras registry configuration is not empty")
        *command, reference = args[:position] + args[position + 2:]
        name, tag, digest = split(reference)
        if name not in self.anonymous:
            return 1, b"", f"Error: failed to list tags: GET https://{name}: unauthorized\nUsage: oras"
        match command:
            case ["resolve"]:
                if tag not in self.tags[name]:
                    return 1, b"", f"Error: {reference}: not found"
                return ok(self.tags[name][tag] + "\n")
            case ["manifest", "fetch"] | ["blob", "fetch", "--output", "-"]:
                return ok(self.blobs[digest])
            case ["pull", "--output", directory]:
                for layer in json.loads(self.blobs[digest])["layers"]:
                    path = Path(directory) / layer["annotations"][TITLE]
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(self.blobs[layer["digest"]])
                return ok()
            case ["repo", "tags"]:
                return ok("".join(tag + "\n" for tag in self.tags[name]))
        raise AssertionError(args)

    def cosign(self, args):
        if args == ["version"]:
            return ok("  ______   ______\ncosign: A tool for Container Signing\n\nGitVersion:    v2.4.1\n")
        self.cosign_verify = args
        *flags, reference = args[1:]
        value = dict(zip(flags[::2], flags[1::2]))
        annotations = {flags[i + 1] for i in range(0, len(flags), 2) if flags[i] == "-a"}
        if (args[0] == "verify" and reference == f"{self.image}@{self.index}"
                and value.get("--certificate-identity") == self.signed["identity"]
                and value.get("--certificate-oidc-issuer") == verifier.ISSUER
                and annotations <= self.signed["annotations"]):
            return ok(json.dumps([{"critical": {"image": {"docker-manifest-digest": self.index}}}]))
        return 10, b"", "Error: no matching signatures: none of the expected identities matched"

    def docker(self, args):
        match args:
            case ["version", "--format", "{{.Server.Os}}/{{.Server.Arch}}"]:
                return ok(self.native + "\n")
            case ["version", "--format", "{{.Client.Version}}"]:
                return ok("28.1.1\n")
            case ["pull", "--quiet", "--platform", platform, reference]:
                name, tag, digest = split(reference)
                if name not in self.anonymous:
                    return 1, b"", "Error response from daemon: denied"
                index = self.tags[name][tag] if tag else digest
                os_name, arch = platform.split("/")
                if {"os": os_name, "architecture": arch} not in (
                        m.get("platform") for m in json.loads(self.blobs[index])["manifests"]):
                    return 1, b"", f"no matching manifest for {platform} in the manifest list entries"
                self.local_images[reference] = [f"{name}@{index}"]
                return ok(reference + "\n")
            case ["image", "inspect", reference]:
                return ok(json.dumps([{"RepoDigests": self.local_images[reference]}]))
            case ["run", *_options, _reference, "-ec", _script]:
                return ok(self.shipped_version + "\n")
        raise AssertionError(args)

    def commands(self, tool):
        return [args[1:] for args, _env, _cwd in self.calls if args[0] == tool]


class VerifyReleaseTest(unittest.TestCase):
    def setUp(self):
        self.world = World()
        self.world.publish()
        self.enterContext(patch.object(verifier, "run", side_effect=self.world.run))
        self.enterContext(patch.dict(os.environ, {"GH_TOKEN": "secret", "GITHUB_TOKEN": "secret",
                                                  "COSIGN_PASSWORD": "secret", "ORAS_PASSWORD": "secret",
                                                  "GIT_ASKPASS": "/bin/echo", "DOCKER_HOST": "unix:///tmp/docker.sock",
                                                  "DOCKER_CONFIG": "/home/maintainer/.docker"}))
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)

    def verify(self, *args):
        output = io.StringIO()
        with redirect_stdout(output):
            code = verifier.main([VERSION, *args])
        self.output = output.getvalue()
        return code

    def line(self, status, name):
        lines = [line for line in self.output.splitlines() if line.startswith(f"{status} {name}:")]
        self.assertEqual(len(lines), 1, f"no {status} {name} in:\n{self.output}")
        return lines[0]

    def assert_failed(self, name, *fragments):
        line = self.line("FAIL", name)
        for fragment in fragments:
            self.assertIn(fragment, line)
        self.assertIn("FAILED", self.output.splitlines()[-1])

    def test_a_genuine_release_passes_and_records_what_was_verified(self):
        record_path = self.scratch / "release.json"
        self.assertEqual(self.verify("--expect-latest", "--record", str(record_path)), 0, self.output)
        self.assertNotIn("FAIL", self.output)
        record = json.loads(record_path.read_text())
        world = self.world
        self.assertEqual(record["repository"], "Ixway-Labs/ixway")
        self.assertEqual((record["version"], record["tag"], record["commit"]), (VERSION, "v" + VERSION, COMMIT))
        self.assertEqual(record["image"], "ghcr.io/ixway-labs/ixway")
        self.assertEqual(record["index_digest"], world.index)
        self.assertEqual(record["latest_digest"], world.index)
        self.assertEqual(record["platform_digests"], world.platforms)
        for arch in verifier.ARCHITECTURES:
            self.assertEqual(record["attestations"][arch], {"digest": world.attestations[arch],
                                                            "predicate_types": [verifier.PROVENANCE, verifier.SBOM]})
        files = world.sdk_files()
        self.assertEqual(record["sdk"], {"digest": world.sdk, "files": {
            name: sha256(data) for name, data in files.items() if name != "SHA256SUMS"}})
        self.assertEqual(record["signature"]["source"], COMMIT)
        self.assertEqual(record["signature"]["verified_signatures"], 1)
        self.assertEqual([r["anonymous_listing"] for r in record["restricted"]], ["refused", "refused"])
        self.assertEqual([r["image"] for r in record["restricted"]],
                         ["ghcr.io/ixway-labs/ixway-candidates", "ghcr.io/ixway-labs/ixway-archive"])
        self.assertEqual(record["restricted"][0]["detail"], "Error: failed to list tags: GET "
                         "https://ghcr.io/ixway-labs/ixway-candidates: unauthorized")
        self.assertEqual(record["docker"], {"pulled": ["linux/amd64", "linux/arm64"], "file_checks": "linux/arm64"})
        self.assertEqual(record["tools"], {"git": "git version 2.47.1", "oras": "1.2.2",
                                           "cosign": "v2.4.1", "docker": "28.1.1"})
        self.assertTrue(record["passed"])
        self.assertTrue(record["verified_at"].endswith("+00:00"))
        self.assertTrue(all(check["status"] == "PASS" for check in record["checks"]))
        pulls = [args for args in world.commands("docker") if args[0] == "pull"]
        self.assertEqual([(args[3], args[4]) for args in pulls], [
            (platform, reference) for platform in ("linux/amd64", "linux/arm64")
            for reference in (f"{world.image}:{VERSION}", f"{world.image}@{world.index}")])
        runs = [args for args in world.commands("docker") if args[0] == "run"]
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0][runs[0].index("--platform") + 1], "linux/arm64")
        self.assertIn(f"{world.image}@{world.index}", runs[0])

    def test_the_release_tag_must_resolve_to_the_expected_digest(self):
        self.assertEqual(self.verify("--digest", OTHER), 1)
        self.assert_failed("release tag", self.world.index, "expected " + OTHER)
        self.line("PASS", "index structure")

    def test_latest_must_point_at_the_release_when_expected(self):
        self.world.tags[self.world.image]["latest"] = OTHER
        self.assertEqual(self.verify(), 0, "latest is only checked on request")
        self.assertEqual(self.verify("--expect-latest"), 1)
        self.assert_failed("latest tag", "latest resolves to " + OTHER)

    def test_an_index_without_arm64_fails_but_amd64_is_still_checked(self):
        self.world.publish(architectures=("amd64",))
        self.assertEqual(self.verify(), 1)
        self.assert_failed("index structure", "expected one linux/arm64 image, found 0")
        self.line("PASS", "attestations linux/amd64")
        self.line("PASS", "image labels linux/amd64")
        self.line("SKIP", "attestations linux/arm64")
        self.line("FAIL", "docker pull linux/arm64")

    def test_an_unexpected_manifest_in_the_index_fails(self):
        extra = dict(self.world.put_json({"schemaVersion": 2}, verifier.OCI_MANIFEST),
                     platform={"os": "linux", "architecture": "arm", "variant": "v7"})
        self.world.publish(extra=[extra])
        self.assertEqual(self.verify(), 1)
        self.assert_failed("index structure", "unexpected manifests", extra["digest"] + " (linux/arm/v7)")

    def test_provenance_about_another_manifest_fails(self):
        self.world.publish(provenance_subject="0" * 64)
        self.assertEqual(self.verify(), 1)
        self.assert_failed("attestations linux/amd64", verifier.PROVENANCE, "different manifest")
        self.assert_failed("attestations linux/arm64", "different manifest")

    def test_a_blob_that_differs_from_its_digest_fails(self):
        digest = self.world.statements["amd64"]["sbom"]
        self.world.blobs[digest] = self.world.blobs[digest].replace(b"erts", b"evil")
        self.assertEqual(self.verify(), 1)
        self.assert_failed("attestations linux/amd64", f"content fetched for {digest} has digest")
        self.line("PASS", "attestations linux/arm64")

    def test_a_wrong_revision_label_fails(self):
        self.world.publish(labels={"org.opencontainers.image.revision": "2e" * 20})
        self.assertEqual(self.verify(), 1)
        self.assert_failed("image labels linux/amd64", "revision is '" + "2e" * 20, repr(COMMIT))

    def test_an_sdk_file_that_differs_from_its_checksum_fails(self):
        files = self.world.sdk_files()
        files["ixway-plugin.zip"] = b"replaced plugin"
        self.world.publish(sdk_files=files)
        self.assertEqual(self.verify(), 1)
        self.assert_failed("SDK bundle", "ixway-plugin.zip has sha256 " + sha256(b"replaced plugin"))

    def test_an_unlisted_sdk_file_fails(self):
        self.world.publish(sdk_files={**self.world.sdk_files(), "extra.sh": b"#!/bin/sh"})
        self.assertEqual(self.verify(), 1)
        self.assert_failed("SDK bundle", "extra.sh is not listed in SHA256SUMS")

    def test_candidate_and_staging_tags_in_the_public_package_fail(self):
        self.world.tags[self.world.image].update({VERSION + "-rc.1": OTHER, "stage-123-1-amd64": OTHER})
        self.assertEqual(self.verify(), 1)
        self.assert_failed("public package tags", f"{VERSION}-rc.1, stage-123-1-amd64")
        self.line("PASS", "release signature")

    def test_a_restricted_package_anonymous_clients_can_read_fails(self):
        candidates = self.world.image + "-candidates"
        self.world.anonymous.add(candidates)
        self.assertEqual(self.verify(), 1)
        self.assert_failed("restricted " + candidates, "answers anonymous clients: listed 1 tags")
        self.line("PASS", "restricted ghcr.io/ixway-labs/ixway-archive")

    def test_the_signature_pins_promote_on_main_and_the_public_tag_commit(self):
        self.world = World("Example-Org/ixway")
        self.world.publish()
        with patch.object(verifier, "run", side_effect=self.world.run):
            self.assertEqual(self.verify("--repository", "Example-Org/ixway", "--skip-docker"), 0, self.output)
        arguments = self.world.cosign_verify
        self.assertEqual(arguments[0], "verify")
        flag = dict(zip(arguments[1:-1:2], arguments[2:-1:2]))
        self.assertEqual(flag["--certificate-identity"],
                         "https://github.com/Example-Org/ixway/.github/workflows/promote.yml@refs/heads/main")
        self.assertEqual(flag["--certificate-oidc-issuer"], "https://token.actions.githubusercontent.com")
        annotations = [arguments[i + 1] for i, value in enumerate(arguments) if value == "-a"]
        self.assertEqual(annotations, ["kind=release", "version=" + VERSION, "source=" + COMMIT])
        self.assertEqual(arguments[-1], f"ghcr.io/example-org/ixway@{self.world.index}")

    def test_a_signature_from_other_history_under_the_same_identity_fails(self):
        self.world.signed["annotations"] = {"kind=release", "version=" + VERSION, "source=" + "3c" * 20}
        self.assertEqual(self.verify(), 1)
        self.assert_failed("release signature", "no matching signatures")

    def test_every_child_process_is_anonymous(self):
        self.assertEqual(self.verify(), 0, self.output)
        configs = set()
        self.assertEqual(self.world.docker_configs, [{}] * len(self.world.calls))
        for args, env, cwd in self.world.calls:
            with self.subTest(args=args[:3]):
                self.assertEqual(env["HOME"], env["DOCKER_CONFIG"])
                self.assertEqual(cwd, Path(env["DOCKER_CONFIG"]))
                self.assertEqual(env["GIT_CONFIG_GLOBAL"], os.devnull)
                self.assertEqual(env["DOCKER_HOST"], "unix:///tmp/docker.sock")
                for name in ("GH_TOKEN", "GITHUB_TOKEN", "COSIGN_PASSWORD", "ORAS_PASSWORD", "GIT_ASKPASS"):
                    self.assertNotIn(name, env)
                configs.add(env["DOCKER_CONFIG"])
                if args[0] == "oras" and args[1:] != ("version",):
                    position = args.index("--registry-config")
                    self.assertEqual(Path(args[position + 1]), Path(env["DOCKER_CONFIG"], "config.json"))
        self.assertEqual(len(configs), 1)
        self.assertFalse(Path(configs.pop()).exists(), "the scratch configuration is removed")
        self.assertEqual({args[0] for args, _env, _cwd in self.world.calls}, {"git", "oras", "cosign", "docker"})

    def test_skip_docker_makes_no_docker_calls(self):
        self.assertEqual(self.verify("--skip-docker", "--record", str(self.scratch / "r.json")), 0, self.output)
        self.assertEqual(self.world.commands("docker"), [])
        record = json.loads((self.scratch / "r.json").read_text())
        self.assertEqual(record["docker"], "skipped")
        self.assertNotIn("docker", record["tools"])

    def test_a_requested_run_platform_needs_no_daemon_query(self):
        self.assertEqual(self.verify("--run-platform", "linux/amd64"), 0, self.output)
        docker = self.world.commands("docker")
        self.assertNotIn(("version", "--format", "{{.Server.Os}}/{{.Server.Arch}}"), docker)
        runs = [args for args in docker if args[0] == "run"]
        self.assertEqual(runs[0][runs[0].index("--platform") + 1], "linux/amd64")

    def test_an_image_reporting_another_release_version_fails(self):
        self.world.shipped_version = "2026.11.1"
        self.assertEqual(self.verify(), 1)
        self.assert_failed("shipped files linux/arm64", "'2026.11.1', expected " + VERSION)

    def test_a_failure_still_reports_later_independent_checks(self):
        self.world.git_refs = {}
        self.assertEqual(self.verify("--record", str(self.scratch / "r.json")), 1)
        self.assert_failed("public Git tag", "has no tag v" + VERSION)
        self.line("SKIP", "release signature")
        self.line("FAIL", "image labels linux/amd64")
        for name in ("release tag", "index structure", "attestations linux/arm64", "SDK bundle",
                     "public package tags", "restricted ghcr.io/ixway-labs/ixway-archive", "shipped files linux/arm64"):
            self.line("PASS", name)
        record = json.loads((self.scratch / "r.json").read_text())
        self.assertFalse(record["passed"])
        self.assertIsNone(record["commit"])
        self.assertEqual(self.world.cosign_verify, None)

    def test_a_lightweight_tag_is_not_a_release_receipt(self):
        self.world.git_refs = {f"refs/tags/v{VERSION}": COMMIT}
        self.assertEqual(self.verify(), 1)
        self.assert_failed("public Git tag", "lightweight")

    def test_rejects_candidate_and_malformed_versions(self):
        for version in ("2026.12.1-rc.1", "2026.13.1", "2026.12.0", "v2026.12.1"):
            with self.subTest(version=version), redirect_stdout(io.StringIO()), \
                    patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit):
                verifier.main([version])
        self.assertEqual(self.world.calls, [])


class DockerEndpointTest(unittest.TestCase):
    def test_follows_the_users_current_context_without_its_credentials(self):
        with tempfile.TemporaryDirectory() as config:
            Path(config, "config.json").write_text(json.dumps({"currentContext": "colima",
                                                              "auths": {"ghcr.io": {"auth": "c2VjcmV0"}}}))
            meta = Path(config, "contexts", "meta", sha256(b"colima"))
            meta.mkdir(parents=True)
            (meta / "meta.json").write_text(json.dumps(
                {"Name": "colima", "Endpoints": {"docker": {"Host": "unix:///Users/me/.colima/docker.sock"}}}))
            env = verifier.anonymous_environment({"DOCKER_CONFIG": config, "PATH": "/usr/bin"}, Path(config, "x"))
            self.assertEqual(env["DOCKER_HOST"], "unix:///Users/me/.colima/docker.sock")
            self.assertEqual(env["DOCKER_CONFIG"], str(Path(config, "x")))
            self.assertEqual(verifier.docker_endpoint({"DOCKER_CONFIG": config, "DOCKER_CONTEXT": "default"}), None)
            self.assertEqual(verifier.docker_endpoint({"DOCKER_HOST": "tcp://h:2375", "DOCKER_CONFIG": config}),
                             "tcp://h:2375")
            self.assertEqual(verifier.docker_endpoint({"DOCKER_CONFIG": str(Path(config, "missing"))}), None)


if __name__ == "__main__":
    unittest.main()
