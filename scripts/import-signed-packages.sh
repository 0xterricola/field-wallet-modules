#!/usr/bin/env bash
# Import the signed packages from a signing handoff folder into release/signed/, bound to the exact
# reviewed set (release/expected/set.json). Writes release/signed/handoff-set-<set sha256:16>.json,
# which pins each signed file by sha256 and size, with its set-A build-only run and unsigned sha256.
# A module/version is signed once (append-only). Stages only; does not commit.
#   scripts/import-signed-packages.sh <handoff dir> <offline | field-release-environment>
# Expects <handoff dir>/signed/<name>-<version>.lgx for every catalogued module, signed from
# <handoff dir>/unsigned/ (set A of the reviewed set). With lgx on PATH, it runs the full check
# (signature, DID, exact manifest). Without lgx, validate-repo.yml runs that check on push, and the
# publish gate runs it again.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
handoff="${1:?usage: scripts/import-signed-packages.sh <handoff dir> <offline|field-release-environment>}"
method="${2:?say how the packages were signed: offline | field-release-environment}"
die() { echo "STOP: $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
[[ "$method" == offline || "$method" == field-release-environment ]] || die "method must be offline or field-release-environment"
set_f=release/expected/set.json
[[ -f "$set_f" ]] || die "collect, review and commit the build-only set first (scripts/collect-expected-set.sh)"
[[ -z "$(git status --porcelain -- release/expected)" ]] || die "commit release/expected/ before importing"
set_sha="$(sha "$set_f")"
record="release/signed/handoff-set-${set_sha:0:16}.json"
[[ ! -e "$record" ]] || die "$record exists; this set is already signed"
cmp -s "$handoff/set.json" "$set_f" || die "the handoff was prepared from another set"
[[ "$(cat "$handoff/SET_SHA256")" == "$set_sha" ]] || die "the handoff's SET_SHA256 is not this set"
did="$(jq -r .expectedSignerDid field-release.json)"
[[ "$(cat "$handoff/EXPECTED_DID")" == "$did" ]] || die "the handoff expects another DID"
[[ "$(jq -r .signingSet "$set_f")" == A ]] || die "the set must name A as its signing set"

mkdir -p release/signed
entries=()
for m in $(jq -r '.catalogued[] | "\(.name)-\(.version)"' field-release.json); do
  src="$handoff/signed/$m.lgx"
  [[ -s "$src" ]] || die "missing $src"
  [[ ! -e "release/signed/$m.lgx" ]] || die "$m is already signed (append-only); a new signature needs a new version"
  want="$(jq -r --arg m "$m" '.modules[$m].A.unsignedSha256 // empty' "$set_f")"
  [[ -n "$want" ]] || die "$m is not in the set"
  [[ "$(sha "$handoff/unsigned/$m.lgx")" == "$want" ]] || die "$m: the handoff's unsigned package is not set A's"
  [[ "$(sha "$src")" != "$want" ]] || die "$m: the signed file is the unsigned package"
  cp "$src" "release/signed/$m.lgx"
  entries+=("$(jq -n --arg m "$m" --arg sha "$(sha "release/signed/$m.lgx")" \
      --arg size "$(wc -c < "release/signed/$m.lgx" | tr -d ' ')" --arg did "$did" \
      --slurpfile fr field-release.json --slurpfile set "$set_f" \
      '($fr[0].catalogued[] | select("\(.name)-\(.version)" == $m)) as $c | $set[0].modules[$m].A as $a
       | {name: $c.name, version: $c.version, file: "release/signed/\($m).lgx",
          sha256: $sha, size: ($size | tonumber), unsignedSha256: $a.unsignedSha256,
          buildOnlyRunId: $a.runId, buildOnlyArtifactId: $a.artifactId, signerDid: $did}')")
done
printf '%s\n' "${entries[@]}" | jq -s -S --arg method "$method" --arg s "$set_sha" \
  '{schemaVersion: 2, method: $method, expectedSet: {file: "release/expected/set.json", sha256: $s}, packages: .}' > "$record"
git add release/signed
if command -v lgx >/dev/null; then bash scripts/check-signed-packages.sh --require
else echo "lgx not on PATH: signature, DID and manifest checks run in validate-repo.yml on push and again in the publish gate"; fi
git status --short release/signed
echo "Review, then commit release/signed/ alone."
