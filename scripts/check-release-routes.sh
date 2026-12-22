#!/usr/bin/env bash
# Fail if this catalog has any way to publish other than the official release
# action, pinned and used with external signing, from release-field.yml.
#   scripts/check-release-routes.sh
# Stdlib-only (no YAML parser needed), so it runs the same on a runner and locally.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
python3 - <<'PY'
import json, pathlib, re, subprocess, sys

def fail(m): sys.exit("STOP (release routes): " + m)

b = json.load(open("field-release.json"))
action_sha = b["officialAction"]["sha"]
tool_sha = b["releaseTool"]["sha"]
hex40 = re.compile(r"^[0-9a-f]{40}$")
if not (hex40.match(action_sha) and hex40.match(tool_sha)):
    fail("officialAction.sha / releaseTool.sha must be full commit ids")

wf_dir = pathlib.Path(".github/workflows")
allowed = {"release-field.yml", "rebuild-index.yml", "unpublish.yml", "validate-repo.yml"}
present = {p.name for p in wf_dir.iterdir() if p.is_file()}
extra = present - allowed
if extra:
    fail("unexpected workflow file(s): %s (only %s)" % (", ".join(sorted(extra)), ", ".join(sorted(allowed))))
missing = allowed - present
if missing:
    fail("missing workflow file(s): " + ", ".join(sorted(missing)))
for gone in ("scripts/add-module.sh", "scripts/catalog.sh", "includes.json"):
    if pathlib.Path(gone).exists():
        fail(gone + " belongs to the base's per-module release path; it is removed in the Field catalog")

# Anything that could create releases, upload assets or move tags by hand.
manual = re.compile(
    r"gh\s+release\s+(create|upload|edit)|action-gh-release|upload-release-asset|"
    r"/releases/\S*assets|uploads\.github\.com|git\s+push|git\s+tag\s|"
    r"repos/[^ ]+/releases['\"]?\s*(-X|--method)?\s*POST|createRelease")
uses_re = re.compile(r"^\s*(?:-\s*)?uses:\s*([^\s#]+)", re.M)
action_re = re.compile(r"^logos-co/logos-modules-release-action/\.github/workflows/([a-z-]+\.yml)@(.+)$")
secret_re = re.compile(r"secrets\.([A-Za-z0-9_]+)")

calls = {}
for p in sorted(wf_dir.glob("*.yml")):
    text = p.read_text()
    if manual.search(text):
        fail("%s contains a manual release/upload/tag/push command" % p)
    for ref in uses_re.findall(text):
        if ref.startswith("./"):
            fail("%s calls a local reusable workflow (%s); call the official action directly" % (p, ref))
        m = action_re.match(ref)
        if m:
            if m.group(2) != action_sha:
                fail("%s uses the release action at %s, not the reviewed %s" % (p, m.group(2), action_sha))
            calls.setdefault(m.group(1), []).append(p.name)
            continue
        if ref.startswith("logos-co/logos-modules-release-action"):
            fail("%s references the release action in an unexpected way: %s" % (p, ref))
        repo, _, pin = ref.partition("@")
        if not hex40.match(pin):
            fail("%s: %s is not pinned to a full commit" % (p, ref))
    for s in secret_re.findall(text):
        if s != "GITHUB_TOKEN":
            fail("%s reads secrets.%s; the Field catalog uses no secrets" % (p, s))
    if re.search(r"^\s*secrets:\s*inherit", text, re.M):
        fail("%s passes secrets: inherit" % p)
    if "logos-modules-release-tool" in text and tool_sha not in text:
        fail("%s checks out the release tool at another ref" % p)

if calls.get("release.yml") != ["release-field.yml"]:
    fail("release.yml must be called exactly once, from release-field.yml (found %s)" % calls.get("release.yml"))
for wf, callers in calls.items():
    if wf not in ("release.yml", "rebuild-index.yml", "unpublish.yml"):
        fail("unexpected release-action workflow " + wf)

