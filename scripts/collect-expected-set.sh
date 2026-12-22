#!/usr/bin/env bash
# Assemble the reviewed build-only set from independent single-module runs of release-field.yml.
#
# One run per catalogued module in each set (today: field_wallet, field_wallet_ui, testimonial,
# testimonial_ui):
#   scripts/collect-expected-set.sh A:field_wallet=<run> A:field_wallet_ui=<run> A:testimonial=<run> A:testimonial_ui=<run> \
#                                   B:field_wallet=<run> B:field_wallet_ui=<run> B:testimonial=<run> B:testimonial_ui=<run> \
#                                   [--handoff <dir>]
#
# Set A is what gets signed. Set B is a second, distinct, successful run of each module, and each
# module's complete manifest must be identical in A and B. The publish build is a third build and
# must match again, so a module that is not reproducible stops here, not at the publish gate.
#
# Every run is validated on its own (fail-closed), before anything is combined:
#   - release-field.yml ("Field release (official action)"), a workflow_dispatch on main,
#     completed, success, attempt 1. Every job completed: success, or skipped ('approve' and the
#     action's publish-only '/ already-published' only). 'plan' and 'manifests' succeeded exactly
#     once, and the module's '/ setup', '/ build' and '/ release' jobs succeeded;
#   - artifacts: exactly one live field-expected-manifests and exactly one live <name>-<version>
#     for its module, all of that run. No package artifact of any other catalogued module (a
#     single-module run), and no other version of its module;
#   - provenance schemaVersion 2: build-only, module = that module, runId = the run, attempt 1,
#     catalog commit equal across all runs. Source revision and tree, official action,
#     release tool, lgx revision and variants equal to field-release.json. Exactly that one
#     package, with the catalogued name and version, and artifact name, id and digest equal to
#     GitHub's record. The artifact holds exactly provenance.json and that manifest;
#   - the downloaded package has the recorded sha256 and size, verifies with the pinned lgx, is
#     unsigned, and its complete canonical manifest equals the recorded one.
# The catalog checkout's origin and every run's recorded repository must be the canonical catalog
# repository (field-release.json catalogRepository), not a redirect from an older name.
# Across runs: each module exactly once in A and once in B, and all run ids distinct. The
# catalog commit is an ancestor of HEAD, and only release/expected/ and release/signed/ changed
# since. Manifests are identical per module in A and B.
#
# Writes release/expected/<name>-<version>.manifest.json and release/expected/set.json (canonical
# JSON; its sha256 is the set identity that signing, acceptance and publication bind to), and a
# signing handoff OUTSIDE the catalog. The handoff holds set A's unsigned packages, the manifests,
# set.json, SET_SHA256, UNSIGNED-SHA256SUMS and EXPECTED_DID. Read-only on GitHub. No signing,
# commit or push. Needs gh, jq and the pinned lgx on PATH.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
die() { echo "STOP (collect): $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
LGX_REV=4bdd9041ebfbd06c2b22134afdcd27fce8a43f3c
WORKFLOW_NAME="Field release (official action)"

# Portable to macOS bash 3.2: no associative arrays or mapfile.
handoff=""
MAP=""   # lines: "<set>:<name> <run>"
for t in gh jq lgx git; do command -v "$t" >/dev/null || die "$t is not on PATH"; done
NAMES="$(jq -r '.catalogued[].name' field-release.json)"
NMOD="$(wc -l <<<"$NAMES" | tr -d ' ')"
(( NMOD >= 1 )) || die "field-release.json catalogues no modules"
ver() { jq -r --arg n "$1" '.catalogued[] | select(.name == $n) | .version' field-release.json; }
runof() { awk -v k="$1" '$1 == k {print $2}' <<<"$MAP"; }
while (( $# )); do
  case "$1" in
    --handoff) (( $# >= 2 )) || die "--handoff needs a folder"; handoff="$2"; shift 2 ;;
    [AB]:*=*)
      k="${1%%=*}"; v="${1#*=}"; n="${k#*:}"
      grep -qxF -- "$n" <<<"$NAMES" || die "$k: $n is not a catalogued module"
      [[ -z "$(runof "$k")" ]] || die "$k given twice"
      [[ "$v" =~ ^[1-9][0-9]*$ ]] || die "$k: run id must be a plain number, not '$v'"
      MAP="${MAP:+$MAP
}$k $v"; shift ;;
    *) die "unknown argument: $1 (expected A:<module>=<run> / B:<module>=<run> / --handoff <dir>)" ;;
  esac
done
for s in A B; do for n in $NAMES; do [[ -n "$(runof "$s:$n")" ]] || die "set $s has no run for $n (every catalogued module in both sets)"; done; done
[[ "$(wc -l <<<"$MAP" | tr -d ' ')" == $((2 * NMOD)) ]] || die "need exactly $((2 * NMOD)) runs (each catalogued module once in set A and once in set B)"
[[ -z "$(awk '{print $2}' <<<"$MAP" | sort | uniq -d)" ]] || die "a run id is used more than once (sets need distinct, independent runs)"

repo="$(jq -r .catalogRepository field-release.json)"
origin="$(git remote get-url origin | sed -E 's#^(https?://[^/]+/|git@[^:]+:|ssh://git@[^/]+/|[A-Za-z0-9_.-]+:)##; s#\.git$##; s#/$##')"
[[ "$origin" == "$repo" ]] || die "origin is $origin, not the canonical catalog repository $repo (no redirects: update the remote)"
handoff="${handoff:-$HOME/Documents/Codex/field-signing-handoff-set-$(date +%Y%m%d-%H%M%S)}"
[[ ! -e "$handoff" ]] || die "$handoff exists; move it aside first"
[[ ! -e release/expected/set.json && ! -e release/expected/provenance.json ]] || die "release/expected already holds a recorded set; a new set needs review of why"
[[ -z "$(git status --porcelain -- release field-release.json)" ]] || die "release/ or field-release.json has local changes"
FR="$(jq -c . field-release.json)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
CATALOG=""

validate_run() {   # validate_run <A|B> <name> <run>  -> writes $tmp/<set>-<name>/record.json
  local set="$1" n="$2" run="$3" v m d="$tmp/$1-$2" info bad arts a x
  v="$(ver "$n")"; m="$n-$v"
  mkdir -p "$d"
  info="$(gh run view "$run" --repo "$repo" --json databaseId,attempt,workflowName,event,headBranch,headSha,status,conclusion,jobs)" \
    || die "$set:$n: could not read run $run"
  [[ "$(jq -r .databaseId <<<"$info")" == "$run" ]] || die "$set:$n: gh returned another run than $run"
  [[ "$(jq -r .status <<<"$info")" == completed && "$(jq -r .conclusion <<<"$info")" == success ]] || die "$set:$n: run $run did not succeed"
  [[ "$(jq -r .workflowName <<<"$info")" == "$WORKFLOW_NAME" ]] || die "$set:$n: run $run is not release-field.yml"
  [[ "$(jq -r .event <<<"$info")" == workflow_dispatch && "$(jq -r .headBranch <<<"$info")" == main ]] || die "$set:$n: run $run is not a manual dispatch on main"
  [[ "$(jq -r .attempt <<<"$info")" == 1 ]] || die "$set:$n: run $run is on attempt $(jq -r .attempt <<<"$info"); a rerun can mix attempts, use a fresh run"
  local head; head="$(jq -r .headSha <<<"$info")"
  [[ -z "$CATALOG" || "$head" == "$CATALOG" ]] || die "$set:$n: run $run is at catalog ${head:0:12}, other runs at ${CATALOG:0:12} (mixed revisions)"
  (( $(jq '.jobs | length' <<<"$info") > 0 )) || die "$set:$n: run $run lists no jobs"
  bad="$(jq -r '.jobs[] | select(.status != "completed" or (.conclusion != "success" and .conclusion != "skipped")) | .name' <<<"$info")"
  [[ -z "$bad" ]] || die "$set:$n: run $run has jobs that did not succeed: ${bad//$'\n'/; }"
  for x in plan manifests; do
    [[ "$(jq -r --arg j "$x" '[.jobs[] | select(.name == $j)] | if length == 1 then .[0].conclusion else "n" end' <<<"$info")" == success ]] \
      || die "$set:$n: run $run: job '$x' did not succeed exactly once"
  done
  [[ "$(jq -r '[.jobs[] | select(.name == "approve") | .conclusion] | join(",")' <<<"$info")" == skipped ]] || die "$set:$n: run $run: 'approve' was not skipped (not build-only)"
  # In build-only, the only skipped jobs are 'approve' and the action's publish-only
  # '<leg> / already-published'. The leg's setup, build and release jobs must all have succeeded.
  bad="$(jq -r '.jobs[] | select(.conclusion == "skipped" and .name != "approve" and (.name | endswith(" / already-published") | not)) | .name' <<<"$info")"
  [[ -z "$bad" ]] || die "$set:$n: run $run skipped jobs: ${bad//$'\n'/; } (partial run)"
  for x in setup release; do
    [[ "$(jq --arg x " / $x" '[.jobs[] | select((.name | endswith($x)) and .conclusion == "success")] | length' <<<"$info")" == 1 ]] \
      || die "$set:$n: run $run has no single successful '/ $x' job for its module (partial run)"
  done
  [[ "$(jq '[.jobs[] | select((.name | test(" / build( \\(.*\\))?$")) and .conclusion == "success")] | length' <<<"$info")" -ge 1 ]] \
    || die "$set:$n: run $run has no successful '/ build' job (partial run)"

  arts="$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" --paginate \
            --jq '.artifacts[] | {name, id, digest, expired, run: .workflow_run.id}' | jq -s .)" || die "$set:$n: could not list run $run's artifacts"
  [[ "$(jq --argjson r "$run" '[.[] | select(.run != $r)] | length' <<<"$arts")" == 0 ]] || die "$set:$n: run $run's artifact list includes another run's artifacts"
  for x in field-expected-manifests "$m"; do
    [[ "$(jq --arg x "$x" '[.[] | select(.name == $x)] | length' <<<"$arts")" == 1 ]] || die "$set:$n: run $run needs exactly one artifact named $x"
    [[ "$(jq -r --arg x "$x" '.[] | select(.name == $x) | .expired' <<<"$arts")" == false ]] || die "$set:$n: artifact $x of run $run has expired"
  done
  for a in $(jq -r '.[].name' <<<"$arts"); do
    for x in $NAMES; do
      if [[ "$a" == "$x-"[0-9]* ]]; then
        [[ "$x" == "$n" ]] || die "$set:$n: run $run also built $x ($a); use single-module runs"
        [[ "$a" == "$m" || "$a" == "$m-"* ]] || die "$set:$n: run $run has $a, another version of $n than $m"
      fi
    done
  done

  gh run download "$run" --repo "$repo" -n field-expected-manifests -D "$d/manifests" >/dev/null
  local prov="$d/manifests/provenance.json" files
  [[ -f "$prov" ]] || die "$set:$n: run $run recorded no provenance.json"
  files="$(cd "$d/manifests" && ls -A | tr '\n' ' ')"
  [[ "$(cd "$d/manifests" && ls -A | wc -l | tr -d ' ')" == 2 && -f "$d/manifests/$m.manifest.json" ]] || die "$set:$n: run $run's field-expected-manifests holds [$files], not exactly $m.manifest.json and provenance.json"
  jq -e --arg run "$run" --arg n "$n" --arg m "$m" --arg v "$v" --arg lgx "$LGX_REV" --argjson fr "$FR" '
      .schemaVersion == 2 and .mode == "build-only" and .module == $n and .runId == $run and .runAttempt == 1
      and .repository == $fr.catalogRepository
      and (.catalogCommit | test("^[0-9a-f]{40}$"))
      and .sourceRevision == $fr.sourceRevision and .sourceTree == $fr.sourceTree
      and .officialAction == $fr.officialAction.sha and .releaseTool == $fr.releaseTool.sha
      and .lgx.rev == $lgx and .variants == $fr.variants
      and (.packages | keys) == [$m] and .packages[$m].name == $n and .packages[$m].version == $v
      and (.packages[$m].unsignedSha256 | test("^[0-9a-f]{64}$")) and (.packages[$m].size | type == "number")
      and .packages[$m].artifactName == $m and (.packages[$m].artifactDigest | type == "string" and test("^sha256:[0-9a-f]{64}$"))
      and .unsignedSha256 == {($m): .packages[$m].unsignedSha256}' "$prov" >/dev/null \
    || die "$set:$n: run $run's provenance is not a schema-2 build-only record of exactly $m at the pinned source, action, tool and lgx"
  [[ "$(jq -r .catalogCommit "$prov")" == "$head" ]] || die "$set:$n: run $run's provenance names another catalog commit than the run"
  a="$(jq -c --arg m "$m" '.[] | select(.name == $m)' <<<"$arts")"
  [[ "$(jq -r --arg m "$m" '.packages[$m].artifactId' "$prov")" == "$(jq -r .id <<<"$a")" ]] || die "$set:$n: run $run's recorded artifact id is not GitHub's"
  [[ "$(jq -r --arg m "$m" '.packages[$m].artifactDigest' "$prov")" == "$(jq -r .digest <<<"$a")" ]] || die "$set:$n: run $run's recorded artifact digest is not GitHub's"
  local mf="$d/manifests/$m.manifest.json"
  jq -e --arg n "$n" --arg v "$v" '.name == $n and .version == $v' "$mf" >/dev/null || die "$set:$n: run $run's manifest is not $m"
  [[ "$(jq -S . "$mf")" == "$(cat "$mf")" ]] || die "$set:$n: run $run's manifest is not canonical"
  [[ "$(jq -r '.hashes.root // "null"' "$mf")" == "$(jq -r --arg m "$m" '.packages[$m].manifestRoot // "null"' "$prov")" ]] || die "$set:$n: manifest root differs from provenance"

  gh run download "$run" --repo "$repo" -n "$m" -D "$d/pkg" >/dev/null
  files="$(cd "$d/pkg" && ls -A | tr '\n' ' ')"
  [[ "$files" == "$m.lgx " ]] || die "$set:$n: run $run's $m artifact holds [$files], not exactly $m.lgx"
  local p="$d/pkg/$m.lgx"
  [[ "$(sha "$p")" == "$(jq -r --arg m "$m" '.packages[$m].unsignedSha256' "$prov")" ]] || die "$set:$n: downloaded $m.lgx is not the recorded sha256"
  [[ "$(wc -c < "$p" | tr -d ' ')" == "$(jq -r --arg m "$m" '.packages[$m].size' "$prov")" ]] || die "$set:$n: downloaded $m.lgx is not the recorded size"
  lgx verify "$p" >/dev/null || die "$set:$n: $m.lgx does not verify"
  [[ -z "$(lgx signature "$p")" ]] || die "$set:$n: $m.lgx is signed (build-only packages are unsigned)"
  [[ "$(lgx manifest "$p" --json | jq -S .)" == "$(cat "$mf")" ]] || die "$set:$n: $m.lgx's manifest differs from the recorded manifest"

  CATALOG="$head"
  jq -S -n --arg run "$run" --argjson pk "$(jq --arg m "$m" '.packages[$m]' "$prov")" \
    '{runId: $run, runAttempt: 1, artifactName: $pk.artifactName, artifactId: $pk.artifactId,
      artifactDigest: $pk.artifactDigest, unsignedSha256: $pk.unsignedSha256, size: $pk.size}' > "$d/record.json"
  echo "OK  $set:$n  run $run  $m  sha256 $(jq -r .unsignedSha256 "$d/record.json" | cut -c1-16)…  artifact $(jq -r .artifactId "$d/record.json")"
}

