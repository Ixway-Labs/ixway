#!/usr/bin/env bash
# Regenerates the third-party license notices for the Rust binaries that ship in
# the container image:
#
#   rel/notices/tokenizers/RUST-THIRD-PARTY.txt    tokenizers (Hex) NIF
#   rel/notices/mdex_native/RUST-THIRD-PARTY.txt   mdex_native (Hex) NIF
#   deploy/notices/codex/THIRD-PARTY.txt           OpenAI Codex CLI release binary
#
# Usage: scripts/native-notices/rust.sh [tokenizers|mdex_native|codex ...]
#
# Needs only Docker, curl-in-container and a host python3. cargo-about runs in a
# pinned rust image against each binary's own Cargo.lock (`--locked`: nothing is
# updated). The output is deterministic: no timestamps, sorted by cargo-about.
# Re-run after bumping the tokenizers/mdex_native Hex package or the Codex tag in
# the Dockerfile, and review the diff.
#
# Mechanics:
#   - about.toml / about.hbs: cargo-about configuration and handlebars template.
#   - This script prepends the machine-checkable header and appends two sections
#     cargo-about cannot produce: crates whose package ships no license file, and
#     licenses of C/C++ code that `-sys` crates vendor (BUNDLED below).
#   - Downloads (cargo-about, crates, the Codex checkout) are cached outside the
#     repository in $IXWAY_NOTICES_CACHE (default ~/.cache/ixway-native-notices).
#     Keep it under $HOME: Colima does not mount /private/tmp.
set -euo pipefail

# ---- pins ------------------------------------------------------------------
RUST_IMAGE='rust@sha256:e6f2cff35d0f309acf8433b4f05878ed77092602c5065cc81801177da0bb3a9c' # rust:1.99.1-bookworm
RUST_TOOLCHAIN='1.99.1' # also the channel in codex-rs/rust-toolchain.toml at the tag
CARGO_ABOUT_VERSION='0.9.3'
CARGO_ABOUT_SHA256_AARCH64='eb4d9ff6ebd2518152a8308729431a04b3836e71d2bd5ead7aea69f91a71162e'
CARGO_ABOUT_SHA256_X86_64='3ad1e94ea1e63d69d1961f4fb15ccbbe9575d906111f96d2cb4dce6df48f71b4'
CODEX_REPO='https://github.com/openai/codex'
CODEX_TAG='rust-v0.172.0'
CODEX_COMMIT='3d86e43b075adeba2193ec5c22ac92f55afd82e6'

# Targets whose dependency graph is documented. NIFs load on linux-gnu; the
# Codex release asset is the static musl build.
GNU_TARGETS='x86_64-unknown-linux-gnu,aarch64-unknown-linux-gnu'
MUSL_TARGETS='x86_64-unknown-linux-musl,aarch64-unknown-linux-musl'

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
cache="${IXWAY_NOTICES_CACHE:-$HOME/.cache/ixway-native-notices}"