rel = (wf_dir / "release-field.yml").read_text()
need = {
    "signing_mode: external": "signing must be the official action's external mode",
    "signing_command: bash scripts/field-external-sign.sh": "the signing command must be scripts/field-external-sign.sh",
    "publish: ${{ inputs.mode == 'publish' }}": "publish must follow the explicit mode input",
    "default: build-only": "dispatch must default to build-only",
    "environment: " + b["publishEnvironment"]: "publishing must pass the protected environment",
    "bash scripts/check-signed-packages.sh --require": "publish must require the complete signed set",
    "bash scripts/check-published-releases.sh --gate": "publish must verify existing releases against the signed set",
    "bash scripts/check-published-releases.sh --complete": "publish must end with the catalog completeness check",
}
for k, why in need.items():
    if k not in rel:
        fail("release-field.yml: " + why + " (missing `%s`)" % k)
if re.search(r"signing_mode:\s*(inline|none)", rel) or "signing_key" in rel:
    fail("release-field.yml must not use inline/none signing or a signing_key")

# No signer, key or self-hosted machine behind the catalog: every job runs GitHub-hosted, and the
# action gets no runner override (its signing step runs field-external-sign.sh, which only verifies).
for p in sorted(wf_dir.glob("*.yml")):
    text = p.read_text()
    for word in ("self-hosted", "FIELD_SIGNING_RUNNER", "FIELD_LGX_SIGNER", "signing_command_image"):
        if word in text:
            fail("%s mentions %s; the catalog has no signing runner or signer" % (p, word))
if re.search(r"^\s+(runner|build_runners):", rel, re.M):
    fail("release-field.yml must not override the action's runners (GitHub-hosted only)")
if "vars." in rel:
    fail("release-field.yml must not read repository variables (build-only and publish need no configuration)")

# Paths the action may build: exactly the four Field modules.
paths = sorted(m["path"] for m in b["catalogued"])
want = sorted("submodules/field-wallet/" + x for x in (
    "modules/field_wallet", "modules/field_wallet_ui",
    "sdk/cpp/examples/testimonial-demo", "sdk/cpp/examples/testimonial-demo/ui"))
if paths != want:
    fail("catalogued module paths must be exactly: " + ", ".join(want))

# Signed packages live only at release/signed/<name>-<version>.lgx for a catalogued module/version.
allowed_lgx = {"release/signed/%s-%s.lgx" % (m["name"], m["version"]) for m in b["catalogued"]}
for f in subprocess.check_output(["git", "ls-files", "--", "*.lgx"], text=True).split():
    if not f.startswith("submodules/") and f not in allowed_lgx:
        fail("unexpected package file %s (signed packages go to release/signed/<name>-<version>.lgx)" % f)

# No signing code in the catalog (signing happens offline or in Field's protected environment).
sign_cmd = re.compile(r"\blgx\s+" + "sign" + r"\b(?!ature)")
for f in subprocess.check_output(["git", "ls-files"], text=True).split("\n"):
    if not f or f.startswith("submodules/") or f.endswith(".lgx"):
        continue
    runnable = f.startswith(("scripts/", ".github/")) or f.endswith(
        (".sh", ".bash", ".zsh", ".py", ".js", ".ts", ".yml", ".yaml", ".mk", "Makefile", ".nix"))
    pth = pathlib.Path(f)
    if runnable and pth.is_file() and sign_cmd.search(pth.read_text(errors="ignore")):
        fail("%s runs a signing command; the catalog only verifies" % f)

# No key material anywhere in the catalog's tracked files.
tracked = subprocess.check_output(["git", "ls-files"], text=True).split("\n")
for f in tracked:
    low = f.lower()
    if re.search(r"\.(jwk|pem|key|p12|pfx)$", low) or "/keys/" in "/" + low or low.startswith("keys/"):
        fail("key-like tracked file: " + f)
for f in tracked:
    if not f or f.startswith("submodules/") or f.endswith(".lgx"):
        continue
    pth = pathlib.Path(f)
    if pth.is_file() and pth.stat().st_size < 1_000_000:
        t = pth.read_text(errors="ignore")
        if re.search(r'"d"\s*:\s*"[A-Za-z0-9_-]{40,}"', t) or ("PRIVATE " + "KEY-----") in t:
            fail("private key material in " + f)

print("release routes OK: official action %s only, GitHub-hosted; external signing step verifies the committed "
      "signed packages (no signer, key or signing runner); no manual publish path; no secrets; four module paths"
      % action_sha[:12])
PY
