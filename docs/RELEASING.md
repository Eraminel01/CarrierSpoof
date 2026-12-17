# Releasing CarrierSpoof

Maintainer notes for cutting a release. The README stays user-facing; release
automation and secrets live here.

## Versioning

- Module version lives in `module/module.prop` (`version=vX.Y.Z`, integer
  `versionCode`). `module/webroot/index.html` shows the same version string.
- Hook version lives in `hook/app/build.gradle` (`versionName`, `versionCode`).
  `module/common.sh` `HOOK_VERSION_CODE` must match the hook `versionCode`;
  `hook/build-hook.sh` and `tools/verify.py` fail if they diverge.
- `CHANGELOG.md` needs a `## vX.Y.Z` section whose title matches the tag and
  `module.prop` version. Do not put dates in headings. CI extracts the body
  under that heading for `update.json` and the GitHub release notes; `v1.0.0`
  intentionally stays exactly `Initial release.`

## Local build

```sh
python3 tools/verify.py
./build.sh
```

`build.sh` clears stale `dist/` artifacts first, builds and signs the hook APK
through `hook/build-hook.sh`, and writes:

- `dist/carrier_spoof-vX.Y.Z.zip` — the module package (contains the bundled
  hook APK)
- `dist/carrier_spoof_hook-vX.Y.Z.apk` — standalone hook APK for manual use

The module zip is reproducible: staged files get mode bits (`0755` for module
scripts and `update-binary`, `0644` otherwise) and mtimes from
`SOURCE_DATE_EPOCH` (default `1767225600`, 2026-01-01T00:00:00Z), entries are
sorted, and `build.sh` verifies the archive contents and script modes.

## Signing material

Release signing uses a dedicated keystore, never the debug key and never a
committed file:

- `hook/keystore/carrier_spoof_release.jks` (PKCS12)
- `hook/keystore.properties` (`storeFile`, `storePassword`, `keyAlias`,
  `keyPassword`)

Generate once with:

```sh
./hook/gen-release-keystore.sh
```

The script applies `umask 077` and keeps `hook/keystore/` at `0700` and the
keystore/config files at `0600`. Both are gitignored. Back them up; losing the
key means future builds cannot install over existing releases.

`hook/build-hook.sh` verifies the built APK before publishing copies:

1. `apksigner` output must not be the Android debug certificate.
2. The APK signer SHA-256 must equal the pinned digest in
   `hook/expected-signer.sha256` (currently
   `613c31e02361dd3d09c29283c7eba1208266ca942346db637e2303939ff3411c`).
3. `keytool` must be available (missing `keytool` fails the build) and the APK
   signer must equal the certificate in the configured release keystore.

If the release key is ever rotated intentionally, update
`hook/expected-signer.sha256` in the same change and expect existing installs
to require manual reinstall.

## CI and GitHub release

The workflow is `.github/workflows/build.yml` and runs on pushes to `main`,
`v*` tags, and `workflow_dispatch`. Workflow-level permissions are
`contents: read`; action versions are pinned to commit SHAs.

Repository secrets required by the `build` job:

- `RELEASE_KEYSTORE_BASE64` — base64 of `hook/keystore/carrier_spoof_release.jks`
- `RELEASE_KEYSTORE_PROPERTIES_BASE64` — base64 of `hook/keystore.properties`

Encode them with `base64 < file` (single line on Linux CI; the workflow decodes
with `base64 -d`).

Jobs:

- **build** (all runs): check out, install JDK 17 and Android
  `platforms;android-34` + `build-tools;36.0.0` via the preinstalled SDK's
  `sdkmanager`, run `python3 tools/verify.py`, restore signing secrets, run
  `./build.sh`, and upload `dist/*.zip` + `dist/*.apk` as the
  `carrier-spoof-build` workflow artifact. Main builds stop here and succeed
  without publishing anything.
- **release** (only tags `v*`, `needs: build`, `contents: write`): download
  the artifact, check out the repo for `module.prop` and `CHANGELOG.md`, verify
  the tag matches `module.prop` version, compute the zip SHA-256, write
  `update.json` and `release-notes.md` locally from `CHANGELOG.md`, then create
  or update the GitHub release.

Release assets are intentionally limited to the module zip and `update.json`:

- `carrier_spoof-vX.Y.Z.zip`
- `update.json` (consumed by the module updater through `updateJson`)

The standalone hook APK remains a workflow artifact only and is not attached
to the release. `update.json` and `release-notes.md` are generated in CI and
gitignored at the repository root; never commit them.

## Carrier profiles

`python3 tools/build_profiles.py` regenerates `module/webroot/profiles.js`.
It caches sources under `tools/.cache/profiles/` (gitignored) with a
`.meta.json` recording each source URL and SHA-256. `--refresh` re-downloads
sources, and `--as-of YYYY-MM-DD` (or `PROFILES_AS_OF`) stamps the output; by
default it preserves the existing `profiles.js` `asOf` value so repeated runs
stay stable. `THIRD_PARTY_NOTICES.txt` is checked in and not rewritten by the
script.
