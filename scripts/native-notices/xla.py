#!/usr/bin/env python3
"""Generate the third-party notices for libxla_extension.so.

The prebuilt library comes from the elixir-nx/xla Hex package, which builds
OpenXLA at the revision pinned in deps/xla/Makefile (OPENXLA_GIT_REV) and ships
no licence files. This script reproduces what is statically linked into the CPU
build (XLA_TARGET=cpu, linux x86_64 and aarch64) as a notice file:

    python3 scripts/native-notices/xla.py            # revision from deps/xla/Makefile
    python3 scripts/native-notices/xla.py REV        # explicit OpenXLA revision
    python3 scripts/native-notices/xla.py --check    # fail if the output file is stale

Standard library only. Public fetches only (raw.githubusercontent.com, gitlab.com,
gitlab.mpcdf.mpg.de); nothing about the caller is sent beyond a generic User-Agent.

How pins are resolved
---------------------
The elixir-nx/xla build runs with Bzlmod disabled (OpenXLA .bazelrc), so the
versions that count come from the WORKSPACE graph, not from MODULE.bazel. For each
component the script downloads the named workspace file at REV, finds the
http_archive / tf_http_archive block, substitutes the .format(commit = X_COMMIT)
constants, and derives repo + commit/tag from the archive URL. Licence files are
then fetched at exactly that ref. Two components are resolved one hop further:
gRPC's own bazel/grpc_deps.bzl (at the gRPC tag) pins its API-proto repositories,
and the fmt version comes from the FMT_VERSION that spdlog bundles.

How to refresh when the OpenXLA revision changes
------------------------------------------------
1. Bump OPENXLA_GIT_REV (via the xla Hex package) and rerun this script. Pins,
   source URLs and licence texts follow automatically; the output is written
   deterministically (components sorted by name, no timestamps), so the diff is
   exactly what changed upstream.
2. A failure names the component whose workspace entry or licence file moved. Fix
   the matching COMPONENTS entry (anchor, workspace path, file path).
3. Re-audit the component list itself, because the pins cannot tell you what is
   linked. In the new revision's workspace2.bzl / third_party/*/workspace.bzl,
   look for repositories that appear or vanish, and confirm against the built
   library (for example `strings libxla_extension.so | grep -o 'external/[A-Za-z0-9_.+-]*'`
   and symbol prefixes such as _ZN6snappy). Add or remove COMPONENTS entries.
   Deliberately excluded at bb760b04: pthreadpool, FP16, FXdiv (XNNPACK proper is
   not linked, only its ynnpack kernels), c-ares (gRPC resolver stubs only, no
   c-ares code), zstd (LLVM built without it), brotli, riegeli, crc32c, gemmlowp,
   ruy, flatbuffers, nsync, double-conversion, KleidiAI, gloo, dlpack, robin-map
   and everything GPU/TPU/Python/test-only.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
MAKEFILE = REPO_ROOT / "deps" / "xla" / "Makefile"
MIX_EXS = REPO_ROOT / "deps" / "xla" / "mix.exs"
DEFAULT_OUTPUT = REPO_ROOT / "rel" / "notices" / "exla" / "XLA-THIRD-PARTY.txt"

GENERATOR_PATH = "scripts/native-notices/xla.py"
OPENXLA_REPO = "github:openxla/xla"
ALLOWED_HOSTS = {
    "raw.githubusercontent.com",
    "gitlab.com",
    "gitlab.mpcdf.mpg.de",
}
# Hosts whose http(s) archive URLs are mirrors, never the canonical source.
MIRROR_MARKERS = ("mirror.tensorflow.org", "grpc-bazel-mirror", "storage.googleapis.com")

# ---------------------------------------------------------------------------
# Curated component list.
#
# Keys:
#   name       display name (output is sorted by it)
#   spdx       SPDX expression for what is distributed in the binary
#   anchor     workspace repository name; or {"re": "..."} to match inside the block
#   ws         ("xla", path in OpenXLA at REV) or ("component", other component, path)
#   files      licence files: {"path", "expect" (regex that must match), optional
#              "extract": {"start", "end", "strip"} to cut an inline notice out of
#              a source file, optional "why"}
#   source     optional override when the pinned archive is not a git host:
#              {"repo": "github:o/r", "ref_from_strip_prefix": regex, "ref_fmt": "v{}"}
#   mirror     optional fallback repo for licence fetches ("github:o/r")
#   derive     optional: pin comes from a constant in another component's source
#   fixed      optional: pin is the OpenXLA revision itself (no workspace entry)
#   note       optional free text printed under the component
#   mpl        True when the component needs an MPL-2.0 "where is the source" line
#
# "Verified" in the notes means checked against the linked binary or the pinned
# tree; "inferred" means decided from the dependency graph without that check.
# ---------------------------------------------------------------------------

APACHE = r"Apache License"
BSD = r"Redistribution and use in source and binary forms"

COMPONENTS = [
    {
        "name": "XLA and TSL (OpenXLA)",
        "spdx": "Apache-2.0",
        "fixed": OPENXLA_REPO,
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "LLVM Project (LLVM and MLIR)",
        "spdx": "Apache-2.0 WITH LLVM-exception",
        "anchor": {"re": r'strip_prefix\s*=\s*"llvm-project-'},
        "ws": ("xla", "third_party/llvm/workspace.bzl"),
        "files": [{"path": "llvm/LICENSE.TXT", "expect": r"LLVM Exceptions"}],
        "note": "LICENSE.TXT also lists the third-party software the LLVM tree includes.",
    },
    {
        "name": "StableHLO",
        "spdx": "Apache-2.0",
        "anchor": "stablehlo",
        "ws": ("xla", "third_party/stablehlo/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "Shardy",
        "spdx": "Apache-2.0",
        "anchor": "shardy",
        "ws": ("xla", "third_party/shardy/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "Eigen",
        "spdx": "MPL-2.0 AND BSD-3-Clause AND Apache-2.0",
        "anchor": "eigen_archive",
        "ws": ("xla", "third_party/eigen3/workspace.bzl"),
        "mpl": True,
        "files": [
            {"path": "COPYING.MPL2", "expect": r"Mozilla Public License"},
            {
                "path": "COPYING.BSD",
                "expect": BSD,
                "why": "Intel BSD notice carried by Eigen headers such as "
                "Eigen/src/Core/products/TriangularSolverMatrix.h (inferred: "
                "header present in the pinned tree, not shown to be compiled in).",
            },
            {
                "path": "COPYING.APACHE",
                "expect": APACHE,
                "why": "Eigen/src/Core/arch/Default/BFloat16.h is Apache-2.0 "
                "(Copyright The TensorFlow Authors).",
            },
            {
                "path": "Eigen/src/Geometry/AlignedBox.h",
                "expect": r"Software License Agreement \(BSD License\)",
                "why": "Inline BSD notice for AlignedBox::transform in "
                "Eigen/src/Geometry/AlignedBox.h (inferred, as above).",
                "extract": {
                    "start": r"Software License Agreement \(BSD License\)",
                    "end": r"POSSIBILITY OF SUCH DAMAGE\.",
                    "strip": r"^// ?",
                },
            },
        ],
        "note": "Not included: COPYING.MINPACK (applies only to unsupported/Eigen "
        "LevenbergMarquardt and NonLinearOptimization, which XLA does not use; no "
        "trace in the binary). The LGPL mention in IncompleteLUT.h is an upstream "
        "provenance comment; that code was relicensed to MPL-2.0 by its author "
        "and the header is not used.",
    },
    {
        "name": "ml_dtypes",
        "spdx": "Apache-2.0",
        "anchor": "ml_dtypes_py",
        "ws": ("xla", "third_party/py/ml_dtypes/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "Abseil C++",
        "spdx": "Apache-2.0",
        "anchor": "com_google_absl",
        "ws": ("xla", "third_party/absl/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "gRPC",
        "spdx": "Apache-2.0 AND BSD-3-Clause",
        "anchor": "com_github_grpc_grpc",
        "ws": ("xla", "workspace2.bzl"),
        "files": [
            {"path": "LICENSE", "expect": APACHE},
            {"path": "NOTICE.txt", "expect": APACHE},
            {
                "path": "third_party/address_sorting/LICENSE",
                "expect": BSD,
                "why": "address_sorting, compiled into gRPC.",
            },
        ],
    },
    {
        "name": "gRPC dependency: Envoy data-plane-api",
        "spdx": "Apache-2.0",
        "anchor": "envoy_api",
        "ws": ("component", "gRPC", "bazel/grpc_deps.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
        "note": "Pinned by gRPC's bazel/grpc_deps.bzl; its API definitions are "
        "compiled into gRPC's xDS client.",
    },
    {
        "name": "gRPC dependency: cncf/xds (udpa)",
        "spdx": "Apache-2.0",
        "anchor": "com_github_cncf_xds",
        "ws": ("component", "gRPC", "bazel/grpc_deps.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
        "note": "Pinned by gRPC's bazel/grpc_deps.bzl.",
    },
    {
        "name": "gRPC dependency: protoc-gen-validate",
        "spdx": "Apache-2.0",
        "anchor": "com_envoyproxy_protoc_gen_validate",
        "ws": ("component", "gRPC", "bazel/grpc_deps.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
        "note": "Pinned by gRPC's bazel/grpc_deps.bzl.",
    },
    {
        "name": "gRPC dependency: googleapis",
        "spdx": "Apache-2.0",
        "anchor": "com_google_googleapis",
        "ws": ("component", "gRPC", "bazel/grpc_deps.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
        "note": "Pinned by gRPC's bazel/grpc_deps.bzl.",
    },
    {
        "name": "Protocol Buffers (with upb and utf8_range)",
        "spdx": "BSD-3-Clause AND MIT",
        "anchor": "com_google_protobuf",
        "ws": ("xla", "workspace2.bzl"),
        "files": [
            {"path": "LICENSE", "expect": BSD},
            {
                "path": "third_party/utf8_range/LICENSE",
                "expect": r"Permission is hereby granted",
                "why": "utf8_range, compiled into protobuf.",
            },
        ],
    },
    {
        "name": "BoringSSL",
        "spdx": "OpenSSL AND ISC AND SSLeay-standalone AND MIT",
        "anchor": "boringssl",
        "ws": ("xla", "workspace2.bzl"),
        "files": [{"path": "LICENSE", "expect": r"OpenSSL License"}],
        "note": "The MIT part is third_party/fiat, described in the LICENSE file.",
    },
    {
        "name": "RE2",
        "spdx": "BSD-3-Clause",
        "anchor": "com_googlesource_code_re2",
        "ws": ("xla", "workspace2.bzl"),
        "files": [{"path": "LICENSE", "expect": BSD}],
    },
    {
        "name": "zlib",
        "spdx": "Zlib",
        "anchor": "zlib",
        "ws": ("xla", "workspace2.bzl"),
        "source": {
            "repo": "github:madler/zlib",
            "ref_from_strip_prefix": r"zlib-(.+)",
            "ref_fmt": "v{}",
        },
        "files": [{"path": "LICENSE", "expect": r"Mark Adler|zlib"}],
        "note": "Pinned archive is the zlib.net tarball; the licence text is read "
        "from the matching madler/zlib release tag (inferred identical).",
    },
    {
        "name": "Snappy",
        "spdx": "BSD-3-Clause",
        "anchor": "snappy",
        "ws": ("xla", "workspace2.bzl"),
        "files": [{"path": "COPYING", "expect": BSD}],
    },
    {
        "name": "XNNPACK (ynnpack kernels)",
        "spdx": "BSD-3-Clause",
        "anchor": "XNNPACK",
        "ws": ("xla", "third_party/xnnpack/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": BSD}],
        "note": "Only the ynnpack sources of this repository are linked (verified "
        "from the binary); pthreadpool, FP16 and FXdiv are not.",
    },
    {
        "name": "slinky",
        "spdx": "MIT",
        "anchor": "slinky",
        "ws": ("xla", "third_party/slinky/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": r"Permission is hereby granted"}],
    },
    {
        "name": "cpuinfo",
        "spdx": "BSD-2-Clause",
        "anchor": "cpuinfo",
        "ws": ("xla", "third_party/cpuinfo/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": BSD}],
    },
    {
        "name": "ducc (FFT)",
        "spdx": "BSD-3-Clause",
        "anchor": "ducc",
        "ws": ("xla", "third_party/ducc/workspace.bzl"),
        "mirror": "github:mreineck/ducc",
        "files": [
            {
                "path": "src/ducc0/fft/fft1d_impl.h",
                "expect": BSD,
                "why": "The linked ducc0 FFT files are dual-licensed "
                "'BSD-3-Clause OR GPL-2.0-or-later'; the BSD-3-Clause alternative "
                "is elected here. The repository LICENSE file is the GPL text only, "
                "so the notice is the inline header of the FFT sources.",
                "extract": {
                    "start": r"This file is part of the ducc FFT library",
                    "end": r"POSSIBILITY OF SUCH DAMAGE\.",
                    "strip": None,
                },
            }
        ],
        "note": "Source host is the MPCDF GitLab; the licence text is read from the "
        "GitLab API, falling back to the author's identical GitHub mirror.",
    },
    {
        "name": "HighwayHash",
        "spdx": "Apache-2.0",
        "anchor": "highwayhash",
        "ws": ("xla", "third_party/highwayhash/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": APACHE}],
    },
    {
        "name": "FarmHash",
        "spdx": "MIT",
        "anchor": "farmhash_archive",
        "ws": ("xla", "third_party/farmhash/workspace.bzl"),
        "files": [{"path": "COPYING", "expect": r"Permission is hereby granted"}],
    },
    {
        "name": "oneDNN (with bundled Xbyak and spdlog)",
        "spdx": "Apache-2.0 AND BSD-3-Clause AND MIT",
        "anchor": "onednn",
        "ws": ("xla", "third_party/mkl_dnn/workspace.bzl"),
        "files": [
            {"path": "LICENSE", "expect": APACHE},
            {
                "path": "THIRD-PARTY-PROGRAMS",
                "expect": r"XByak",
                "why": "oneDNN's own list of bundled third-party code and notices "
                "(Xbyak, ittnotify, spdlog and others).",
            },
        ],
        "note": "Linked on linux x86_64 only (external/onednn, Xbyak and dnnl "
        "symbols). The linux aarch64 build carries XLA's own OneDnn* config "
        "types but no dnnl_ symbols or Xbyak, so the library is not linked "
        "there; one notice file serves both architectures.",
    },
    {
        "name": "spdlog",
        "spdx": "MIT",
        "anchor": "spdlog",
        "ws": ("xla", "third_party/spdlog/workspace.bzl"),
        "files": [{"path": "LICENSE", "expect": r"Permission is hereby granted"}],
        "note": "Linked on linux x86_64 only; the linux aarch64 build carries no "
        "spdlog symbols. Whether the x86_64 symbols come from this OpenXLA pin "
        "or from oneDNN's bundled copy was not separated.",
    },
    {
        "name": "{fmt}",
        "spdx": "MIT",
        "derive": {
            "from": "spdlog",
            "path": "include/spdlog/fmt/bundled/base.h",
            "regex": r"#define\s+FMT_VERSION\s+(\d+)",
            "repo": "github:fmtlib/fmt",
        },
        "files": [{"path": "LICENSE", "expect": r"Permission is hereby granted"}],
        "note": "Version is the one bundled by the pinned spdlog (FMT_VERSION). "
        "fmt::v11 symbols are present in the linux x86_64 binary and absent "
        "from the aarch64 one.",
    },
]


# ---------------------------------------------------------------------------
# Fetching and verification
# ---------------------------------------------------------------------------


class NoticeError(Exception):
    pass


CA_BUNDLES = (
    "/etc/ssl/cert.pem",  # macOS system bundle
    "/etc/ssl/certs/ca-certificates.crt",  # Debian, Ubuntu
    "/etc/pki/tls/certs/ca-bundle.crt",  # RHEL, Fedora
)


def ssl_context() -> ssl.SSLContext:
    """Default verification; python.org macOS builds ship no CA store, so fall back
    to the system bundle. Verification is never disabled."""
    ctx = ssl.create_default_context()
    if ctx.cert_store_stats().get("x509_ca", 0) == 0:
        for bundle in CA_BUNDLES:
            if Path(bundle).is_file():
                ctx.load_verify_locations(cafile=bundle)
                break
    return ctx


SSL_CONTEXT = ssl_context()


def http_get(url: str, tries: int = 4) -> bytes:
    host = urllib.parse.urlparse(url).hostname
    if host not in ALLOWED_HOSTS:
        raise NoticeError(f"refusing to fetch from unexpected host: {url}")
    last: Exception | None = None
    for attempt in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "native-notices-generator/1"})
            with urllib.request.urlopen(req, timeout=60, context=SSL_CONTEXT) as resp:
                final = urllib.parse.urlparse(resp.geturl()).hostname
                if final not in ALLOWED_HOSTS:
                    raise NoticeError(f"{url} redirected to unexpected host {final}")
                return resp.read()
        except urllib.error.HTTPError as exc:
            if exc.code in (404, 410):
                raise NoticeError(f"not found (HTTP {exc.code}): {url}") from exc
            last = exc
        except (urllib.error.URLError, TimeoutError, ConnectionError) as exc:
            last = exc
        time.sleep(1.5 * (attempt + 1))
    raise NoticeError(f"fetch failed after {tries} tries: {url}: {last}")


def raw_urls(repo: str, ref: str, path: str) -> list[str]:
    """Candidate raw URLs for `repo` ('github:o/r' or 'gitlab:host/o/r') at `ref`."""
    kind, _, rest = repo.partition(":")
    quoted = urllib.parse.quote(path, safe="/")
    if kind == "github":
        return [f"https://raw.githubusercontent.com/{rest}/{ref}/{quoted}"]
    if kind == "gitlab":
        host, _, project = rest.partition("/")
        api = (
            f"https://{host}/api/v4/projects/{urllib.parse.quote(project, safe='')}"
            f"/repository/files/{urllib.parse.quote(path, safe='')}/raw?ref={ref}"
        )
        if host == "gitlab.com":
            return [f"https://{host}/{project}/-/raw/{ref}/{quoted}"]
        # Other GitLab hosts put bot challenges in front of the web UI; the API is plain.
        return [api]
    raise NoticeError(f"unknown repo kind: {repo}")


def fetch_text(repos: list[str], ref: str, path: str) -> tuple[str, str, str]:
    """Return (text, url, sha256 of bytes) from the first repo that serves `path`."""
    errors = []
    for repo in repos:
        for url in raw_urls(repo, ref, path):
            try:
                data = http_get(url)
            except NoticeError as exc:
                errors.append(str(exc))
                continue
            head = data[:512].lstrip().lower()
            if head.startswith(b"<!doctype html") or head.startswith(b"<html"):
                errors.append(f"HTML instead of text (bot challenge or error page): {url}")
                continue
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError:
                errors.append(f"not valid UTF-8: {url}")
                continue
            return text, url, hashlib.sha256(data).hexdigest()
    raise NoticeError("; ".join(errors))


def normalize(text: str) -> str:
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    return text.rstrip("\n") + "\n"


def extract_block(text: str, spec: dict, where: str) -> str:
    lines = text.splitlines()
    start = next((i for i, ln in enumerate(lines) if re.search(spec["start"], ln)), None)
    if start is None:
        raise NoticeError(f"{where}: extract start /{spec['start']}/ not found")
    end = next((i for i in range(start, len(lines)) if re.search(spec["end"], lines[i])), None)
    if end is None:
        raise NoticeError(f"{where}: extract end /{spec['end']}/ not found")
    out = []
    for ln in lines[start : end + 1]:
        if ln.strip() in ("/*", "*/"):
            continue
        if spec.get("strip"):
            ln = re.sub(spec["strip"], "", ln)
        out.append(ln.rstrip())
    return "\n".join(out)


# ---------------------------------------------------------------------------
# Workspace parsing
# ---------------------------------------------------------------------------


def strip_comments(text: str) -> str:
    lines = []
    for ln in text.splitlines():
        if ln.lstrip().startswith("#"):
            lines.append("")
        else:
            lines.append(re.sub(r"\s+#[^\"']*$", "", ln))
    return "\n".join(lines)


def constants(text: str) -> dict[str, str]:
    return dict(re.findall(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"([^"]*)"\s*$', text, re.M))


def find_block(text: str, anchor, where: str) -> str:
    pattern = anchor["re"] if isinstance(anchor, dict) else rf'name\s*=\s*"{re.escape(anchor)}"'
    matches = list(re.finditer(pattern, text))
    if len(matches) != 1:
        raise NoticeError(f"{where}: anchor /{pattern}/ matched {len(matches)} times, need 1")
    pos = matches[0].start()
    depth, start = 0, None
    for i in range(pos - 1, -1, -1):
        ch = text[i]
        if ch == ")":
            depth += 1
        elif ch == "(":
            if depth == 0:
                start = i
                break
            depth -= 1
    if start is None:
        raise NoticeError(f"{where}: no enclosing call for anchor")
    depth = 0
    for j in range(start, len(text)):
        if text[j] == "(":
            depth += 1
        elif text[j] == ")":
            depth -= 1
            if depth == 0:
                return text[start : j + 1]
    raise NoticeError(f"{where}: unterminated call")


def substitute(value: str, kwargs: str | None, consts: dict[str, str], where: str) -> str:
    if not kwargs:
        return value
    for key, ident in re.findall(r"(\w+)\s*=\s*(\w+)", kwargs):
        if ident not in consts:
            raise NoticeError(f"{where}: constant {ident} not defined in workspace file")
        value = value.replace("{" + key + "}", consts[ident])
    return value


def parse_block(block: str, consts: dict[str, str], where: str) -> dict:
    urls = []
    for url, kwargs in re.findall(r'"(https?://[^"]+)"(?:\.format\(([^)]*)\))?', block):
        url = substitute(url, kwargs, consts, where)
        if not any(m in url for m in MIRROR_MARKERS):
            urls.append(url)
    if not urls:
        raise NoticeError(f"{where}: no canonical archive URL in block")
    strip = re.search(r'strip_prefix\s*=\s*"([^"]+)"(?:\.format\(([^)]*)\))?', block)
    strip_prefix = substitute(strip.group(1), strip.group(2), consts, where) if strip else ""
    patches = sorted(set(re.findall(r'"(//[^"]+\.patch)"', block)))
    return {"archive": urls[0], "strip_prefix": strip_prefix, "patches": patches}


ARCHIVE_PATTERNS = [
    # https://github.com/o/r/archive/refs/tags/TAG.tar.gz | .../archive/SHA.zip
    (re.compile(r"^https://github\.com/([^/]+/[^/]+)/archive/(?:refs/tags/)?([^/]+?)\.(?:tar\.gz|zip)$"), "github"),
    # https://github.com/o/r/archive/SHA/name-SHA.tar.gz
    (re.compile(r"^https://github\.com/([^/]+/[^/]+)/archive/([^/]+)/[^/]+\.(?:tar\.gz|zip)$"), "github"),
    # https://gitlab.com/o/r/-/archive/SHA/name-SHA.tar.gz (and other GitLab hosts)
    (re.compile(r"^https://(gitlab[^/]*)/([^/]+/[^/]+)/-/archive/([^/]+)/[^/]+\.tar\.gz$"), "gitlab"),
]


def pin_from_archive(url: str, where: str) -> dict:
    for pattern, kind in ARCHIVE_PATTERNS:
        m = pattern.match(url)
        if not m:
            continue
        if kind == "github":
            repo, ref = f"github:{m.group(1)}", m.group(2)
            return {"repo": repo, "ref": ref, "tree": f"https://github.com/{m.group(1)}/tree/{ref}"}
        host, project, ref = m.groups()
        return {
            "repo": f"gitlab:{host}/{project}",
            "ref": ref,
            "tree": f"https://{host}/{project}/-/tree/{ref}",
        }
    raise NoticeError(f"{where}: cannot derive repo and ref from archive URL {url}")


def repo_tree_url(repo: str, ref: str) -> str:
    kind, _, rest = repo.partition(":")
    if kind == "github":
        return f"https://github.com/{rest}/tree/{ref}"
    host, _, project = rest.partition("/")
    return f"https://{host}/{project}/-/tree/{ref}"


# ---------------------------------------------------------------------------
# Resolution
# ---------------------------------------------------------------------------

_cache: dict[str, str] = {}


def cached_text(repos: list[str], ref: str, path: str) -> str:
    key = f"{repos}@{ref}:{path}"
    if key not in _cache:
        _cache[key] = fetch_text(repos, ref, path)[0]
    return _cache[key]


def resolve(rev: str) -> dict[str, dict]:
    """Resolve every component's pin. Returns {name: pin dict}."""
    pins: dict[str, dict] = {}
    by_name = {c["name"]: c for c in COMPONENTS}
    if len(by_name) != len(COMPONENTS):
        raise NoticeError("duplicate component names in COMPONENTS")

    def pin_workspace(comp: dict, repos: list[str], ref: str, path: str) -> dict:
        where = f"{comp['name']} ({path})"
        text = strip_comments(cached_text(repos, ref, path))
        block = find_block(text, comp["anchor"], where)
        info = parse_block(block, constants(text), where)
        override = comp.get("source")
        if not override:
            pin = pin_from_archive(info["archive"], where)
            pin.update(archive=info["archive"], patches=info["patches"], ws=path)
        else:
            m = re.fullmatch(override["ref_from_strip_prefix"], info["strip_prefix"])
            if not m:
                raise NoticeError(f"{where}: strip_prefix {info['strip_prefix']!r} did not match override")
            ref_value = override["ref_fmt"].format(m.group(1))
            pin = {
                "repo": override["repo"],
                "ref": ref_value,
                "tree": info["archive"],
                "archive": info["archive"],
                "patches": info["patches"],
                "ws": path,
                "license_from": repo_tree_url(override["repo"], ref_value),
            }
        return pin

    # Pass 1: components pinned by OpenXLA files, or by OpenXLA itself.
    for comp in COMPONENTS:
        if "fixed" in comp:
            pins[comp["name"]] = {
                "repo": comp["fixed"],
                "ref": rev,
                "tree": repo_tree_url(comp["fixed"], rev),
                "archive": None,
                "patches": [],
                "ws": None,
            }
        elif comp.get("ws", ("",))[0] == "xla":
            pins[comp["name"]] = pin_workspace(comp, [OPENXLA_REPO], rev, comp["ws"][1])

    # Pass 2: pinned by another component's source (gRPC deps file).
    for comp in COMPONENTS:
        if comp.get("ws", ("",))[0] == "component":
            _, parent, path = comp["ws"]
            parent_pin = pins[parent]
            pins[comp["name"]] = pin_workspace(comp, [parent_pin["repo"]], parent_pin["ref"], path)

    # Pass 3: version taken from a constant in a pinned source file.
    for comp in COMPONENTS:
        derive = comp.get("derive")
        if not derive:
            continue
        parent_pin = pins[derive["from"]]
        where = f"{comp['name']} ({derive['path']})"
        text = cached_text([parent_pin["repo"]], parent_pin["ref"], derive["path"])
        m = re.search(derive["regex"], text)
        if not m:
            raise NoticeError(f"{where}: version constant not found")
        num = int(m.group(1))
        ref = f"{num // 10000}.{(num // 100) % 100}.{num % 100}"
        pins[comp["name"]] = {
            "repo": derive["repo"],
            "ref": ref,
            "tree": repo_tree_url(derive["repo"], ref),
            "archive": None,
            "patches": [],
            "ws": f"{derive['from']}:{derive['path']}",
        }
    missing = [c["name"] for c in COMPONENTS if c["name"] not in pins]
    if missing:
        raise NoticeError(f"unresolved components: {missing}")
    return pins


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

