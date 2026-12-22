#!/usr/bin/env bash
# Check that this catalog's Field submodule is exactly the bound source revision and tree, that
# the four module paths and versions in field-release.json match the source, that the expected
# public DID is the one logos-repo.json trusts, and that any recorded build-only manifests
# belong to those modules at that revision.
#   scripts/check-source-binding.sh [--publish]
# --publish additionally requires a complete set of recorded manifests whose build-only run
# was made at a catalog commit that differs from HEAD only under release/expected/ and
# release/signed/ (the reviewed manifests and the signing handoff).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
python3 - "${1:-}" <<'PY'
import json, pathlib, re, subprocess, sys
def git(*a, cwd="."):
    return subprocess.check_output(("git",) + a, cwd=cwd, text=True).strip()
def fail(m): sys.exit("STOP (source binding): " + m)
publish = sys.argv[1] == "--publish"
b = json.load(open("field-release.json"))
sub = b["submodule"]
for k in ("sourceRevision", "sourceTree"):
    if not re.fullmatch(r"[0-9a-f]{40}", b[k]): fail(k + " is not a full commit/tree id")
pinned = git("ls-files", "--stage", "--", sub).split()   # the index: staged at init, committed in CI
if len(pinned) < 2 or pinned[0] != "160000" or pinned[1] != b["sourceRevision"]:
    fail("the recorded submodule pointer is not the bound source revision")
if git("rev-parse", "HEAD", cwd=sub) != b["sourceRevision"]: fail("the submodule checkout is not the bound revision")
if git("rev-parse", "HEAD^{tree}", cwd=sub) != b["sourceTree"]: fail("the submodule tree is not the bound tree")
if git("status", "--porcelain", "--untracked-files=all", cwd=sub): fail("the submodule checkout has local changes")

names = set()
for m in b["catalogued"]:
    if not m["path"].startswith(sub + "/"): fail(m["path"] + " is outside " + sub)
    meta = json.load(open(m["path"] + "/metadata.json"))
    if meta["name"] != m["name"] or meta["version"] != m["version"]:
        fail("%s: metadata.json says %s %s, field-release.json says %s %s"
             % (m["path"], meta["name"], meta["version"], m["name"], m["version"]))
    names.add(m["name"])
if names != {"field_wallet", "field_wallet_ui", "testimonial", "testimonial_ui"}:
    fail("catalogued modules must be field_wallet, field_wallet_ui, testimonial, testimonial_ui")

did = b["expectedSignerDid"]
if not re.fullmatch(r"did:jwk:[A-Za-z0-9_-]+", did): fail("expectedSignerDid must be a public did:jwk")
repo = json.load(open("logos-repo.json"))
if repo.get("trustedSigners") != [{"name": "Field Wallet Release", "did": did}]:
    fail("logos-repo.json must trust exactly {Field Wallet Release, expectedSignerDid}")

exp = pathlib.Path("release/expected")
recorded = sorted(p.name for p in exp.glob("*.manifest.json")) if exp.is_dir() else []
want = sorted("%s-%s.manifest.json" % (m["name"], m["version"]) for m in b["catalogued"])
stray = set(recorded) - set(want)
if stray: fail("recorded manifests for modules/versions that are not catalogued: " + ", ".join(sorted(stray)))
for f in recorded:
    doc = json.load(open(exp / f))
    if "%s-%s.manifest.json" % (doc.get("name"), doc.get("version")) != f:
        fail(f + " does not hold the manifest its name says")
prov = {}
if recorded:
    prov = json.load(open(exp / "provenance.json"))
    if prov.get("sourceRevision") != b["sourceRevision"]:
        fail("recorded manifests come from another source revision")
if publish:
    if recorded != want:
        fail("publish needs recorded build-only manifests for: " + ", ".join(sorted(set(want) - set(recorded))))
    base = prov.get("catalogCommit", "")
    if not re.fullmatch(r"[0-9a-f]{40}", base): fail("provenance.json has no catalogCommit")
    try:
        git("merge-base", "--is-ancestor", base, "HEAD")
    except subprocess.CalledProcessError:
        fail("the build-only run's catalog commit is not an ancestor of HEAD")
    changed = [f for f in git("diff", "--name-only", base, "HEAD").split("\n") if f]
    other = [f for f in changed if not f.startswith(("release/expected/", "release/signed/"))]
    if other:
        fail("since the build-only run, files other than release/expected/ and release/signed/ changed: " + ", ".join(other))
print("source binding OK: %s (tree %s); %s; signer %s…; recorded manifests %d/%d"
      % (b["sourceRevision"][:12], b["sourceTree"][:12],
         ", ".join("%s %s" % (m["name"], m["version"]) for m in b["catalogued"]),
         did[:16], len(recorded), len(want)))
PY
