#!/usr/bin/env bash
# Record the manifests of a successful build-only run of release-field.yml as
# release/expected/*.manifest.json (+ provenance.json), for review and commit, and prepare
# the signing handoff: the exact unsigned packages of that run, checked against the
# sha256 values the run recorded, in a folder OUTSIDE the catalog.
#   scripts/record-expected-manifests.sh <build-only run id> [handoff dir]
# The handoff dir defaults to ~/Documents/Codex/field-signing-handoff-<run id>.
# Read-only on GitHub (gh run view / download). Writes only release/expected/ and the
# handoff dir. No signing, commit or push.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
run="${1:?usage: scripts/record-expected-manifests.sh <build-only run id> [handoff dir]}"
handoff="${2:-$HOME/Documents/Codex/field-signing-handoff-$run}"
repo="$(git remote get-url origin | sed -E 's#^(git@|ssh://git@)?[^:/]*[:/]##; s#\.git$##')"
die() { echo "STOP: $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
[[ ! -e "$handoff" ]] || die "$handoff exists; move it aside first"

info="$(gh run view "$run" --repo "$repo" --json workflowName,event,headBranch,headSha,conclusion,status)"
[[ "$(jq -r .status <<<"$info")" == completed && "$(jq -r .conclusion <<<"$info")" == success ]] || die "run $run did not succeed"
[[ "$(jq -r .workflowName <<<"$info")" == "Field release (official action)" ]] || die "run $run is not release-field.yml"
[[ "$(jq -r .event <<<"$info")" == workflow_dispatch && "$(jq -r .headBranch <<<"$info")" == main ]] || die "run $run is not a main dispatch"
sha="$(jq -r .headSha <<<"$info")"
git merge-base --is-ancestor "$sha" HEAD || die "run $run was made at $sha, which is not in this checkout's history"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
gh run download "$run" --repo "$repo" -n field-expected-manifests -D "$tmp/manifests"
prov="$tmp/manifests/provenance.json"
[[ -f "$prov" ]] || die "the artifact has no provenance.json"
[[ "$(jq -r .mode "$prov")" == build-only && "$(jq -r .module "$prov")" == all ]] || die "run $run was not a build-only run of all modules"
[[ "$(jq -r .catalogCommit "$prov")" == "$sha" && "$(jq -r .runId "$prov")" == "$run" ]] || die "provenance does not match run $run"
[[ "$(jq -r .sourceRevision "$prov")" == "$(jq -r .sourceRevision field-release.json)" ]] || die "run $run built another source revision"

mkdir -p release/expected "$handoff/unsigned" "$handoff/expected" "$handoff/signed"
for m in $(jq -r '.catalogued[] | "\(.name)-\(.version)"' field-release.json); do
  f="$tmp/manifests/$m.manifest.json"
  [[ -f "$f" ]] || die "the artifact has no manifest for $m"
  jq -S . "$f" > "release/expected/$m.manifest.json"
  cp "release/expected/$m.manifest.json" "$handoff/expected/"
  # The exact unsigned package the official action built in this run.
  gh run download "$run" --repo "$repo" -n "$m" -D "$tmp/pkg-$m"
  [[ -f "$tmp/pkg-$m/$m.lgx" ]] || die "run $run has no unsigned package $m.lgx"
  want="$(jq -r --arg m "$m" '.unsignedSha256[$m] // empty' "$prov")"
  got="$(sha "$tmp/pkg-$m/$m.lgx")"
  [[ -n "$want" && "$got" == "$want" ]] || die "$m: downloaded package sha256 $got is not the reviewed $want"
  cp "$tmp/pkg-$m/$m.lgx" "$handoff/unsigned/$m.lgx"
  echo "recorded $m (root $(jq -r '.hashes.root // "?"' "$f"); unsigned sha256 ${got:0:16}…)"
done
jq -S . "$prov" > release/expected/provenance.json
cp release/expected/provenance.json "$handoff/"
jq -r .expectedSignerDid field-release.json > "$handoff/EXPECTED_DID"
(cd "$handoff/unsigned" && for f in *.lgx; do printf '%s  %s\n' "$(jq -r --arg m "${f%.lgx}" '.unsignedSha256[$m]' ../provenance.json)" "$f"; done) > "$handoff/UNSIGNED-SHA256SUMS"
bash scripts/check-source-binding.sh
git status --short release/expected
echo "Handoff ready: ${handoff/#$HOME/~} (unsigned/, expected/, provenance.json, EXPECTED_DID). Sign offline into its signed/ folder."
echo "Review, then commit release/expected/ alone. Nothing else may change before the signed packages are imported."
