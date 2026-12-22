#!/usr/bin/env bash
# Check that this catalog's Field submodule is exactly the bound source revision and tree, that
# the four module paths and versions in field-release.json match the source, that the expected
# public DID is the one logos-repo.json trusts, that logos-repo.json points at the canonical catalog
# repository (field-release.json catalogRepository; in CI, also the running repository), and that
# any recorded build-only set (release/expected/set.json) belongs to those modules at that revision,
# with the pinned action, tool and lgx, and pins each recorded manifest by sha256.
#   scripts/check-source-binding.sh [--publish]
# --publish additionally requires the complete recorded set, whose runs were all made at one catalog
# commit that differs from HEAD only under release/expected/ and release/signed/ (the reviewed set
# and the signing handoff).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
python3 - "${1:-}" <<'PY'
import hashlib, json, os, pathlib, re, subprocess, sys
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

# The canonical catalog repository (no redirects).
crepo = b.get("catalogRepository", "")
if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+", crepo): fail("field-release.json catalogRepository must be <owner>/<repo>")
if repo.get("homepage") != "https://github.com/" + crepo:
    fail("logos-repo.json homepage must be https://github.com/" + crepo)
if repo.get("indexUrl") != "https://github.com/%s/releases/download/index/index.json" % crepo:
    fail("logos-repo.json indexUrl must be the index release of " + crepo)
running = os.environ.get("GITHUB_REPOSITORY")
if running is not None and running != crepo:
    fail("running in %s, not the canonical catalog repository %s" % (running, crepo))

exp = pathlib.Path("release/expected")
recorded = sorted(p.name for p in exp.glob("*.manifest.json")) if exp.is_dir() else []
want = sorted("%s-%s.manifest.json" % (m["name"], m["version"]) for m in b["catalogued"])
stray = set(recorded) - set(want)
if stray: fail("recorded manifests for modules/versions that are not catalogued: " + ", ".join(sorted(stray)))
for f in recorded:
    doc = json.load(open(exp / f))
    if "%s-%s.manifest.json" % (doc.get("name"), doc.get("version")) != f:
        fail(f + " does not hold the manifest its name says")
st = {}
set_f = exp / "set.json"
if (exp / "provenance.json").exists(): fail("release/expected/provenance.json is the old single-run record; use set.json")
if recorded or set_f.exists():
    if not set_f.exists(): fail("recorded manifests without release/expected/set.json")
    st = json.load(open(set_f))
    for k, want_v in (("schemaVersion", 1), ("kind", "field-expected-set"), ("signingSet", "A"),
                      ("repository", crepo), ("sourceRevision", b["sourceRevision"]), ("sourceTree", b["sourceTree"]),
                      ("officialAction", b["officialAction"]["sha"]), ("releaseTool", b["releaseTool"]["sha"]),
                      ("lgxRev", "4bdd9041ebfbd06c2b22134afdcd27fce8a43f3c"), ("variants", b["variants"])):
        if st.get(k) != want_v: fail("set.json %s is %r, not %r" % (k, st.get(k), want_v))
    if not re.fullmatch(r"[0-9a-f]{40}", st.get("catalogCommit", "")): fail("set.json has no catalogCommit")
    mods = st.get("modules", {})
    if sorted("%s.manifest.json" % k for k in mods) != recorded: fail("set.json modules differ from the recorded manifests")
    runs = []
    for k, e in mods.items():
        if hashlib.sha256((exp / ("%s.manifest.json" % k)).read_bytes()).hexdigest() != e.get("manifestSha256"):
            fail("%s.manifest.json is not the manifest set.json pins" % k)
        for side in ("A", "B"):
            r = e.get(side, {})
            if not re.fullmatch(r"[1-9][0-9]*", str(r.get("runId", ""))) or r.get("runAttempt") != 1:
                fail("%s: set %s needs a run id on attempt 1" % (k, side))
            runs.append(str(r["runId"]))
    if len(runs) != len(set(runs)): fail("set.json uses a run more than once")
if publish:
    if recorded != want:
        fail("publish needs the recorded build-only set for: " + ", ".join(sorted(set(want) - set(recorded))))
    base = st.get("catalogCommit", "")
    try:
        git("merge-base", "--is-ancestor", base, "HEAD")
    except subprocess.CalledProcessError:
        fail("the set's catalog commit is not an ancestor of HEAD")
    changed = [f for f in git("diff", "--name-only", base, "HEAD").split("\n") if f]
    other = [f for f in changed if not f.startswith(("release/expected/", "release/signed/"))]
    if other:
        fail("since the set's catalog commit, files other than release/expected/ and release/signed/ changed: " + ", ".join(other))
print("source binding OK: %s; %s (tree %s); %s; signer %s…; recorded manifests %d/%d"
      % (crepo, b["sourceRevision"][:12], b["sourceTree"][:12],
         ", ".join("%s %s" % (m["name"], m["version"]) for m in b["catalogued"]),
         did[:16], len(recorded), len(want)))
PY
