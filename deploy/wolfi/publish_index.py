"""Assemble qualified inputs by digest and check every published platform and attestation."""
import json
import os
import re
import subprocess
import sys


def manifest(image):
    return json.loads(subprocess.check_output(["docker", "buildx", "imagetools", "inspect", "--raw", image]))


def descriptors(index):
    return {m["digest"]: (m.get("platform"), m.get("annotations", {})) for m in index["manifests"]}


def assemble(repository, staging, receipts, sdk_digest):
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", sdk_digest):
        raise ValueError("Invalid SDK artifact digest")
    expected = {}
    sources = []
    for arch in ("amd64", "arm64"):
        digest, platform = receipts[arch]
        if not all(re.fullmatch(r"sha256:[a-f0-9]{64}", value) for value in (digest, platform)):
            raise ValueError("Native receipt differs from requested architecture")
        source = repository + "@" + digest
        native = descriptors(manifest(source))
        if native[platform][0] != {"os": "linux", "architecture": arch} or len(native) < 2:
            raise ValueError("Incomplete native index")
        for identifier, (_, annotations) in native.items():
            if identifier != platform and (annotations.get("vnd.docker.reference.digest") != platform or
                    annotations.get("vnd.docker.reference.type") != "attestation-manifest"):
                raise ValueError("Unexpected manifest in native staging index")
        expected.update(native)
        sources.append(source)
    subprocess.run(["docker", "buildx", "imagetools", "create", "--annotation",
                    f"index:org.ixway.sdk.digest={sdk_digest}", "--tag", staging, *sources], check=True)
    result = manifest(staging)
    if result.get("annotations", {}).get("org.ixway.sdk.digest") != sdk_digest or descriptors(result) != expected:
        raise ValueError("Published index differs from the qualified manifests and attestations")


if __name__ == "__main__":
    assemble(*sys.argv[1:], {arch: (os.environ[arch.upper() + "_INDEX"], os.environ[arch.upper() + "_PLATFORM"])
                             for arch in ("amd64", "arm64")}, os.environ["SDK_DIGEST"])
