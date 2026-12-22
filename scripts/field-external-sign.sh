#!/usr/bin/env bash
# signing_command for the official release action (signing_mode: external).
#
# The action (logos-co/logos-modules-release-action release.yml, pinned in
# release-field.yml) runs this in its release job, on a GitHub-hosted runner, in
# this catalog's checkout. It runs after merge + `lgx verify` and BEFORE any
# publish step (storage upload, sidecar, GitHub release, tag, index). Any failure
# here stops the release, and nothing is published.
#
#   LGX_PATH        the package the action has just built (unsigned)
#   LGX_SIGNED_OUT  where the package to publish goes (the action moves it over LGX_PATH)
#
# This script does not sign and holds, reads or receives no key. The package it hands
# back is the reviewed build-only package, signed offline or in Field's protected
# environment and committed at release/signed/<name>-<version>.lgx (version-specific,
# immutable once committed, pinned by sha256 in release/signed/handoff-set-<set sha256:16>.json,
# which is bound to the exact reviewed set release/expected/set.json).
#
# It refuses unless all of the following hold:
#   - the run is a manual dispatch on main of the canonical catalog repository
#     (field-release.json catalogRepository), and the submodule is the bound source revision;
#   - the new build is a catalogued module/version, and is unsigned;
#   - the signed artifact is the committed file, with the recorded sha256 and size, recorded for
#     the exact reviewed set and signed from that set's set-A build-only run and unsigned package;
#   - `lgx verify` passes, and the signer is exactly the expected public DID, which is also the
#     only signer in logos-repo.json;
#   - the complete manifest of the signed artifact equals the reviewed build-only manifest
#     (release/expected/) AND the manifest of the package just built, field for field;
#   - no key-like file name appears in the manifest.
set -euo pipefail
die() { echo "::error::field-external-sign: $*"; exit 1; }
canon() { jq -S . "$@"; }

: "${LGX_PATH:?LGX_PATH not set (run only as the signing_command of the action)}"
: "${LGX_SIGNED_OUT:?LGX_SIGNED_OUT not set}"
[[ -f "$LGX_PATH" ]] || die "no package at LGX_PATH"
[[ "${GITHUB_REF:-}" == refs/heads/main ]] || die "publishing is allowed only from refs/heads/main (got ${GITHUB_REF:-unset})"
[[ "${GITHUB_EVENT_NAME:-}" == workflow_dispatch ]] || die "publishing is allowed only from a manual dispatch"
for t in lgx jq git cmp sha256sum; do command -v "$t" >/dev/null || die "$t is not on PATH"; done
[[ -f field-release.json && -f logos-repo.json && -f release/expected/set.json ]] || die "not in a catalog checkout with a reviewed build-only set"
[[ "${GITHUB_REPOSITORY:-}" == "$(jq -r .catalogRepository field-release.json)" ]] \
  || die "publishing is allowed only from $(jq -r .catalogRepository field-release.json) (got ${GITHUB_REPOSITORY:-unset})"