RULE = "=" * 80
THIN = "-" * 80


def read_xla_version() -> str:
    m = re.search(r'@version\s+"([^"]+)"', MIX_EXS.read_text())
    if not m:
        raise NoticeError(f"cannot read the xla version from {MIX_EXS}")
    return m.group(1)


def read_makefile_rev() -> str:
    m = re.search(r"^OPENXLA_GIT_REV\s*\?=\s*([0-9a-f]{40})\b", MAKEFILE.read_text(), re.M)
    if not m:
        raise NoticeError(f"cannot read OPENXLA_GIT_REV from {MAKEFILE}")
    return m.group(1)


def render(rev: str, xla_version: str) -> str:
    pins = resolve(rev)
    out = [
        f"Third-party notices for libxla_extension.so (elixir-nx/xla {xla_version}), generated by {GENERATOR_PATH}",
        f"Source: https://github.com/openxla/xla@{rev}",
        "",
        "libxla_extension.so is built from OpenXLA at the revision above (CPU target) and",
        "statically links the components below. Each section gives the component, the",
        "pinned source, the SPDX licence and the full licence or notice text, fetched",
        "from the pinned commit or tag. Where a component offers a choice of licences,",
        "the one noted for that component is the one relied on.",
        "",
        "Components:",
    ]
    comps = sorted(COMPONENTS, key=lambda c: (c["name"].casefold(), c["name"]))
    for comp in comps:
        out.append(f"  - {comp['name']}: {comp['spdx']}")

    for comp in comps:
        pin = pins[comp["name"]]
        license_repos = [pin["repo"]] if "license_from" not in pin else [comp["source"]["repo"]]
        if comp.get("mirror"):
            license_repos.append(comp["mirror"])
        out += ["", RULE, comp["name"], RULE]
        out.append(f"Source: {pin['tree']}")
        out.append(f"Pinned version: {pin['ref']}")
        if pin["archive"]:
            out.append(f"Pinned archive: {pin['archive']}")
        if pin["ws"]:
            out.append(f"Pinned by: {pin['ws']}")
        out.append(f"SPDX-License-Identifier: {comp['spdx']}")
        if "license_from" in pin:
            out.append(f"Licence text read from: {pin['license_from']}")
        if pin["patches"]:
            out.append("Patches applied by OpenXLA: " + ", ".join(pin["patches"]))
        if comp.get("mpl"):
            patched = "with the patches listed above" if pin["patches"] else "unmodified, no patches applied"
            out.append(
                "MPL-2.0 source availability: the exact Eigen source used to build this "
                f"library ({patched}) is available at {pin['tree']}"
            )
            if pin["archive"]:
                out.append(f"  (archive: {pin['archive']})")
        if comp.get("note"):
            out.append(f"Note: {comp['note']}")

        for spec in comp["files"]:
            text, url, digest = fetch_text(license_repos, pin["ref"], spec["path"])
            where = f"{comp['name']}: {spec['path']}"
            if len(text.strip()) < 200:
                raise NoticeError(f"{where}: suspiciously short ({len(text)} bytes)")
            if not re.search(spec["expect"], text, re.I):
                raise NoticeError(f"{where}: expected marker /{spec['expect']}/ not found in {url}")
            if spec.get("extract"):
                text = extract_block(text, spec["extract"], where)
                if not re.search(spec["expect"], text, re.I):
                    raise NoticeError(f"{where}: marker missing after extraction")
            out += ["", THIN, f"{spec['path']}  (sha256 of fetched file: {digest})"]
            out.append(f"Fetched from: {url}")
            if spec.get("extract"):
                out.append("Excerpt: inline notice cut from the source file above.")
            if spec.get("why"):
                out.append(f"Why: {spec['why']}")
            out += [THIN, normalize(text).rstrip("\n")]
    return "\n".join(out) + "\n"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("rev", nargs="?", help="OpenXLA revision (default: OPENXLA_GIT_REV in deps/xla/Makefile)")
    parser.add_argument("--xla-version", help="elixir-nx/xla version (default: deps/xla/mix.exs)")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true", help="compare with the existing output instead of writing")
    args = parser.parse_args(argv)

    try:
        rev = args.rev or read_makefile_rev()
        if not re.fullmatch(r"[0-9a-f]{40}", rev):
            raise NoticeError(f"revision must be a full 40-character commit SHA: {rev}")
        xla_version = args.xla_version or read_xla_version()
        text = render(rev, xla_version)
    except NoticeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.check:
        current = args.output.read_text() if args.output.exists() else None
        if current != text:
            print(f"{args.output} is stale; rerun {GENERATOR_PATH}", file=sys.stderr)
            return 1
        print(f"{args.output} is up to date")
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    print(f"wrote {args.output} ({len(text.encode('utf-8'))} bytes, {len(COMPONENTS)} components)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
