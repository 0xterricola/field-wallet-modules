# Terricola catalog

`0xterricola/terricola-modules` is a fork of
[logos-co/logos-modules-release-base](https://github.com/logos-co/logos-modules-release-base)
(`11382460`). It publishes independently built Logos Basecamp apps by 0xterricola through the
official [logos-modules-release-action](https://github.com/logos-co/logos-modules-release-action),
pinned to `2f90c4e2c5fe9299eea50928058ab993e0c3502a` (tag `v1.14`). Users add the catalog by
its raw URL:

    https://raw.githubusercontent.com/0xterricola/terricola-modules/main/logos-repo.json

The canonical repository is pinned as `catalogRepository` in `field-release.json`.
`logos-repo.json` (homepage, indexUrl), the publish route and every review tool check against it.
They do not rely on a redirect from an earlier name.

## Packages

The catalog can grow: every package is a catalogued entry in `field-release.json`. Adding one is a
reviewed change to `field-release.json` and to the module-path allowlist in
`scripts/check-release-routes.sh`. The four initial packages all come from one submodule,
`submodules/field-wallet`, pinned to `sourceRevision` / `sourceTree`:

| Package | Version | Path in the submodule |
|---|---|---|
| `field_wallet` | 0.2.0 | `modules/field_wallet` |
| `field_wallet_ui` | 0.2.0 | `modules/field_wallet_ui` |
| `testimonial` | 0.1.0-sandbox | `sdk/cpp/examples/testimonial-demo` |
| `testimonial_ui` | 0.1.0-sandbox | `sdk/cpp/examples/testimonial-demo/ui` |

## One release route

`release-field.yml` is the only workflow that builds or publishes. It calls the official action's
`release.yml` once per selected module, one at a time (`max-parallel: 1`).

- **`build-only` (the default):** runs with `publish: false`, for one module or all. The action
  builds, merges and verifies each package, and keeps it unsigned as a run artifact. The
  `manifests` job then records, in the run's `field-expected-manifests` artifact (provenance
  schema 2):
  - each package's complete canonical manifest, exact unsigned sha256 and size, and artifact
    name, id and digest;
  - the run id and attempt;
  - the repository, catalog commit, source revision and tree, and the action, tool and lgx pins.
- **A reviewed set:** `scripts/collect-expected-set.sh` assembles set A and set B from independent,
  fresh, single-module build-only runs, one run per module in each set. It validates each run on
  its own and requires identical manifests in A and B. It then writes `release/expected/` (the
  manifests and `set.json`), plus a signing handoff outside the catalog. A module that never got
  a runner costs only a retry of that module.
- **Signing, outside the catalog:** set A's exact unsigned packages are signed offline. They are
  committed once at `release/signed/<name>-<version>.lgx` and pinned in
  `release/signed/handoff-set-<set sha256:16>.json`, which is bound to the exact set. Those
  files are never changed afterwards; the history is checked.
- **`publish`:** requires approval in the `field-catalog-publish` environment, from `main` of the
  canonical repository.
  - **Before approval:** the plan requires the complete approved signed set and checks every
    existing release against its signed package (`scripts/check-published-releases.sh --gate`).
  - **Building:** one module or all may be published, and a module can be retried on its own.
    The action builds again and calls `scripts/field-external-sign.sh` (`signing_mode:
    external`) **before** any publish step. That script does not sign. It checks:
    - the source binding and the canonical repository;
    - that the committed signed package was recorded for the reviewed set's set A;
    - its sha256, its signature, and that the signer is the expected public DID;
    - that the complete manifest is identical to the reviewed one and to the package just built.
  - **Publishing:** the action publishes that signed package as `<name>-v<version>`, and never
    replaces a published version.
  - **Status:** `catalog-status` reports `COMPLETE n/n` only when every catalogued package is
    published exactly as signed. Otherwise it reports `PARTIAL k/n` and fails.

The catalog holds no key, signer or signing runner, and passes no secret.

## What differs from the base

| | Base | This catalog |
|---|---|---|
| Release workflows | `_release-module.yml`, `release-all.yml`, the per-module template, `scripts/add-module.sh`, `scripts/catalog.sh` | **removed**; only `release-field.yml` |
| Action | `@v1` | `@2f90c4e2…` everywhere; the release tool is checked out at `565d5b3b…` (`v1.5`, the same ref the action uses internally) |
| Signing | `none` (`trustedSigners: []`) | `external`: `scripts/field-external-sign.sh` verifies the offline-signed, committed package and hands it back; exactly one `{did, name}` signer, `Field Wallet Release` |
| Source | one submodule per module | one submodule for the initial four package paths, checked by `scripts/check-source-binding.sh` |
| Guard | — | `scripts/check-release-routes.sh` runs in `validate-repo.yml` and before every release. It fails if any of these appear: another workflow, a manual `gh release`/upload/tag/push, a local reusable workflow, another action ref, inline or no signing, a runner override, a self-hosted runner or repository variable, signing code, a package file outside `release/signed/`, any secret, any module path not on the allowlist, key material, or a missing publish gate. |

Variants: `darwin-arm64`, set in `field-release.json`.

Rollback: **Unpublish module / version** (`unpublish.yml`) defaults to a dry run.
