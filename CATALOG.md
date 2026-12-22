# Terricola catalog

`0xterricola/terricola-modules` is a fork of
[logos-co/logos-modules-release-base](https://github.com/logos-co/logos-modules-release-base)
(`11382460`). It releases through the official
[logos-modules-release-action](https://github.com/logos-co/logos-modules-release-action), pinned to
`2f90c4e2c5fe9299eea50928058ab993e0c3502a` (tag `v1.14`). It publishes independently built Logos
Basecamp apps by 0xterricola, starting with the four Field and Testimonial packages below. Users add
this repository by its raw URL (the canonical name, pinned as `catalogRepository` in
`field-release.json`):

    https://raw.githubusercontent.com/0xterricola/terricola-modules/main/logos-repo.json

## Modules

All four come from one submodule, `submodules/field-wallet`, pinned to the revision in
`field-release.json`:

| Module | Path in the submodule |
|---|---|
| `field_wallet` | `modules/field_wallet` |
| `field_wallet_ui` | `modules/field_wallet_ui` |
| `testimonial` | `sdk/cpp/examples/testimonial-demo` |
| `testimonial_ui` | `sdk/cpp/examples/testimonial-demo/ui` |

## One release route

`release-field.yml` is the only workflow that builds or publishes. It calls the official action's
`release.yml` once per module, for exactly these four paths. It has two modes:

- **`build-only` (the default):** runs with `publish: false` and needs no signing
  configuration. The action builds, merges and verifies each package, and keeps it unsigned as a
  run artifact. A follow-up job records each package's complete manifest and sha256 in the
  `field-expected-manifests` artifact. You review the manifests and commit them under
  `release/expected/`.
- **Signing, outside the catalog:** those exact unsigned packages are signed offline. They are
  committed once, at `release/signed/<name>-<version>.lgx`, and pinned by sha256 in
  `release/signed/handoff-<run>.json`. Those files are never changed afterwards; the history is checked.
- **`publish`:** requires approval in the `field-catalog-publish` environment and is allowed only
  from `main`. The action builds again on GitHub-hosted runners and calls
  `scripts/field-external-sign.sh` (`signing_mode: external`) **before** any publish step. That
  script does not sign. It checks the source binding and the committed signed package's sha256,
  that the signature verifies, and that the signer is the expected public DID (the one
  `logos-repo.json` trusts). It also requires the complete manifest to be identical to both the
  reviewed build-only manifest and the package just built. The action publishes that signed
  package as `<name>-v<version>` only after the script succeeds, and never replaces a published
  version.

The catalog holds no key, signer or signing runner, and passes no secret.

## What differs from the base

| | Base | This catalog |
|---|---|---|
| Release workflows | `_release-module.yml`, `release-all.yml`, the per-module template, `scripts/add-module.sh`, `scripts/catalog.sh` | **removed**; only `release-field.yml` |
| Action | `@v1` | `@2f90c4e2…` everywhere; the release tool is checked out at `565d5b3b…` (`v1.5`, the same ref the action uses internally) |
| Signing | `none` (`trustedSigners: []`) | `external`: `scripts/field-external-sign.sh` verifies the offline-signed, committed package and hands it back; exactly one `{did, name}` signer, `Field Wallet Release` |
| Source | one submodule per module | one submodule, with four module paths, checked by `scripts/check-source-binding.sh` |
| Guard | — | `scripts/check-release-routes.sh` runs in `validate-repo.yml` and before every release. It fails if any of these appear: another workflow, a manual `gh release`/upload/tag/push, a local reusable workflow, another action ref, inline or no signing, a runner override, a self-hosted runner or repository variable, signing code, a package file outside `release/signed/`, any secret, any other module path, or key material. |

Variants: `darwin-arm64`, set in `field-release.json`.

Rollback: **Unpublish module / version** (`unpublish.yml`) defaults to a dry run.
