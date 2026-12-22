#!/usr/bin/env bash
# Check the signing handoffs under release/signed/ (needs `lgx` on PATH and full git history).
# Each build-only run that was signed has one record, release/signed/handoff-<run id>.json, and its
# packages at release/signed/<name>-<version>.lgx. Checks:
#   - every committed signed package is listed exactly once across all records, and pinned there
#     by sha256 and size; a module/version is signed once;
#   - for the CURRENT catalogued versions, the record must come from the reviewed build-only run
#     (release/expected/provenance.json) and be signed from its unsigned packages. Each package must
#     verify, be signed by expectedSignerDid, and carry exactly the reviewed complete manifest;
#   - once committed, no signed package was ever modified, renamed or deleted (append-only).
#   scripts/check-signed-packages.sh            (current versions may be unsigned yet)
#   scripts/check-signed-packages.sh --require  (publish: all four current versions must be signed)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
die() { echo "STOP (signed packages): $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
require="${1:-}"
dir=release/signed
shopt -s nullglob
records=("$dir"/handoff-*.json)
lgxs="$(git ls-files -- "$dir/*.lgx" | sort)"
if (( ${#records[@]} == 0 )); then
  [[ "$require" != --require ]] || die "no signing handoff in $dir"
  [[ -z "$lgxs" ]] || die "signed packages are committed without a handoff record"
  echo "signed packages: none recorded yet"; exit 0
fi
command -v lgx >/dev/null || die "lgx is not on PATH"
[[ "$(git rev-parse --is-shallow-repository)" == false ]] || die "needs full history (fetch-depth: 0)"
did="$(jq -r .expectedSignerDid field-release.json)"

all="$(jq -s -c '[.[] as $r | $r.packages[] | . + {run: $r.buildOnlyRunId}]' "${records[@]}")"
for r in "${records[@]}"; do
  run="$(jq -r .buildOnlyRunId "$r")"
  [[ "$r" == "$dir/handoff-$run.json" ]] || die "$r must be named handoff-<buildOnlyRunId>.json"
  jq -e '.schemaVersion == 1 and (.method == "offline" or .method == "field-release-environment")
    and (.packages | type == "array" and length > 0)' "$r" >/dev/null || die "$r: schemaVersion 1, method offline | field-release-environment, packages"
done
[[ "$(jq -r '.[] | "\(.name)-\(.version)"' <<<"$all" | sort | uniq -d)" == "" ]] || die "a module/version is signed more than once"
[[ "$(jq -r '.[] | .file' <<<"$all" | sort)" == "$lgxs" ]] || die "committed signed packages differ from the handoff records"
while read -r e; do
  f="$(jq -r .file <<<"$e")"; m="$(jq -r '"\(.name)-\(.version)"' <<<"$e")"
  [[ "$f" == "$dir/$m.lgx" ]] || die "$m: file must be $dir/$m.lgx"
  git diff --quiet -- "$f" || die "$m: $f differs from what is staged/committed"
  [[ "$(sha "$f")" == "$(jq -r .sha256 <<<"$e")" ]] || die "$m: sha256 differs from its handoff record"
  [[ "$(wc -c < "$f" | tr -d ' ')" == "$(jq -r .size <<<"$e")" ]] || die "$m: size differs from its handoff record"
done < <(jq -c '.[]' <<<"$all")

# Current catalogued versions: full verification against the reviewed build-only run.
prov=release/expected/provenance.json
current=0
for m in $(jq -r '.catalogued[] | "\(.name)-\(.version)"' field-release.json); do
  e="$(jq -c --arg m "$m" '[.[] | select("\(.name)-\(.version)" == $m)] | .[0] // empty' <<<"$all")"
  if [[ -z "$e" ]]; then
    [[ "$require" != --require ]] || die "publish needs $m signed"
    continue
  fi
  [[ -f "$prov" ]] || die "signed packages without reviewed build-only manifests"
  f="$(jq -r .file <<<"$e")"
  [[ "$(jq -r .run <<<"$e")" == "$(jq -r .runId "$prov")" ]] || die "$m: signed from another build-only run than the reviewed one"
  [[ "$(jq -r .signerDid <<<"$e")" == "$did" ]] || die "$m: the record names another signer"
  [[ "$(jq -r .unsignedSha256 <<<"$e")" == "$(jq -r --arg m "$m" '.unsignedSha256[$m]' "$prov")" ]] \
    || die "$m: not signed from the reviewed build-only package (unsignedSha256 differs from provenance)"
  lgx verify "$f" >/dev/null || die "$m: does not verify"
  sig="$(lgx signature "$f")"
  [[ -n "$sig" ]] || die "$m: carries no signature"
  [[ "$(jq -r '.did // empty' <<<"$sig")" == "$did" ]] || die "$m: not signed by $did"
  [[ "$(lgx manifest "$f" --json | jq -S .)" == "$(jq -S . "release/expected/$m.manifest.json")" ]] \
    || die "$m: signed manifest differs from the reviewed build-only manifest"
  current=$((current + 1))
  echo "signed OK: $m"
done

# Append-only: a signed package, once added, is never modified, renamed or deleted.
changed="$(git log --format= --name-status --diff-filter=MDR -- "$dir/*.lgx" | sort -u)"
[[ -z "$changed" ]] || die "a committed signed package was modified, renamed or deleted: $changed"
echo "signed packages OK: $current/4 current versions by ${did:0:16}…; $(jq length <<<"$all") in total; append-only"
