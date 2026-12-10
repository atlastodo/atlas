# Releasing Atlas core

A core release carries the server image and the client core the apps load
(`atlas-core-X.Y.Z-{android,linux-x86_64,web}.tar.gz`); the Dart packages (`dart/`) are consumed as
git dependencies at the tag. The apps are released from their own repositories: the todo app (Android,
desktop, the web app tarball and the `atlas-todo` CLI) from
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo), the `atlas-journal` CLI from
[atlastodo/atlas-journal](https://github.com/atlastodo/atlas-journal), the `atlas-vault` CLI and
`secretspec-provider-atlas` from [atlastodo/atlas-vault](https://github.com/atlastodo/atlas-vault);
each builds on a core release (its core archives, Dart packages or `atlas-client` crate, by tag). The server
image is the server alone, with no app's web build: Atlas Todo publishes its own image on top of it
(`ghcr.io/atlastodo/atlas-todo`), and any other web build is served through `STATIC_DIR`.
Up to 0.1.15 a core release also carried the `atlas` CLI, the SecretSpec provider and
`@atlastodo/shared`, and up to 0.1.x the npm packages `@atlastodo/client-core` and `@atlastodo/sdk`
(which Atlas Journal and Atlas Vault still use at 0.1.x).

## Versioning

Versions are lockstep across every manifest: `Cargo.toml`, our crates in `Cargo.lock` and each
`dart/*/pubspec.yaml`. Never hand-edit one. Run
`version:bump <x.y.z|x.y.z-rc.N|patch|minor|major>` in `devenv shell` (`scripts/bump-version.sh`):
it rewrites them all, verifies they agree and, when the version
changes, `RELEASE_NOTES.md` (`--no-notes` skips that). Re-running it with the current version only
verifies. Only `X.Y.Z` and `X.Y.Z-rc.N` are accepted, and `patch|minor|major` need a stable
current version.

A stable release's notes list the commits since the last stable tag, so they carry what its rcs
did; an rc lists the commits since the last tag of any kind. Review them in the diff: they become
the GitHub Release notes.

A stable release that starts a new minor version (0.2.0, 0.3.0) opens its notes with what
operators and users must know to upgrade, from [upgrading.md](./upgrading.md): add that section
by hand in the review, above the generated lists, and keep upgrading.md itself current.

## Cutting a release

Work lands on the long-lived `dev` branch; `main` is stable-only and takes pull requests alone
(merge commits, CI must pass, no bypass).

**Pre-release**, tagged by hand on `dev`:

1. `version:bump 0.1.4-rc.1` (then `-rc.2`, and so on).
2. Commit as `chore(release): v0.1.4-rc.1`, `git tag v0.1.4-rc.1`, `git push origin dev v0.1.4-rc.1`.

**Stable**:

1. On `dev`, `version:bump 0.1.4` and commit `chore(release): v0.1.4`.
2. Open a PR from `dev` to `main` and merge it.
3. `git tag v0.1.4` on the merged `main` and push the tag.
4. Fast-forward `dev` to `main`: `git checkout dev && git merge --ff-only origin/main && git push`.

The moving `dev` Docker tag is not tied to rcs: every push to `dev` runs CI for the changed paths
and, if it passes, publishes the image as `dev` (`dev-image.yml`). Release commits and docs-only
pushes are skipped. There is no dev server; hosted instances stay on stable releases.

## What the release workflow does

A `v*` tag runs `.github/workflows/release.yml`:

- **CI**: the full lint and test suite (`ci.yml`).
- **Prepare**: checks that the tag equals Cargo.toml's version and takes the `## vX.Y.Z`
  section of `RELEASE_NOTES.md` as the release notes. It runs in the `release` environment, so
  that environment's protection rules gate the release.
- **Docker** (`docker.yml`, shared with `dev-image.yml`): the third-party notices, then the server
  image per architecture (linux/amd64, plus linux/arm64 once the repository is public, since
  GitHub's arm64 runners are free only there), each pushed by digest with its build cache in a
  `buildcache-<arch>` tag, then merged into the multi-arch `ghcr.io/<owner>/<repo>` with the
  tags `X.Y.Z`, `X.Y` and `latest`, an SBOM, BuildKit provenance and a GitHub build provenance
  attestation. The image is the server alone; the todo app's repository publishes
  `ghcr.io/atlastodo/atlas-todo` on top of it, pinned to a core release.
- **Core binaries**: `scripts/build-core-binaries.sh` builds `crates/atlas-bridge` and packs it as
  `atlas-core-X.Y.Z-android.tar.gz` (`jniLibs/<abi>/libatlas_bridge.so` for arm64-v8a, armeabi-v7a
  and x86_64), `atlas-core-X.Y.Z-linux-x86_64.tar.gz` (`libatlas_bridge.so`) and
  `atlas-core-X.Y.Z-web.tar.gz` (`atlas_bridge.js`, the wasm-bindgen glue, and
  `atlas_bridge_bg.wasm`), each with the licence.
- **GitHub Release**: creates the release, or updates it on a re-run, with the core archives, `THIRD_PARTY_NOTICES.txt` and `SHA256SUMS.txt`, and a build provenance
  attestation for the core archives (`gh attestation verify <file> --repo atlastodo/atlas`).

A tag that contains `-` (`v0.1.4-rc.1`) is a prerelease: the GitHub Release is marked prerelease
and never "latest", and the image gets only `0.1.4-rc.1` (never `latest`).

**Third-party notices**: `scripts/third-party-licenses.mjs` lists the licences of the Rust crates
the server ships. The image carries it as `/usr/share/doc/atlas/THIRD_PARTY_NOTICES.txt` and the
release attaches it; `deny.toml` (cargo-deny) gates which licences those crates may have.

**GHCR visibility**: the first push to GHCR creates the package as private, so `docker pull` needs
a login until it is made public (Package settings → Danger Zone → Change visibility). That cannot
be undone, and it publishes every tag, including the `buildcache-*` tags, which hold the source
tree. To check the package from the CLI, first run
`gh auth refresh -s read:packages,write:packages`. Images go to GHCR only; the Docker Hub mirror
(`atlastodo/atlas`) and the `ghcr.io/atlastodo/atlas-todo` alias were dropped after 0.1.16 (the
alias name now belongs to the todo app's image).

## Secrets and variables

Set these under Settings → Secrets and variables → Actions. `GITHUB_TOKEN` is provided
automatically and is used for GHCR and the release. A ruleset keeps `v*` tags from being moved or
deleted, and the `release` environment is limited to `v*` tags.

Core needs no secret or variable of its own.

The app's signing and store secrets (`ANDROID_*`, `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`) and
variables (`PLAY_STORE_TRACK`, `PLAY_STORE_PRERELEASE_TRACK`, …) belong to atlastodo/atlas-todo; core no
longer reads them.

## The apps

Core pins nothing of the apps and builds none of them. Each app pins a core release (its
core archives and Dart packages, the `atlas-client` git tag and, for the todo app, the base of its
image)
and moves it with its `deps:update`; a core release reaches an app through that.

## Using the core from an app

A Flutter app depends on the Dart packages by git tag:

```yaml
dependencies:
  atlas_client:
    git:
      url: https://github.com/atlastodo/atlas
      path: dart/atlas_client
      ref: vX.Y.Z
```

and on nothing else of core: `atlas_client` re-exports what a host app needs of `atlas_core`
(`coreReady`, to call before any other client code, and `CoreError`). Don't add `atlas_core` as a
dependency of the app: `atlas_client` reaches it by a relative path, which pub resolves to the
tag's commit, so a second `ref: vX.Y.Z` for it is a different source and resolution fails.

The app also fetches the core archives of the same release at build time
(`https://github.com/atlastodo/atlas/releases/download/vX.Y.Z/atlas-core-X.Y.Z-<target>.tar.gz`,
checked against the release's `SHA256SUMS.txt`): the Android `jniLibs/` into the app's
`android/app/src/main/jniLibs/`, the Linux library next to the executable (`lib/`, where
`atlas_core` looks for it), the web build under `web/core/` with `index.html` loading it.

## Releasing from a fork

The image goes to `ghcr.io/<your account>/<repo>` and the release to your repository without any
setting.
