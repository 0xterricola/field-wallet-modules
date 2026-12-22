#!/usr/bin/env bash
# Verify the catalog's published releases against the committed signed set (read-only on GitHub;
# needs gh with a token that can read releases, jq, and the pinned lgx).
#
#   scripts/check-published-releases.sh --gate      before a publish run builds anything
#   scripts/check-published-releases.sh --complete  after a publish run: is the catalog complete?
#
# For each catalogued module/version, its release is <name>-v<version> in the canonical catalog
# repository (field-release.json catalogRepository). A release that exists must:
#   - not be a draft or prerelease;
#   - hold at most one .lgx asset, named exactly <name>-<version>.lgx, and at most one
#     sidecar.json, with no other assets;
#   - if it holds the package, have exactly the committed signed package's sha256 and size. The
#     package must verify, be signed by expectedSignerDid, and carry exactly the reviewed manifest;
#   - if it holds the sidecar, have the same sha256, size, manifest and signer, and publisherRef
#     equal to the tag.
# --gate fails on any release that breaks these rules. A missing release, or one missing both
# assets, is still to be published (the action heals a release that lacks an asset, using the same
# committed signed package). The pinned action skips a version that already has a .lgx and a
# sidecar.json without comparing them, so this gate is what refuses a wrong existing release.
# --complete additionally requires every catalogued module to be published with both assets.
# It prints COMPLETE n/n, or PARTIAL k/n and exits 1. A partial catalog is never reported as complete.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
mode="${1:-}"
[[ "$mode" == --gate || "$mode" == --complete ]] || { echo "usage: check-published-releases.sh --gate | --complete"; exit 2; }
die() { echo "STOP (published releases): $*"; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
for t in gh jq lgx; do command -v "$t" >/dev/null || die "$t is not on PATH"; done
R="$(jq -r .catalogRepository field-release.json)"
[[ -z "${GITHUB_REPOSITORY:-}" || "$GITHUB_REPOSITORY" == "$R" ]] || die "running in $GITHUB_REPOSITORY, not $R"
did="$(jq -r .expectedSignerDid field-release.json)"
shopt -s nullglob
records=(release/signed/handoff-*.json)
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
total=0; done_n=0; pending=""

for m in $(jq -r '.catalogued[] | "\(.name)-\(.version)"' field-release.json); do
  total=$((total + 1))
  name="$(jq -r --arg m "$m" '.catalogued[] | select("\(.name)-\(.version)" == $m) | .name' field-release.json)"
  version="${m#"$name"-}"
  tag="$name-v$version"
  if ! rel="$(gh api "repos/$R/releases/tags/$tag" 2>"$tmp/err")"; then
    grep -q 'HTTP 404' "$tmp/err" || die "$tag: could not read the release ($(head -c 200 "$tmp/err"))"
    echo "not published: $tag"; pending="$pending $tag"; continue
  fi
  [[ "$(jq -r '.draft or .prerelease' <<<"$rel")" == false ]] || die "$tag: release is a draft or prerelease"
  names="$(jq -r '.assets[].name' <<<"$rel" | sort)"
  extra="$(grep -v -x -F -e "$m.lgx" -e sidecar.json <<<"$names" || true)"
  [[ -z "$extra" ]] || die "$tag: unexpected assets: ${extra//$'\n'/, }"
  [[ -z "$(uniq -d <<<"$names")" ]] || die "$tag: duplicate asset names"
  has_lgx=0; has_side=0
  grep -qx -F "$m.lgx" <<<"$names" && has_lgx=1
  grep -qx sidecar.json <<<"$names" && has_side=1

  rec="$( ((${#records[@]})) && jq -s -c --arg n "$name" --arg v "$version" '[.[] | .packages[] | select(.name == $n and .version == $v)]' "${records[@]}" || echo '[]')"
  if (( has_lgx || has_side )); then
    [[ "$(jq length <<<"$rec")" == 1 ]] || die "$tag is published but $m has no single committed signed record"
    want_sha="$(jq -r '.[0].sha256' <<<"$rec")"; want_size="$(jq -r '.[0].size' <<<"$rec")"
  fi
  if (( has_lgx )); then
    d="$tmp/$m"; mkdir -p "$d"
    gh release download "$tag" --repo "$R" -p "$m.lgx" -D "$d" >/dev/null
    f="$d/$m.lgx"
    [[ "$(sha "$f")" == "$want_sha" ]] || die "$tag: published package sha256 $(sha "$f" | cut -c1-16)… is not the signed ${want_sha:0:16}…"
    [[ "$(wc -c < "$f" | tr -d ' ')" == "$want_size" ]] || die "$tag: published package size differs from the signed package"
    cmp -s "$f" "release/signed/$m.lgx" || die "$tag: published package is not byte-identical to release/signed/$m.lgx"
    lgx verify "$f" >/dev/null || die "$tag: published package does not verify"
    [[ "$(lgx signature "$f" | jq -r '.did // empty')" == "$did" ]] || die "$tag: published package is not signed by the expected DID"
    [[ "$(lgx manifest "$f" --json | jq -S .)" == "$(cat "release/expected/$m.manifest.json")" ]] || die "$tag: published manifest differs from the reviewed manifest"
  fi
  if (( has_side )); then
    d="$tmp/$m-side"; mkdir -p "$d"
    gh release download "$tag" --repo "$R" -p sidecar.json -D "$d" >/dev/null
    jq -e --arg s "$want_sha" --argjson z "$want_size" --arg t "$tag" --arg did "$did" \
       '.sha256 == $s and .size == $z and .publisherRef == $t and .signature.did == $did' "$d/sidecar.json" >/dev/null 2>&1 \
      || die "$tag: sidecar.json does not describe the signed package (sha256, size, signer, publisherRef)"
    [[ "$(jq -S .manifest "$d/sidecar.json")" == "$(cat "release/expected/$m.manifest.json")" ]] || die "$tag: sidecar.json manifest differs from the reviewed manifest"
  fi
  if (( has_lgx && has_side )); then
    echo "published OK: $tag = signed $m (sha256 ${want_sha:0:16}…)"; done_n=$((done_n + 1))
  elif (( has_lgx || has_side )); then
    echo "incomplete release: $tag (the action heals it with the same signed package)"; pending="$pending $tag"
  else
    echo "release without assets: $tag"; pending="$pending $tag"
  fi
done

if [[ "$mode" == --complete ]]; then
  if (( done_n == total )); then echo "COMPLETE $done_n/$total: every catalogued module is published as exactly its signed package"
  else echo "PARTIAL $done_n/$total: not published:$pending. The catalog is NOT complete."; exit 1; fi
else
  echo "gate OK: $done_n/$total already published exactly as signed; to publish:${pending:- none}"
fi