for s in A B; do for n in $NAMES; do validate_run "$s" "$n" "$(runof "$s:$n")"; done; done

git merge-base --is-ancestor "$CATALOG" HEAD || die "the runs' catalog commit ${CATALOG:0:12} is not in this checkout's history"
other="$(git diff --name-only "$CATALOG" HEAD | grep -v -E '^release/(expected|signed)/' || true)"
[[ -z "$other" ]] || die "since the runs' catalog commit, files other than release/ changed: ${other//$'\n'/, }"

mods='{}'
for n in $NAMES; do
  v="$(ver "$n")"; m="$n-$v"; fa="$tmp/A-$n/manifests/$m.manifest.json"; fb="$tmp/B-$n/manifests/$m.manifest.json"
  if ! cmp -s "$fa" "$fb"; then
    diff "$fa" "$fb" | head -12 || true
    die "$n: complete manifest differs between set A (run $(runof "A:$n")) and set B (run $(runof "B:$n")); not reproducible"
  fi
  ia="$(jq -S . "$tmp/A-$n/record.json")"; ib="$(jq -S . "$tmp/B-$n/record.json")"
  mods="$(jq -S --arg m "$m" --arg n "$n" --arg v "$v" --arg ms "$(sha "$fa")" --arg root "$(jq -r '.hashes.root // ""' "$fa")" \
            --argjson a "$ia" --argjson b "$ib" \
    '.[$m] = {name: $n, version: $v, manifestSha256: $ms, manifestRoot: $root, A: $a, B: $b,
              packageBytesIdentical: ($a.unsignedSha256 == $b.unsignedSha256)}' <<<"$mods")"
  echo "SAME  $m  manifest identical in A and B; package bytes $(jq -r --arg m "$m" 'if .[$m].packageBytesIdentical then "identical" else "differ (manifest identical)" end' <<<"$mods")"
