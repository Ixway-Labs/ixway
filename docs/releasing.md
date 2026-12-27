# Releasing

Ixway releases on demand. A maintainer decides when to release, then
dispatches three workflows in order: **Prepare release**, **Release
candidate** and **Promote**. Nothing in the release path runs on a schedule.
Two scheduled jobs keep the image's security inputs fresh between releases:
the weekly **Release image scan** and **Refresh Wolfi inputs**. Neither
publishes anything.

The release workflows run only on `main` and only while the repository
variable `IXWAY_RELEASE_TRAIN_ENABLED` is `true`. Set it to `false` to pause
publication. The scan and the Wolfi refresh ignore that variable.

The public image package, `ghcr.io/ixway-labs/ixway`, holds promoted releases
and nothing else. Candidate builds and their staging outputs go to the private
`ghcr.io/ixway-labs/ixway-candidates`, and only Promote writes the public
package. See [packages and tags](#tags-and-signatures).

## Versions

A release is `YEAR.MONTH.NUMBER` in UTC, for example `2026.12.1` for the first
release of December 2026 and `2027.1.3` for the third of January 2027. `NUMBER`
counts from 1 within the month. Months and numbers are not zero-padded:
`2027.01.1` is not valid SemVer, and Mix refuses a version that isn't.

A candidate build of a release is `YEAR.MONTH.NUMBER-rc.N`. Every build of the
same prepared release gets the next `N`. The version embedded in a candidate's
image is the plain release version, so promotion only retags the same bytes.

`mix ixway.release.version` names and checks versions:

```sh
mix ixway.release.version --release --date 2026-12-15 --number 1   # 2026.12.1
mix ixway.release.version --promote 2026.12.1-rc.2                 # 2026.12.1
```

## Cut a release

1. **Prepare release.** Dispatch it on `main`. It runs
   `scripts/prepare_release.py --prepare`, which picks the next number for the
   current month from the release tags and changelog. It stamps that version
   into `mix.exs`, the local container defaults and the image tag in
   `deploy/.env.example`, and moves the changelog's
   `## Unreleased` notes under a new `## YEAR.MONTH.NUMBER` heading with a
   comparison link. The bot opens a `chore(release): prepare vVERSION` PR and
   merges it once the required checks pass. If it times out, merge the PR by
   hand. A version that is prepared but not yet released is reused. Run
   Prepare release again only after promotion.

   Without the bot credential, run `python3 scripts/prepare_release.py
   --prepare` on a branch, commit the result with a sign-off and merge it
   through a PR.

2. **Release candidate** (`.github/workflows/nightly.yml`). Once the prepare
   commit is on `main` and main's push CI is green, dispatch it on `main`. It:
   - checks that `main` is green and that the checked-in version is prepared
     and not yet released;
   - refuses while `CHANGELOG.md` has notes under `## Unreleased`. Move notes
     merged after Prepare under the prepared version first, so its section
     lists everything the release ships;
   - runs the distributed tests, the System One gate, the harness-timing check
     and the CI-profile overhead ratchet;
   - packages and install-tests the SDKs;
   - builds both native platforms from the signed Wolfi locks, exercises the
     packaged release and its workload campaign, and scans each exact index
     with Grype. A high or critical finding fails the build.

   The publishing job runs in the `ixway-release` environment. It assembles
   the two platform indexes, signs the result with Cosign and records
   `vVERSION-rc.N` as an annotated Git tag carrying the image digest, the SDK
   digest and the GitHub Actions archive ID. The private candidates package
   gets the same `VERSION-rc.N` and `sdk-VERSION-rc.N` tags. Nothing from a
   candidate build reaches the public package. To build another candidate
   after a fix lands, dispatch it again.

3. **Promote.** Dispatch it with `candidate_tag=vVERSION-rc.N`. It reruns the
   full source gate on the candidate's commit: `mix precommit`, a clean
   worktree check, the distributed tests, the System One gate, the overhead
   ratchet and Dialyzer. It verifies the candidate's signature and checks that
   the SDK bundle matches the archived, tested bytes. It then copies the
   candidate's index and SDK bundle into the public package by digest. The
   index brings its platform manifests and their SBOM and provenance
   attestations, and the unchanged digests show the public bytes are the
   tested ones. Promote signs that digest with Cosign, with the release
   receipt as annotations, and publishes:
   - annotated Git tag `vVERSION` on the prepared release commit, with the
     digests in its trailers;
   - registry tags `VERSION` and `sdk-VERSION`, both immutable;
   - registry tag `latest`, moved to this release;
   - a GitHub Release for `vVERSION`. It records the changelog section, the
     index and platform digests, the SDK bundle, the verification command and
     the previous release to roll back to.

   The SDK archive from the candidate run expires after 14 days, so promote
   within 14 days of the candidate build or build a new candidate.

A failed release step changes nothing public. Fix the cause and dispatch
again. Publication is idempotent for the same digest and refuses to move an
immutable tag to different bytes.

To roll back, deploy the previous release's version tag or digest, subject to
database migration compatibility. Each GitHub Release names the previous
release's digest. To ship a fix, cut the next release. There is no separate
hotfix branch or patch number.

## Tags and signatures

| Package | Tag | Moves? | Meaning |
|---|---|---|---|
| `ixway` (public) | `YEAR.MONTH.NUMBER` | Never | A promoted release |
| `ixway` (public) | `latest` | Each promotion | The newest promoted release |
| `ixway` (public) | `sdk-YEAR.MONTH.NUMBER` | Never | The release's SDK bundle |
| `ixway` (public) | `sha256-…` | On each signature | Cosign signatures of a release digest |
| `ixway-candidates` (private) | `YEAR.MONTH.NUMBER-rc.N` and `sdk-…-rc.N` | Never | A candidate build and its SDK bundle |
| `ixway-candidates` (private) | `stage-…` | Never | One run's staging outputs |

Pin a version tag or a digest for reproducible deployments. No workflow
deletes candidates, so a deployment pinned to a candidate digest keeps pulling
it until a maintainer prunes old candidates from the candidates package by
hand. Releases are never deleted.

GHCR applies visibility to a whole package, not to tags, and creates every
new package private. Before you make `ixway` public, check that it holds
nothing but release versions and their signatures: earlier builds pushed
there would become public with it. `scripts/verify_release.py` checks this.
Make `ixway` public once, in its package settings, and leave
`ixway-candidates` private.

A release is an annotated Git tag `vVERSION` and a Cosign-signed image and
receipt, all bound to the prepared release commit: the commit on `main` that
carries the version Prepare release stamped, from which the candidate was
built. The tag is annotated, not signed; it names that commit and records the
digests in its trailers. The Cosign signature on the image carries the
receipt as annotations: the release kind and version, the commit (`source`),
the tag object, the SDK digest and the publishing workflow run.

Both Cosign signatures use GitHub's OIDC identity for the workflow in this
repository. The candidate build is signed as `nightly.yml`, and that signature
stays with the candidate in the private package. The release is signed as
`promote.yml` in the public package. The identity names the repository and
workflow, not the repository's history, so also pin `source` to the commit of
the release's Git tag. To verify a release:

```sh
commit=$(git ls-remote https://github.com/Ixway-Labs/ixway 'refs/tags/v2026.12.1^{}' | cut -f1)
cosign verify ghcr.io/ixway-labs/ixway:2026.12.1 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/Ixway-Labs/ixway/.github/workflows/promote.yml@refs/heads/main \
  -a kind=release -a version=2026.12.1 -a source="$commit"
```

Each release's GitHub Release prints this command with its digest and commit
filled in.

The workflows build every identity from `github.repository`, so a renamed or
transferred repository signs as itself. Renaming `nightly.yml` changes the
candidate identity that Promote verifies. Treat a rename as a release-process
change: update Promote and these docs in the same change.

## Verify a release

`scripts/verify_release.py` checks a published release the way a new user
meets it: with no registry login. It needs Python 3.11 or later, Git, ORAS,
Cosign and Docker. It gives every tool an empty registry configuration and
home directory, and withholds token variables:

```sh
python3 scripts/verify_release.py 2026.12.1 --expect-latest --record release-2026.12.1.json
```

It resolves the public Git tag and the image tag, checks that the index holds
exactly the amd64 and arm64 manifests with their SBOM and provenance, and
checks the image labels against the tag's commit. It then verifies the
release signature with `source` pinned and the SDK bundle's checksums. It
also checks that the public package holds only release tags and that the
private packages beside it refuse anonymous reads. Finally it pulls both
platforms by tag and by digest, and checks the shipped license files and
release version on the host's own platform. Run it on an amd64 and an arm64
host to cover both.

Each check prints PASS, FAIL or SKIP, and the script exits non-zero if any
fails. `--record` writes what it verified as JSON, the evidence to keep with
the release. `--digest` pins the expected index digest, `--skip-docker` skips
the pulls on a host without Docker, and `--run-platform` chooses the platform
for the file checks.

## SDK packages

The SDKs ship as an OCI artifact beside the image, not through Hex, PyPI or
npm. The signed index records the bundle's digest in its
`org.ixway.sdk.digest` annotation:

```sh
oras pull ghcr.io/ixway-labs/ixway@SDK_DIGEST
sha256sum -c SHA256SUMS
```

Each SDK keeps its own declared version inside the bundle.

## Security freshness between releases

- **Refresh Wolfi inputs** runs weekly. It resolves the current Wolfi packages
  and OTP patch for both architectures, and opens a
  `build: refresh locked Wolfi packages and OTP` PR when the locks change.
  Packages pinned in `deploy/wolfi/*.yaml` stay at their pin until someone
  removes it; OpenSSL is pinned until 4.0.5 is released. Before merging, dispatch **Release image scan** on that PR's branch to
  qualify the new locks natively.
- **Release image scan** runs weekly on `main`, and on dispatch on any branch.
  It builds the release image for amd64, or for both architectures when
  `arm64` is selected. It runs the same packaged-runtime checks, SBOM and
  provenance checks, Grype scan and workload campaign as a candidate. It never
  logs in to a registry. A failure means the next release would fail the same
  way: fix it, or refresh the inputs, before cutting one.
- When a finding has no fixed package yet and is reviewed as not applicable to
  the image, the maintainers can record a scan exception in
  `deploy/wolfi/scan-exceptions.json`. Each entry names one advisory and one
  package, its reviewers and reasons, and an expiry at most 30 days after the
  review. It suppresses only Grype's CPE-based match. Every image build fails
  once an entry has expired. Remove the entry when the locks pick up a fixed
  package or Wolfi's security data records the fix.
- Dependabot proposes Mix, Docker and Actions updates on its own schedule. The
  Mix pull request covers the gateway and the Elixir SDK. Nothing proposes
  updates for the SDK's npm and Python manifests.

## Optional AWS staging qualification

Promote can also require external evidence from an AWS staging campaign for
the exact candidate. It's off by default, and the first public
releases don't use it. To require it, dispatch Promote with
`aws_qualification=true` and the campaign's `qualification_invocation`. The
`ixway-release` environment must then define `QUALIFICATION_READ_ROLE_ARN`,
`QUALIFICATION_AWS_REGION`, `QUALIFICATION_AWS_ACCOUNT_ID`,
`QUALIFICATION_BUCKET`, `QUALIFICATION_EXPECTED_JSON` and
`QUALIFICATION_TRUST_JSON`.

`scripts/check-release-qualification` verifies the signed bundle against the
independently pinned source, image digest and policy. Missing, failed,
expired or mismatched evidence stops the promotion. The campaign that
produces the bundle runs outside this repository; the verifier needs only the
bundle.
