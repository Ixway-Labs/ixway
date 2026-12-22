"""Verify a published Ixway release exactly as an anonymous user would see it.

Run this from a clean host with no registry credentials. Every child process
gets an empty Docker and ORAS registry configuration, an empty home directory,
no Git configuration and no token variables, so each read below is one any
member of the public could make. Anything this script cannot read, users
cannot read either.

For RELEASE (YEAR.MONTH.NUMBER) it checks that:

- the public repository's annotated tag vRELEASE names a commit;
- the public package's RELEASE tag (and `latest`, on request) resolves to the
  expected OCI index, which holds exactly one linux/amd64 and one linux/arm64
  image, one attestation manifest for each, and the SDK bundle's digest;
- each attestation carries an SPDX SBOM and SLSA provenance about that exact
  platform manifest, and every manifest and blob matches its digest;
- each image's labels name this repository, RELEASE and the tag's commit;
- Cosign verifies a keyless signature on the index from promote.yml on main
  with kind=release, version=RELEASE and source=<the tag's commit>. The
  repository that preceded the public one signed under the same identity, but
  its history differs, so the public tag's commit is what binds the signature
  to a public release;
- the sdk-RELEASE bundle is the one the index names and matches its SHA256SUMS;
- the public package holds only releases, SDK bundles, `latest` and Cosign
  signatures, while the candidate and archive packages refuse anonymous reads;
- Docker pulls both platforms by tag and by digest, and the image for the
  Docker host's platform ships its license notices and the release version.

Every check is reported as PASS or FAIL; a check that needs an earlier failed
result is reported as SKIP. The exit status is 1 when any check failed.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

RELEASE = re.compile(r"\d{4}\.(?:1[0-2]|[1-9])\.[1-9]\d*")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
COMMIT = re.compile(r"[0-9a-f]{40}")
REPOSITORY = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
# Cosign stores signatures, attestations and SBOMs under tags named after the
# signed digest; the bare form is the OCI referrers fallback tag.
SIGNATURE_TAG = re.compile(r"sha256-[0-9a-f]{64}(?:\.(?:sig|att|sbom))?")
CHECKSUM_LINE = re.compile(r"([0-9a-f]{64}) [ *](.+)")
ARCHITECTURES = ("amd64", "arm64")
PLATFORMS = ("linux/amd64", "linux/arm64")
OCI_INDEX = "application/vnd.oci.image.index.v1+json"
OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
ATTESTATION_PLATFORM = {"os": "unknown", "architecture": "unknown"}
SBOM = "https://spdx.dev/Document"
PROVENANCE = "https://slsa.dev/provenance/v1"
PREDICATE_TYPE = "in-toto.io/predicate-type"
SDK_ANNOTATION = "org.ixway.sdk.digest"
ISSUER = "https://token.actions.githubusercontent.com"
CHECKSUMS = "SHA256SUMS"
# Nothing here needs a credential, so none reaches a child process. Docker's
# configuration and context are replaced by an empty one below.
WITHHELD = {"GH_TOKEN", "GITHUB_TOKEN", "DOCKER_AUTH_CONFIG", "REGISTRY_AUTH_FILE",
            "DOCKER_CONFIG", "DOCKER_CONTEXT", "SSH_ASKPASS", "XDG_CONFIG_HOME"}
WITHHELD_PREFIXES = ("COSIGN_", "ORAS_", "GIT_")
# Runs inside the image under /bin/sh (busybox) and prints the release version.
SHIPPED_FILES = r"""
cd /usr/share/doc
for doc in ixway/LICENSE ixway/NOTICE ixway/sdk/LICENSE ixway/third-party/INDEX \
    ixway/base-image/SOURCE.md ixway/base-image/GPL-2.0.txt codex/THIRD-PARTY; do
  test -s "$doc" || { echo "/usr/share/doc/$doc is missing or empty" >&2; exit 1; }
done
tab=$(printf '\t')
for shipped in /opt/ixway/erts-* /opt/ixway/lib/*; do
  grep -q "^${shipped##*/}$tab" ixway/third-party/INDEX ||
    { echo "${shipped##*/} is not listed in third-party/INDEX" >&2; exit 1; }