done

mkdir -p release/expected "$handoff/unsigned" "$handoff/expected" "$handoff/signed"
jq -S -n --arg c "$CATALOG" --argjson fr "$FR" --arg lgx "$LGX_REV" --argjson mods "$mods" --arg repo "$repo" \
  '{schemaVersion: 1, kind: "field-expected-set", repository: $repo, catalogCommit: $c,
    sourceRevision: $fr.sourceRevision, sourceTree: $fr.sourceTree,
    officialAction: $fr.officialAction.sha, releaseTool: $fr.releaseTool.sha, lgxRev: $lgx,
    variants: $fr.variants, signingSet: "A", modules: $mods}' > release/expected/set.json
for n in $NAMES; do
  v="$(ver "$n")"; m="$n-$v"
  cp "$tmp/A-$n/manifests/$m.manifest.json" "release/expected/$m.manifest.json"
  cp "release/expected/$m.manifest.json" "$handoff/expected/"
  cp "$tmp/A-$n/pkg/$m.lgx" "$handoff/unsigned/$m.lgx"
done
cp release/expected/set.json "$handoff/set.json"
SET_SHA="$(sha release/expected/set.json)"
echo "$SET_SHA" > "$handoff/SET_SHA256"
jq -r .expectedSignerDid field-release.json > "$handoff/EXPECTED_DID"
(cd "$handoff/unsigned" && for f in *.lgx; do printf '%s  %s\n' "$(jq -r --arg m "${f%.lgx}" '.modules[$m].A.unsignedSha256' ../set.json)" "$f"; done) > "$handoff/UNSIGNED-SHA256SUMS"
(cd "$handoff/unsigned" && { sha256sum -c ../UNSIGNED-SHA256SUMS 2>/dev/null || shasum -a 256 -c ../UNSIGNED-SHA256SUMS; } >/dev/null) || die "handoff packages do not match the set"
echo "set sha256 $SET_SHA  catalog ${CATALOG:0:12}  source $(jq -r .sourceRevision field-release.json | cut -c1-12)"
git status --short release/expected
echo "Handoff ready: ${handoff/#$HOME/~} (set A unsigned/, expected/, set.json, SET_SHA256, EXPECTED_DID). Review, then commit release/expected/ alone."