set_f=release/expected/set.json
set_sha="$(sha256sum "$set_f" | cut -d' ' -f1)"
shopt -s nullglob
records=(release/signed/handoff-*.json)
(( ${#records[@]} > 0 )) || die "no signing handoff record in release/signed/"

# Source binding: the catalog commit being published pins the bound revision.
rev="$(jq -r .sourceRevision field-release.json)"
sub="$(jq -r .submodule field-release.json)"
[[ "$(git ls-files --stage -- "$sub" | awk '{print $1" "$2}')" == "160000 $rev" ]] \
  || die "$sub is not pinned to the bound source revision $rev"

# The package the action just built.
built="$(lgx manifest "$LGX_PATH" --json | canon)"
name="$(jq -r .name <<<"$built")"
version="$(jq -r .version <<<"$built")"
m="$name-$version"
jq -e --arg n "$name" --arg v "$version" \
  '[.catalogued[] | select(.name == $n and .version == $v)] | length == 1' field-release.json >/dev/null \
  || die "$name $version is not a catalogued module/version in field-release.json"
[[ -z "$(lgx signature "$LGX_PATH")" ]] || die "$m: the new build arrived already signed"

# The reviewed build-only manifest, pinned by the set.
reviewed_f="release/expected/$m.manifest.json"
[[ -f "$reviewed_f" ]] || die "$m: no reviewed build-only manifest $reviewed_f"
[[ "$(sha256sum "$reviewed_f" | cut -d' ' -f1)" == "$(jq -r --arg m "$m" '.modules[$m].manifestSha256 // empty' "$set_f")" ]] \
  || die "$m: $reviewed_f is not the manifest the reviewed set pins"
reviewed="$(canon "$reviewed_f")"

# The signed artifact: committed, version-specific, pinned by sha256 and size.
signed_f="release/signed/$m.lgx"
[[ -f "$signed_f" ]] || die "$m: no signed artifact $signed_f"
git ls-files --error-unmatch -- "$signed_f" >/dev/null 2>&1 || die "$m: $signed_f is not committed"
[[ -z "$(git status --porcelain -- "$signed_f")" ]] || die "$m: $signed_f differs from the commit"
rec="$(jq -s -c --arg n "$name" --arg v "$version" \
  '[.[] as $r | $r.packages[] | select(.name == $n and .version == $v) | . + {set: $r.expectedSet.sha256}]' "${records[@]}")"
[[ "$(jq length <<<"$rec")" == 1 ]] || die "$m: the handoff records must list it exactly once"
[[ "$(jq -r '.[0].set' <<<"$rec")" == "$set_sha" ]] || die "$m: signed for another set than the reviewed release/expected/set.json"
[[ "$(jq -r '.[0].buildOnlyRunId' <<<"$rec")" == "$(jq -r --arg m "$m" '.modules[$m].A.runId' "$set_f")" ]] \
  || die "$m: signed from another build-only run than the set's set A"
[[ "$(jq -r '.[0].unsignedSha256' <<<"$rec")" == "$(jq -r --arg m "$m" '.modules[$m].A.unsignedSha256' "$set_f")" ]] \
  || die "$m: not signed from the set's set-A unsigned package"
[[ "$(jq -r '.[0].file' <<<"$rec")" == "$signed_f" ]] || die "$m: the handoff record names another file"
[[ "$(sha256sum "$signed_f" | cut -d' ' -f1)" == "$(jq -r '.[0].sha256' <<<"$rec")" ]] || die "$m: signed artifact sha256 differs from its handoff record"
[[ "$(wc -c < "$signed_f" | tr -d ' ')" == "$(jq -r '.[0].size' <<<"$rec")" ]] || die "$m: signed artifact size differs from its handoff record"

# Signature and the one expected public DID.
did="$(jq -r .expectedSignerDid field-release.json)"
[[ "$did" =~ ^did:jwk:[A-Za-z0-9_-]+$ ]] || die "expectedSignerDid is not a public did:jwk"
jq -e --arg d "$did" '.trustedSigners == [{"name": "Field Wallet Release", "did": $d}]' logos-repo.json >/dev/null \
  || die "logos-repo.json does not trust exactly {Field Wallet Release, expectedSignerDid}"
[[ "$(jq -r '.[0].signerDid' <<<"$rec")" == "$did" ]] || die "$m: the handoff record names another signer"
lgx verify "$signed_f" >/dev/null || die "$m: signed artifact does not verify"
sig="$(lgx signature "$signed_f")"
[[ -n "$sig" ]] || die "$m: signed artifact carries no signature"
signed_by="$(jq -r '.did // empty' <<<"$sig")"
[[ "$signed_by" == "$did" ]] || die "$m: signed by ${signed_by:-nobody}, expected $did"

# Exact, complete manifest: signed == reviewed == just built.
signed="$(lgx manifest "$signed_f" --json | canon)"
[[ "$signed" == "$reviewed" ]] || die "$m: signed artifact manifest differs from the reviewed build-only manifest"
[[ "$built" == "$reviewed" ]] || die "$m: the new build's manifest differs from the reviewed build-only manifest"
[[ "$signed" == "$built" ]] || die "$m: signed artifact manifest differs from the new build"
! grep -Eiq '\.(jwk|pem|key|p12|pfx)"' <<<"$signed" || die "$m: a key-like file name appears in the manifest"

cp "$signed_f" "$LGX_SIGNED_OUT"
cmp -s "$signed_f" "$LGX_SIGNED_OUT" || die "$m: copy to LGX_SIGNED_OUT failed"
echo "publishing reviewed signed $m (sha256 $(jq -r '.[0].sha256' <<<"$rec" | cut -c1-16)…) by $did; manifest identical to the review and the new build"
