#!/usr/bin/env bash
# Import the signed packages from a signing handoff folder into release/signed/ and write
# release/signed/handoff-<build-only run id>.json, which pins each file by sha256 and size.
# A module/version is signed once (append-only). Stage only; no commit.
#   scripts/import-signed-packages.sh <handoff dir> <offline | field-release-environment>
# Expects <handoff dir>/signed/<name>-<version>.lgx for all four catalogued modules, signed from
# <handoff dir>/unsigned/ (the reviewed build-only packages). With lgx on PATH, it runs the full
# check (signature, DID, exact manifest). Without it, validate-repo.yml runs that check on push,
# and the publish gate runs it again.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
handoff="${1:?usage: scripts/import-signed-packages.sh <handoff dir> <offline|field-release-environment>}"
method="${2:?say how the packages were signed: offline | field-release-environment}"
die() { echo "STOP: $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
[[ "$method" == offline || "$method" == field-release-environment ]] || die "method must be offline or field-release-environment"
prov=release/expected/provenance.json
[[ -f "$prov" ]] || die "record and commit the build-only manifests first"
run="$(jq -r .runId "$prov")"
record="release/signed/handoff-$run.json"
[[ ! -e "$record" ]] || die "$record exists; this build-only run is already signed"
[[ -z "$(git status --porcelain -- release/expected)" ]] || die "commit release/expected/ before importing"
cmp -s "$handoff/provenance.json" "$prov" || die "the handoff was prepared from another build-only run"
did="$(jq -r .expectedSignerDid field-release.json)"
[[ "$(cat "$handoff/EXPECTED_DID")" == "$did" ]] || die "the handoff expects another DID"

mkdir -p release/signed
entries=()
for m in $(jq -r '.catalogued[] | "\(.name)-\(.version)"' field-release.json); do
  src="$handoff/signed/$m.lgx"
  [[ -s "$src" ]] || die "missing $src"
  [[ ! -e "release/signed/$m.lgx" ]] || die "$m is already signed (append-only); a new signature needs a new version"
  [[ "$(sha "$handoff/unsigned/$m.lgx")" == "$(jq -r --arg m "$m" '.unsignedSha256[$m]' "$prov")" ]] \
    || die "$m: the handoff's unsigned package is not the reviewed one"
  [[ "$(sha "$src")" != "$(jq -r --arg m "$m" '.unsignedSha256[$m]' "$prov")" ]] || die "$m: the signed file is the unsigned package"
  cp "$src" "release/signed/$m.lgx"
  entries+=("$(jq -n --arg m "$m" --arg sha "$(sha "release/signed/$m.lgx")" \
      --arg size "$(wc -c < "release/signed/$m.lgx" | tr -d ' ')" --arg u "$(jq -r --arg m "$m" '.unsignedSha256[$m]' "$prov")" \
      --arg did "$did" --slurpfile fr field-release.json \
      '($fr[0].catalogued[] | select("\(.name)-\(.version)" == $m)) as $c
       | {name: $c.name, version: $c.version, file: "release/signed/\($m).lgx",
          sha256: $sha, size: ($size | tonumber), unsignedSha256: $u, signerDid: $did}')")
done
printf '%s\n' "${entries[@]}" | jq -s -S --arg method "$method" --arg run "$run" \
  '{schemaVersion: 1, method: $method, buildOnlyRunId: $run, packages: .}' > "$record"
git add release/signed
if command -v lgx >/dev/null; then bash scripts/check-signed-packages.sh --require
else echo "lgx not on PATH: signature, DID and manifest checks run in validate-repo.yml on push and again in the publish gate"; fi
git status --short release/signed
echo "Review, then commit release/signed/ alone."