done
# The release writes this file without a final newline, so read reports EOF.
{ read -r erts release || test -n "$release"; } < /opt/ixway/releases/start_erl.data
echo "$release"
"""


class Failure(Exception):
    """A check found something other than what a genuine release publishes."""


def run(*args, env, cwd):
    """Start one child process. Every tool this script uses goes through here."""
    try:
        result = subprocess.run(args, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                                capture_output=True, check=False)
    except OSError as error:
        return 127, b"", f"{args[0]}: {error}"
    return result.returncode, result.stdout, result.stderr.decode(errors="replace")


def last_line(text):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return lines[-1] if lines else "no output"


def first_line(text):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return lines[0] if lines else "no output"


def withheld(name):
    return (name in WITHHELD or name.startswith(WITHHELD_PREFIXES)
            or "TOKEN" in name or "PASSWORD" in name)


def docker_endpoint(environ):
    """The daemon the user's own Docker CLI reaches, found without reading credentials.

    An empty Docker configuration loses the user's current context (Colima or
    Docker Desktop, say), so the context's endpoint is passed on as DOCKER_HOST.
    """
    if environ.get("DOCKER_HOST"):
        return environ["DOCKER_HOST"]
    config = Path(environ.get("DOCKER_CONFIG") or Path(environ.get("HOME", "~")).expanduser() / ".docker")
    name = environ.get("DOCKER_CONTEXT")
    try:
        name = name or json.loads((config / "config.json").read_text()).get("currentContext")
        if not name or name == "default":
            return None
        meta = config / "contexts" / "meta" / hashlib.sha256(name.encode()).hexdigest() / "meta.json"
        return json.loads(meta.read_text())["Endpoints"]["docker"]["Host"]
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None


def anonymous_environment(environ, home):
    env = {name: value for name, value in environ.items() if not withheld(name)}
    env.update(HOME=str(home), DOCKER_CONFIG=str(home), GIT_CONFIG_GLOBAL=os.devnull,
               GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0",
               GIT_CEILING_DIRECTORIES=str(home.parent))
    host = docker_endpoint(environ)
    if host:
        env["DOCKER_HOST"] = host
    return env


class Tools:
    """git, oras, cosign and docker, run with no credentials from an empty scratch directory."""

    def __init__(self, scratch, environ):
        self.scratch = scratch
        self.config = scratch / "config.json"
        self.config.write_text("{}\n")
        self.env = anonymous_environment(environ, scratch)

    def attempt(self, *args):
        return run(*args, env=self.env, cwd=self.scratch)

    def output(self, *args):
        code, stdout, stderr = self.attempt(*args)
        if code:
            raise Failure(f"{' '.join(args[:3])} exited {code}: {last_line(stderr)}")
        return stdout

    def text(self, *args):
        return self.output(*args).decode().strip()

    def oras(self, *args):
        return self.output(*self.oras_command(args))

    def oras_attempt(self, *args):
        return self.attempt(*self.oras_command(args))

    def oras_command(self, args):
        return ("oras", *args, "--registry-config", str(self.config))

    def version(self, *args):
        code, stdout, stderr = self.attempt(*args)
        if code:
            return None
        output = stdout.decode(errors="replace") + "\n" + stderr
        match = re.search(r"^\s*(?:Git)?Version:\s*(\S+)", output, re.MULTILINE)
        return match.group(1) if match else first_line(output)


def checked(digest, data):
    actual = "sha256:" + hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise Failure(f"content fetched for {digest} has digest {actual}")
    return data


class Registry:
    """Anonymous reads from the public package, each checked against its digest."""

    def __init__(self, tools, image):
        self.tools = tools
        self.image = image

    def resolve(self, tag):
        digest = self.tools.oras("resolve", f"{self.image}:{tag}").decode().strip()
        if not DIGEST.fullmatch(digest):
            raise Failure(f"{self.image}:{tag} resolved to {digest!r}, not a sha256 digest")
        return digest

    def manifest(self, digest):
        return json.loads(checked(digest, self.tools.oras("manifest", "fetch", f"{self.image}@{digest}")))

    def blob(self, descriptor):
        digest = descriptor["digest"]
        if not DIGEST.fullmatch(digest):
            raise Failure(f"descriptor names {digest!r}, not a sha256 digest")
        data = self.tools.oras("blob", "fetch", "--output", "-", f"{self.image}@{digest}")
        if descriptor.get("size", len(data)) != len(data):
            raise Failure(f"{digest} is {len(data)} bytes; its descriptor says {descriptor['size']}")
        return checked(digest, data)

    def tags(self, image):
        return self.tools.oras("repo", "tags", image).decode().split()


def describe(descriptor):
    platform = descriptor.get("platform") or {}
    name = "/".join(platform.get(key, "?") for key in ("os", "architecture"))
    if platform.get("variant"):
        name += "/" + platform["variant"]
    return f"{descriptor.get('digest', 'no digest')} ({name if platform else 'no platform'})"


def classify(manifests):
    """Split index entries into platform images by architecture, attestations by subject, and the rest."""
    platforms, attestations, unexpected = {}, {}, []
    for entry in manifests:
        annotations = entry.get("annotations") or {}
        arch = next((a for a in ARCHITECTURES if entry.get("platform") == {"os": "linux", "architecture": a}), None)
        if not DIGEST.fullmatch(entry.get("digest", "")) or entry.get("mediaType") != OCI_MANIFEST:
            unexpected.append(describe(entry))
        elif arch:
            platforms.setdefault(arch, []).append(entry["digest"])
        elif (entry.get("platform") == ATTESTATION_PLATFORM
              and annotations.get("vnd.docker.reference.type") == "attestation-manifest"):
            attestations.setdefault(annotations.get("vnd.docker.reference.digest"), []).append(entry["digest"])
        else:
            unexpected.append(describe(entry))
    return platforms, attestations, unexpected


def public_tag(tag):
    return (tag == "latest" or RELEASE.fullmatch(tag) or SIGNATURE_TAG.fullmatch(tag)
            or (tag.startswith("sdk-") and RELEASE.fullmatch(tag[4:])))


def read_checksums(text):
    listed, problems = {}, []
    for line in text.splitlines():
        match = CHECKSUM_LINE.fullmatch(line)
        if not match:
            problems.append(f"unreadable {CHECKSUMS} line {line!r}")
        elif match.group(2) in listed:
            problems.append(f"{match.group(2)} is listed twice")
        else:
            listed[match.group(2)] = match.group(1)
    return listed, problems


def file_sha256(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


class Verification:
    def __init__(self, options, tools):
        self.options = options
        self.tools = tools
        self.version = options.version
        self.repository = options.repository
        self.image = "ghcr.io/" + options.repository.lower()
        self.registry = Registry(tools, self.image)
        self.commit = self.index_digest = self.sdk_digest = self.run_platform = None
        self.platforms, self.attestations, self.pulled = {}, {}, []
        self.results = []
        self.record = {"repository": self.repository, "version": self.version, "tag": "v" + self.version,
                       "commit": None, "image": self.image, "index_digest": None, "platform_digests": {},
                       "attestations": {}, "signature": None, "sdk": None, "restricted": [],
                       "docker": None, "tools": None}

    def report(self, name, status, detail):
        self.results.append({"name": name, "status": status, "detail": detail})
        print(f"{status} {name}: {detail}", flush=True)
        return status == "PASS"

    def step(self, name, check, *args, needs=()):
        missing = [what for what, value in needs if value is None]
        if missing:
            return self.report(name, "SKIP", "not run without " + " and ".join(missing))
        try:
            detail = check(*args)
        except Failure as error:
            return self.report(name, "FAIL", str(error))
        except (ValueError, KeyError, TypeError, AttributeError, IndexError) as error:
            return self.report(name, "FAIL", f"unreadable response ({type(error).__name__}: {error})")
        return self.report(name, "PASS", detail)

    def verify(self):
        self.record["tools"] = self.tool_versions()
        self.step("public Git tag", self.public_tag)
        self.step("release tag", self.release_tag)
        index = ("the release index digest", self.index_digest)
        if self.options.expect_latest:
            self.step("latest tag", self.latest_tag, needs=[index])
        self.step("index structure", self.index_structure, needs=[index])
        for arch in ARCHITECTURES:
            self.step(f"attestations linux/{arch}", self.attestation, arch,
                      needs=[(f"one linux/{arch} image and attestation", self.attestations.get(arch))])
            self.step(f"image labels linux/{arch}", self.labels, arch,
                      needs=[(f"one linux/{arch} image", self.platforms.get(arch))])
        self.step("release signature", self.signature,
                  needs=[index, ("the public tag's commit", self.commit)])
        sdk = ("the index's SDK annotation", self.sdk_digest)
        self.step("SDK tag", self.sdk_tag, needs=[sdk])
        self.step("SDK bundle", self.sdk_bundle, needs=[sdk])
        self.step("public package tags", self.public_tags)
        for image in self.options.restricted:
            self.step(f"restricted {image}", self.restricted, image)
        if self.options.skip_docker:
            self.record["docker"] = "skipped"
            print("SKIP docker: --skip-docker leaves pulls and shipped-file checks to another host", flush=True)
        else:
            self.docker(index)

    def tool_versions(self):
        commands = {"git": ("git", "--version"), "oras": ("oras", "version"), "cosign": ("cosign", "version")}
        if not self.options.skip_docker:
            commands["docker"] = ("docker", "version", "--format", "{{.Client.Version}}")
        return {name: self.tools.version(*command) for name, command in commands.items()}

    def public_tag(self):
        ref = "refs/tags/v" + self.version
        url = f"https://github.com/{self.repository}.git"
        listing = self.tools.text("git", "-c", "credential.helper=", "ls-remote", url, ref, ref + "^{}")
        refs = {name: sha for sha, name in (line.split("\t", 1) for line in listing.splitlines() if "\t" in line)}
        if ref not in refs:
            raise Failure(f"{url} has no tag v{self.version}")
        commit = refs.get(ref + "^{}")
        if not commit:
            raise Failure(f"v{self.version} is a lightweight tag; releases are annotated tags")
        if not COMMIT.fullmatch(commit):
            raise Failure(f"v{self.version} peels to {commit!r}, not a commit")
        self.commit = self.record["commit"] = commit
        return f"v{self.version} is annotated and names commit {commit}"

    def release_tag(self):
        digest = self.registry.resolve(self.version)
        self.index_digest = self.record["index_digest"] = digest
        expected = self.options.digest
        if expected and digest != expected:
            raise Failure(f"{self.image}:{self.version} resolves to {digest}, expected {expected}")
        return f"{self.image}:{self.version} resolves to {digest}"

    def latest_tag(self):
        digest = self.record["latest_digest"] = self.registry.resolve("latest")
        if digest != self.index_digest:
            raise Failure(f"latest resolves to {digest}, not {self.version} at {self.index_digest}")
        return f"latest resolves to {digest}"

    def index_structure(self):
        index = self.registry.manifest(self.index_digest)
        problems = [] if index.get("mediaType") == OCI_INDEX else [f"media type is {index.get('mediaType')!r}"]
        platforms, attestations, unexpected = classify(index.get("manifests") or [])
        for arch in ARCHITECTURES:
            found = platforms.get(arch, [])
            if len(found) != 1:
                problems.append(f"expected one linux/{arch} image, found {len(found)}")
                continue
            subjects = attestations.get(found[0], [])
            if len(subjects) != 1:
                problems.append(f"linux/{arch} has {len(subjects)} attestation manifests, expected one")
            else:
                self.attestations[arch] = subjects[0]
            self.platforms[arch] = found[0]
        images = {digest for found in platforms.values() for digest in found}
        problems += [f"attestation {d} references {subject}, which is not a release image"
                     for subject, digests in attestations.items() if subject not in images for d in digests]
        if unexpected:
            problems.append("unexpected manifests: " + ", ".join(unexpected))
        sdk = (index.get("annotations") or {}).get(SDK_ANNOTATION, "")
        if DIGEST.fullmatch(sdk):
            self.sdk_digest = sdk
        else:
            problems.append(f"{SDK_ANNOTATION} is {sdk!r}, not a sha256 digest")
        self.record["platform_digests"] = dict(self.platforms)
        if problems:
            raise Failure("; ".join(problems))
        return f"linux/amd64 and linux/arm64 images, one attestation each, SDK bundle {sdk}"

    def attestation(self, arch):
        subject = self.platforms[arch]
        manifest = self.registry.manifest(self.attestations[arch])
        evidence = {}
        for layer in manifest.get("layers") or []:
            declared = (layer.get("annotations") or {}).get(PREDICATE_TYPE)
            statement = json.loads(self.registry.blob(layer))
            if statement.get("predicateType") != declared:
                raise Failure(f"layer {layer['digest']} declares {declared!r} "
                              f"but holds {statement.get('predicateType')!r}")
            if not any((s.get("digest") or {}).get("sha256") == subject.split(":")[1]
                       for s in statement.get("subject") or []):
                raise Failure(f"{declared} statement describes a different manifest than {subject}")
            evidence[declared] = statement.get("predicate") or {}
        self.record["attestations"][arch] = {"digest": self.attestations[arch],
                                             "predicate_types": sorted(evidence)}
        missing = [kind for kind in (SBOM, PROVENANCE) if kind not in evidence]
        if missing:
            raise Failure("no " + " or ".join(missing) + " statement")
        if not evidence[SBOM].get("packages"):
            raise Failure("the SBOM lists no packages")
        if not (evidence[PROVENANCE].get("buildDefinition") or {}).get("resolvedDependencies"):
            raise Failure("the provenance lists no resolved dependencies")
        return f"SPDX SBOM and SLSA provenance about {subject}"

    def labels(self, arch):
        manifest = self.registry.manifest(self.platforms[arch])
        config = json.loads(self.registry.blob(manifest["config"]))
        labels = (config.get("config") or {}).get("Labels") or {}
        expected = {"org.opencontainers.image.source": f"https://github.com/{self.repository}",
                    "org.opencontainers.image.version": self.version,
                    "org.opencontainers.image.revision": self.commit}
        problems = [f"{name} is {labels.get(name)!r}, expected {value!r}"
                    for name, value in expected.items() if value and labels.get(name) != value]
        if not self.commit:
            problems.append("revision label not compared: the public tag's commit is unknown "
                            f"(label says {labels.get('org.opencontainers.image.revision')!r})")
        if (config.get("os"), config.get("architecture")) != ("linux", arch):
            problems.append(f"image config is for {config.get('os')}/{config.get('architecture')}")
        if problems:
            raise Failure("; ".join(problems))
        return f"source, version {self.version} and revision {self.commit}"

    def signature(self):
        identity = f"https://github.com/{self.repository}/.github/workflows/promote.yml@refs/heads/main"
        output = self.tools.text("cosign", "verify", "--certificate-identity", identity,
                                 "--certificate-oidc-issuer", ISSUER, "-a", "kind=release",
                                 "-a", "version=" + self.version, "-a", "source=" + self.commit,
                                 f"{self.image}@{self.index_digest}")
        try:
            # Cosign prints the verified payloads as a JSON array; the count is informational.
            signatures = len(json.loads(output))
        except (ValueError, TypeError):
            signatures = None
        self.record["signature"] = {"identity": identity, "issuer": ISSUER, "source": self.commit,
                                    "verified_signatures": signatures}
        return f"signed by {identity} for source {self.commit}"

    def sdk_tag(self):
        digest = self.registry.resolve("sdk-" + self.version)
        if digest != self.sdk_digest:
            raise Failure(f"sdk-{self.version} resolves to {digest}; the index names {self.sdk_digest}")
        return f"sdk-{self.version} resolves to {digest}"

    def sdk_bundle(self):
        target = self.tools.scratch / "sdk"
        self.tools.oras("pull", "--output", str(target), f"{self.image}@{self.sdk_digest}")
        files = {path.relative_to(target).as_posix(): path for path in target.rglob("*") if path.is_file()}
        if CHECKSUMS not in files:
            raise Failure(f"the bundle has no {CHECKSUMS}")
        listed, problems = read_checksums(files[CHECKSUMS].read_text())
        found = {name: file_sha256(path) for name, path in files.items() if name != CHECKSUMS}
        self.record["sdk"] = {"digest": self.sdk_digest, "files": found}
        problems += [f"{name} has sha256 {found[name]}; {CHECKSUMS} lists {sha}"
                     for name, sha in listed.items() if name in found and found[name] != sha]
        problems += [f"{name} is listed but missing" for name in sorted(set(listed) - set(found))]
        problems += [f"{name} is not listed in {CHECKSUMS}" for name in sorted(set(found) - set(listed))]
        if not listed:
            problems.append(f"{CHECKSUMS} lists no files")
        if problems:
            raise Failure("; ".join(problems))
        return f"{len(listed)} files match {CHECKSUMS}"

    def public_tags(self):
        tags = self.registry.tags(self.image)
        offenders = sorted(tag for tag in tags if not public_tag(tag))
        if offenders:
            raise Failure(f"{self.image} carries non-release tags: " + ", ".join(offenders))
        return f"{len(tags)} tags, all releases, SDK bundles, latest or signatures"

    def restricted(self, image):
        code, stdout, stderr = self.tools.oras_attempt("repo", "tags", image)
        entry = {"image": image, "anonymous_listing": "refused" if code else "allowed",
                 "detail": first_line(stderr) if code else f"listed {len(stdout.split())} tags"}
        self.record["restricted"].append(entry)
        if not code:
            raise Failure(f"{image} answers anonymous clients: {entry['detail']}")
        return "anonymous listing refused: " + entry["detail"]

    def docker(self, index):
        self.record["docker"] = {"pulled": self.pulled, "file_checks": None}
        if self.options.run_platform:
            self.run_platform = self.options.run_platform
        else:
            self.step("Docker host platform", self.native_platform)
        daemon = ("a Docker daemon", self.run_platform)
        for arch in ARCHITECTURES:
            self.step(f"docker pull linux/{arch}", self.pull, "linux/" + arch, needs=[index, daemon])
        pulled = self.run_platform if self.run_platform in self.pulled else None
        self.step(f"shipped files {self.run_platform or 'on the Docker host'}", self.shipped_files,
                  needs=[("a pulled image for the run platform", pulled)])

    def native_platform(self):
        platform = self.tools.text("docker", "version", "--format", "{{.Server.Os}}/{{.Server.Arch}}")
        if platform not in PLATFORMS:
            raise Failure(f"the Docker host runs {platform!r}; use --run-platform or --skip-docker")
        self.run_platform = platform
        return f"shipped files will be checked on {platform}"

    def pull(self, platform):
        pinned = f"{self.image}@{self.index_digest}"
        for reference in (f"{self.image}:{self.version}", pinned):
            self.tools.output("docker", "pull", "--quiet", "--platform", platform, reference)
            image, = json.loads(self.tools.output("docker", "image", "inspect", reference))
            if pinned not in (image.get("RepoDigests") or []):
                raise Failure(f"{reference} pulled for {platform} is not {pinned}: {image.get('RepoDigests')}")
        self.pulled.append(platform)
        return f"tag and digest both pull {pinned}"

    def shipped_files(self):
        output = self.tools.text("docker", "run", "--rm", "--pull", "never", "--network", "none",
                                 "--platform", self.run_platform, "--entrypoint", "/bin/sh",
                                 f"{self.image}@{self.index_digest}", "-ec", SHIPPED_FILES)
        found = last_line(output)
        if found != self.version:
            raise Failure(f"start_erl.data names release {found!r}, expected {self.version}")
        self.record["docker"]["file_checks"] = self.run_platform
        return f"license notices, third-party index and release {found}"

    def finish(self):
        passed = not any(result["status"] == "FAIL" for result in self.results)
        self.record.update(verified_at=datetime.now(timezone.utc).isoformat(timespec="seconds"),
                           checks=self.results, passed=passed)
        return self.record


def matching(pattern, what):
    def parse(value):
        if not pattern.fullmatch(value):
            raise argparse.ArgumentTypeError(f"{value!r} is not {what}")
        return value
    return parse


def parse_arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("version", type=matching(RELEASE, "a release version YEAR.MONTH.NUMBER"))
    parser.add_argument("--repository", default="Ixway-Labs/ixway",
                        type=matching(REPOSITORY, "OWNER/NAME"),
                        help="GitHub repository with its exact casing (default: %(default)s)")
    parser.add_argument("--digest", type=matching(DIGEST, "a sha256 digest"),
                        help="index digest the release tag must resolve to")
    parser.add_argument("--expect-latest", action="store_true", help="require latest to be this release")
    parser.add_argument("--restricted", action="append", metavar="IMAGE",
                        help="package anonymous clients must not list (repeatable; default: the "
                             "candidate and archive packages)")
    parser.add_argument("--run-platform", choices=PLATFORMS,
                        help="platform for the shipped-file checks (default: the Docker host's)")
    parser.add_argument("--skip-docker", action="store_true", help="skip pulls and shipped-file checks")
    parser.add_argument("--record", type=Path, metavar="PATH", help="write a JSON record of the verification")
    options = parser.parse_args(argv)
    if options.restricted is None:
        owner = options.repository.lower().split("/")[0]
        options.restricted = [f"ghcr.io/{options.repository.lower()}-candidates", f"ghcr.io/{owner}/ixway-archive"]
    return options


def main(argv=None):
    options = parse_arguments(argv)
    print(f"Verifying ghcr.io/{options.repository.lower()}:{options.version} without credentials", flush=True)
    with tempfile.TemporaryDirectory(prefix="ixway-verify-") as scratch:
        verification = Verification(options, Tools(Path(scratch), os.environ))
        verification.verify()
    record = verification.finish()
    if options.record:
        options.record.write_text(json.dumps(record, indent=2) + "\n")
    failed = [result["name"] for result in record["checks"] if result["status"] == "FAIL"]
    if failed:
        print(f"FAILED {len(failed)} checks: {', '.join(failed)}", flush=True)
        return 1
    print(f"Verified {record['image']}:{options.version} at {record['index_digest']}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
