"""Verify and retain native SBOM and provenance bound to the exercised manifest."""
import hashlib
import json
from pathlib import Path
import sys
import tarfile


def verify(archive, digest, platform):
    with tarfile.open(archive) as source:
        def blob(reference):
            algorithm, hex_digest = reference.split(":")
            if algorithm != "sha256" or len(bytes.fromhex(hex_digest)) != 32:
                raise ValueError("Invalid digest")
            data = source.extractfile("blobs/sha256/" + hex_digest).read()
            if hashlib.sha256(data).hexdigest() != hex_digest:
                raise ValueError("Changed OCI blob")
            return json.loads(data)

        index = blob(digest)
        os_name, arch = platform.split("/")
        runtime, = (m for m in index["manifests"] if m.get("platform") ==
                    {"os": os_name, "architecture": arch})
        subject = runtime["digest"]
        blob(subject)
        evidence = {}
        for m in index["manifests"]:
            annotations = m.get("annotations", {})
            if annotations.get("vnd.docker.reference.digest") != subject:
                continue
            for layer in blob(m["digest"])["layers"]:
                statement = blob(layer["digest"])
                if not any(s.get("digest", {}).get("sha256") == subject.split(":")[1]
                           for s in statement["subject"]):
                    raise ValueError("Attestation describes a different manifest")
                evidence[statement["predicateType"]] = statement["predicate"]
        sbom = evidence["https://spdx.dev/Document"]
        provenance = evidence["https://slsa.dev/provenance/v1"]
        if not sbom["packages"] or not provenance["buildDefinition"]["resolvedDependencies"]:
            raise ValueError("Missing package inventory or build provenance")
        return {"platform_digest": subject, "sbom.spdx.json": sbom, "provenance.json": provenance}


if __name__ == "__main__":
    archive, digest, platform, output = sys.argv[1:]
    evidence = verify(archive, digest, platform)
    receipt = {"platform": platform, "index_digest": digest, "platform_digest": evidence.pop("platform_digest")}
    for filename, document in {"platform.json": receipt, **evidence}.items():
        (Path(output) / filename).write_text(json.dumps(document, sort_keys=True) + "\n")