# ---- inside the container ----------------------------------------------------
if [ "${1:-}" = "--in-container" ]; then
  name="$2"
  export CARGO_HOME=/work/cargo RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
  export CARGO_TERM_COLOR=never CARGO_NET_GIT_FETCH_WITH_CLI=true
  bin=/work/bin/cargo-about-$CARGO_ABOUT_VERSION
  if [ ! -x "$bin" ]; then
    case "$(uname -m)" in
      aarch64) arch=aarch64; sum=$CARGO_ABOUT_SHA256_AARCH64 ;;
      x86_64) arch=x86_64; sum=$CARGO_ABOUT_SHA256_X86_64 ;;
      *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
    esac
    tgz=cargo-about-$CARGO_ABOUT_VERSION-$arch-unknown-linux-musl.tar.gz
    mkdir -p /work/bin /tmp/ca
    curl -fsSL -o "/tmp/ca/$tgz" \
      "https://github.com/EmbarkStudios/cargo-about/releases/download/$CARGO_ABOUT_VERSION/$tgz"
    echo "$sum  /tmp/ca/$tgz" | sha256sum -c - >&2
    tar -xzf "/tmp/ca/$tgz" -C /tmp/ca --strip-components=1 "cargo-about-$CARGO_ABOUT_VERSION-$arch-unknown-linux-musl/cargo-about"
    install -m 755 /tmp/ca/cargo-about "$bin"
  fi

  scratch=/tmp/scratch
  rm -rf "$scratch"; mkdir -p "$scratch" /work/out
  features=()
  case "$name" in
    tokenizers)
      cp -R /repo/deps/tokenizers/native/ex_tokenizers "$scratch/crate"
      root="$scratch/crate"; manifest="$root/Cargo.toml"; targets=$GNU_TARGETS ;;
    mdex_native)
      cp -R /repo/deps/mdex_native/native/mdex_native_nif "$scratch/crate"
      root="$scratch/crate"; manifest="$root/Cargo.toml"; targets=$GNU_TARGETS
      # The precompiled artifact is built with default_features: false and
      # features: ["nif_version_2_15"] (lib/mdex_native/native.ex, with no
      # :syntax_highlighter configured), which is also the crate default.
      features=(--no-default-features --features nif_version_2_15) ;;
    codex)
      src=/work/src/codex
      if [ "$(git -C "$src" rev-parse HEAD 2>/dev/null || true)" != "$CODEX_COMMIT" ]; then
        rm -rf "$src"; mkdir -p /work/src
        git clone -q --depth 1 --branch "$CODEX_TAG" "$CODEX_REPO.git" "$src" 2>/dev/null
      fi
      [ "$(git -C "$src" rev-parse HEAD)" = "$CODEX_COMMIT" ] \
        || { echo "$CODEX_TAG is not $CODEX_COMMIT" >&2; exit 1; }
      cp -R "$src/codex-rs" "$scratch/crate"
      # The tag stamps the release version into [workspace.package] but leaves
      # the first-party entries of Cargo.lock at 0.0.0, so --locked would fail.
      # Restore the version the lock expects; third-party entries are untouched.
      sed -i '/^\[workspace.package\]/,/^\[/ s/^version = "[^"]*"/version = "0.0.0"/' "$scratch/crate/Cargo.toml"
      root="$scratch/crate"; manifest="$root/cli/Cargo.toml"; targets=$MUSL_TARGETS ;;
    *) echo "unknown target $name" >&2; exit 1 ;;
  esac

  # Mark every first-party (path) package `publish = false` in the scratch copy
  # so about.toml's `private.ignore` leaves only third-party crates.
  find "$root" -name Cargo.toml -not -path '*/target/*' | while read -r f; do
    if grep -q '^\[package\]' "$f" && ! grep -q '^publish[[:space:]]*=' "$f"; then
      sed -i 's/^\[package\]/[package]\npublish = false/' "$f"
    fi
  done
  sha256sum "$root/Cargo.lock" | cut -d' ' -f1 >"/work/out/$name.lock-sha256"

  common=(about generate --locked --fail --manifest-path "$manifest" -c /cfg/about.toml
          "${features[@]}")
  for t in ${targets//,/ }; do common+=(--target "$t"); done
  "$bin" "${common[@]}" /cfg/about.hbs -o "/work/out/$name.body.txt"
  "$bin" "${common[@]}" --format json -o "/work/out/$name.json"

  # Independent crate list (normal + build edges, per target) for the host-side
  # completeness check; cargo-about can drop crates silently.
  : >"/work/out/$name.tree"
  for t in ${targets//,/ }; do
    cargo tree --locked --manifest-path "$manifest" "${features[@]}" --target "$t" \
      -e normal,build --prefix none --format '{p}' >>"/work/out/$name.tree"
  done
  exit 0
fi

# ---- on the host -------------------------------------------------------------
hex_version() { # hex_version <deps dir> -> version from hex_metadata.config
  sed -n 's/.*{<<"version">>,<<"\([^"]*\)">>}.*/\1/p' "$repo/deps/$1/hex_metadata.config"
}

names=("$@")
[ ${#names[@]} -gt 0 ] || names=(tokenizers mdex_native codex)
command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
mkdir -p "$cache/out"

for name in "${names[@]}"; do
  echo "== $name" >&2
  case "$name" in
    tokenizers)  title=tokenizers;  version=$(hex_version tokenizers)
                 source="hex:tokenizers@$version"; targets=$GNU_TARGETS
                 dest="$repo/rel/notices/tokenizers/RUST-THIRD-PARTY.txt" ;;
    mdex_native) title=mdex_native; version=$(hex_version mdex_native)
                 source="hex:mdex_native@$version"; targets=$GNU_TARGETS
                 dest="$repo/rel/notices/mdex_native/RUST-THIRD-PARTY.txt" ;;
    codex)       title=codex; version=${CODEX_TAG#rust-v}
                 source="$CODEX_REPO@$CODEX_TAG"; targets=$MUSL_TARGETS
                 dest="$repo/deploy/notices/codex/THIRD-PARTY.txt" ;;
    *) echo "unknown target $name (tokenizers, mdex_native, codex)" >&2; exit 1 ;;
  esac
  [ -n "$version" ] || { echo "cannot determine $name version" >&2; exit 1; }
  rm -f "$cache/out/$name".*
  docker run --rm \
    -v "$cache:/work" -v "$repo:/repo:ro" -v "$here:/cfg:ro" \
    "$RUST_IMAGE" bash /cfg/rust.sh --in-container "$name"
  mkdir -p "$(dirname "$dest")"
  python3 -I - "$cache" "$name" "$title" "$version" "$source" "$targets" "$dest" \
    "$RUST_IMAGE" "$RUST_TOOLCHAIN" "$CARGO_ABOUT_VERSION" <<'PY'
import glob, json, os, re, sys

cache, name, title, version, source, targets, dest, image, toolchain, about_v = sys.argv[1:]
out = lambda ext: os.path.join(cache, "out", name + ext)
# cargo-about records paths as seen inside the container, where $cache was /work.
host = lambda p: os.path.join(cache, p[len("/work/"):]) if p.startswith("/work/") else p
read = lambda p: open(p, encoding="utf-8", errors="strict").read()

data = json.load(open(out(".json")))
body = read(out(".body.txt"))
lock_sha = read(out(".lock-sha256")).strip()

# -- crate set, and the completeness check against `cargo tree` ------------------
crates = {}
for lic in data["licenses"]:
    for u in lic["used_by"]:
        c = u["crate"]
        crates[(c["name"], c["version"])] = c
tree = set()
for line in read(out(".tree")).splitlines():
    m = re.match(r"^(\S+) v(\S+)((?: \([^)]*\))*)", line)
    if m and not any(p.startswith("(/") for p in re.findall(r" (\([^)]*\))", m.group(3))):
        tree.add((m.group(1), m.group(2)))
# Crates cargo-about drops although cargo resolves them (see about.toml). Each is
# pinned by version so an upgrade is reviewed; its license file is taken from the
# crate source and printed in its own section.
SUPPLEMENTS = {("libbz2-rs-sys", "0.2.5"): ("bzip2-1.0.6", "LICENSE")}
missing = sorted(tree - set(crates) - set(SUPPLEMENTS))
extra = sorted(set(crates) - tree)
if missing or extra:
    sys.exit("%s: cargo-about and cargo tree disagree.\n  missing from notices: %s\n  not in cargo tree: %s\n"
             "  (an unaccepted license in scripts/native-notices/about.toml is the usual cause)"
             % (name, missing, extra))

supplied = []
for (n, v), (spdx, rel) in sorted(SUPPLEMENTS.items()):
    if (n, v) in tree:
        base = glob.glob(os.path.join(cache, "cargo/registry/src/*/%s-%s" % (n, v)))
        if len(base) != 1:
            sys.exit("%s: crate source %s %s not found in the cargo cache" % (name, n, v))
        toml = read(os.path.join(base[0], "Cargo.toml"))
        repo = re.search(r'^repository = "([^"]*)"', toml, re.M)
        supplied.append((n, v, spdx, rel, repo.group(1) if repo else "(none declared)",
                         read(os.path.join(base[0], rel)).strip("\n")))

# -- template output fix-ups: MPL source lines, duplicate crate lines -------------
def mpl_line(m):
    n, v, src, repo = m.group(1), m.group(2), m.group(3), m.group(4)
    if src.startswith("registry+"):
        where = "https://crates.io/crates/%s/%s (archive: https://static.crates.io/crates/%s/%s-%s.crate)" % (n, v, n, n, v)
    else:  # git+<url>?rev=<rev>#<sha>
        url, _, sha = src[4:].partition("#")
        where = "%s (commit %s)" % (url.split("?")[0], sha or url.split("rev=")[-1])
    return "  %s %s: source at %s" % (n, v, where)
body = re.sub(r"^@@MPL@@\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t\n]*)$", mpl_line, body, flags=re.M)
lines, prev = [], None
for ln in body.split("\n"):
    if ln == prev and ln.startswith("  ") and ln.strip():
        continue
    lines.append(ln); prev = ln
body = "\n".join(lines).rstrip("\n") + "\n"

# -- crates whose package ships no license file ------------------------------------
LICENSE_RE = re.compile(r"(?i)^(licen[cs]e|copying|unlicense)")
nofile = []
for (n, v), c in sorted(crates.items()):
    d = os.path.dirname(host(c["manifest_path"]))
    if not any(LICENSE_RE.match(f) for f in os.listdir(d)):
        authors = ", ".join(c.get("authors") or []) or "(none declared)"
        nofile.append((n, v, c["license"], authors, c.get("repository") or "(none declared)"))

# -- licenses of C/C++ and data vendored inside crates -------------------------------
# (crate name, section title, file path inside the crate, optional extraction)
# Verified against onig_sys 69.8.1/69.9.1, esaxx-rs 0.1.10, aws-lc-sys 0.45.0,
# ring 0.17.14, zstd-sys 2.1.2, bzip2-sys 0.1.13, libsqlite3-sys 0.39.1,
# openssl-src 300.6.1, tikv-jemalloc-sys 0.7.1, tree-sitter 0.25.10 and others;
# a missing file aborts the run so an upgrade that moves one is noticed.
BUNDLED = [
    ("onig_sys", "Oniguruma (BSD-2-Clause, K.Kosako)", "oniguruma/COPYING", None),
    ("esaxx-rs", "esa.hxx, enhanced suffix array C++ (MIT, Daisuke Okanohara)", "src/esa.hxx", "comment"),
    ("esaxx-rs", "sais.hxx, SA-IS suffix sorting C++ (MIT, Yuta Mori)", "src/sais.hxx", "comment"),
    ("esaxx-rs", "esaxx.cpp, SA-IS suffix sorting C++ (MIT, Yuta Mori)", "src/esaxx.cpp", "comment"),
    ("aws-lc-sys", "AWS-LC, BoringSSL and OpenSSL-derived code", "aws-lc/LICENSE", None),
    ("aws-lc-sys", "Fiat-Crypto (MIT)", "aws-lc/third_party/fiat/LICENSE", None),
    ("ring", "ring licensing overview", "LICENSE", None),
    ("ring", "ring new code (ISC, Brian Smith)", "LICENSE-other-bits", None),
    ("ring", "code sourced from BoringSSL (Apache-2.0 / ISC)", "LICENSE-BoringSSL", None),
    ("ring", "Fiat-Crypto (MIT)", "third_party/fiat/LICENSE", None),
    ("ring", "once_cell (MIT)", "src/polyfill/once_cell/LICENSE-MIT", None),
    ("zstd-sys", "Zstandard (BSD-3-Clause, Meta Platforms; the crate takes the BSD option)", "zstd/LICENSE", None),
    ("bzip2-sys", "bzip2 and libbzip2 (bzip2-1.0.6, Julian Seward)", "bzip2-1.0.8/LICENSE", None),
    ("libsqlite3-sys", "SQLite (public domain; dedication from sqlite3.c)", "sqlite3/sqlite3.c", "sqlite"),
    ("openssl-src", "OpenSSL (Apache-2.0)", "openssl/LICENSE.txt", None),
    ("tikv-jemalloc-sys", "jemalloc (BSD-2-Clause)", "jemalloc/COPYING", None),
    ("tree-sitter", "ICU Unicode tables (Unicode, Inc.)", "src/unicode/LICENSE", None),
    ("regex-syntax", "Unicode data tables (Unicode, Inc.)", "src/unicode_tables/LICENSE-UNICODE", None),
    ("tracing-core", "spin (MIT)", "src/spin/LICENSE", None),
    ("rust-stemmers", "Snowball stemming algorithms (BSD-3-Clause)", "algorithms/LICENSE", None),
    ("wayland-protocols", "Wayland protocol definitions", "protocols/COPYING", None),
]

def extract(text, how, path):
    if how == "comment":  # first block comment, or leading // lines, markers stripped
        ls = text.split("\n")
        i = next(k for k, l in enumerate(ls) if "/*" in l or l.lstrip().startswith("//"))
        j = next(k for k in range(i, len(ls)) if "*/" in ls[k])
        block = ls[i:j + 1]
        clean = [re.sub(r"^\s*(//)?\s*(/\*+|\*/|\*)?\s?", "", l).rstrip() for l in block]
        return "\n".join(clean).strip("\n")
    if how == "sqlite":
        ls = text.split("\n")
        i = next(k for k, l in enumerate(ls) if "The author disclaims copyright" in l)
        return "\n".join(re.sub(r"^\*\*\s?", "", l).rstrip() for l in ls[i:i + 6])
    return text

bundled = []
for (n, v), c in sorted(crates.items()):
    for cname, ttl, rel, how in BUNDLED:
        if cname != n:
            continue
        p = os.path.join(os.path.dirname(host(c["manifest_path"])), rel)
        if not os.path.isfile(p):
            sys.exit("%s: bundled license %s not found in %s %s" % (name, rel, n, v))
        bundled.append((n, v, ttl, rel, extract(read(p), how, rel).strip("\n")))

# -- assemble -----------------------------------------------------------------------
rule = "=" * 80
o = []
o.append("Third-party notices for %s %s, generated by scripts/native-notices/rust.sh" % (title, version))
o.append("Source: %s" % source)
o.append("Cargo.lock sha256: %s" % lock_sha)
o.append("Targets: %s" % targets)
o.append("")
o.append("These are the Rust crates compiled into %s, with the license text for each." % title)
o.append("Each license text appears once, followed by the crates it covers. The list is")
o.append("derived from the Cargo.lock above for the targets listed, with default features")
if name == "mdex_native":
    o[-1] = "derived from the Cargo.lock above for the targets listed, with features nif_version_2_15"
o.append("(build-script and proc-macro crates are included). First-party crates are omitted.")
o.append("Generated by cargo-about %s in %s" % (about_v, image))
o.append("(Rust %s). Crates: %d." % (toolchain, len(crates) + len(supplied)))
o.append("")
o.append(body.rstrip("\n"))
o.append("")
if supplied:
    o.append(rule)
    o.append("Crates added by hand")
    o.append("")
    o.append("cargo-about omitted these crates although cargo links them; their license text")
    o.append("is taken from the crate source.")
    o.append("")
    for n, v, spdx, rel, repo, text in supplied:
        o.append(rule)
        o.append("%s %s [%s]" % (n, v, spdx))
        o.append("(repository: %s; file in the crate source: %s)" % (repo, rel))
        o.append("-" * 80)
        o.append("")
        o.append(text)
        o.append("")
o.append(rule)
o.append("Crates that ship no license file")
o.append("")
o.append("The packages below declare their license in Cargo.toml but contain no license")
o.append("file. The standard text of the declared license (as given in the sections above)")
o.append("applies; the copyright holders are those named by the package metadata.")
o.append("")
for n, v, lic, authors, repo in nofile:
    o.append("  %s %s: %s" % (n, v, lic))
    o.append("      authors: %s" % authors)
    o.append("      repository: %s" % repo)
o.append("")
if bundled:
    o.append(rule)
    o.append("Licenses of code bundled inside the crates above")
    o.append("")
    o.append("These crates vendor third-party source whose license is not part of the crate's")
    o.append("own license metadata. Each text below is taken from the crate's source.")
    o.append("")
    for n, v, ttl, rel, text in bundled:
        o.append(rule)
        o.append("%s %s: %s" % (n, v, ttl))
        o.append("(file in the crate source: %s)" % rel)
        o.append("-" * 80)
        o.append("")
        o.append(text)
        o.append("")
with open(dest, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(o).rstrip("\n") + "\n")
print("%s: %d crates, %d bytes -> %s" % (name, len(crates) + len(supplied), os.path.getsize(dest), dest), file=sys.stderr)
print("  no license file: %s" % ", ".join("%s %s" % (n, v) for n, v, *_ in nofile), file=sys.stderr)
PY
done
