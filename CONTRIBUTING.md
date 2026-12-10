# Contributing to Atlas

Thanks for your interest. This repository is Atlas core: the Rust sync server, the Rust client
crates, the client core the apps load (`crates/atlas-bridge`) and the Dart client packages
(`dart/`). The todo app itself (the Flutter UI for Android, the web and the desktop) lives in
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo), with its own contributing guide;
UI bugs and features go there. This guide covers the setup, the checks and how changes get merged.
For a map of the code, start with [docs/architecture.md](./docs/architecture.md).

**Open pull requests against the `dev` branch**, not `main` (GitHub's default): `main` only
receives releases. See [Branches and releases](#branches-and-releases).

For anything larger than a small fix, open an issue first so we can agree on the approach before
you write code; a draft pull request early on is welcome too. A feature PR without an agreed
issue may be closed with a pointer here. Questions and ideas that are not bugs go to
[Discussions](https://github.com/atlastodo/atlas/discussions). Everyone taking part follows
the [Code of Conduct](./CODE_OF_CONDUCT.md).

The project has one maintainer, who decides what is merged. Issues and pull requests are triaged
about once a week; if your pull request has had no response after 7 days, comment on it to ping.
[.github/SUPPORT.md](./.github/SUPPORT.md) has the rest of what to expect.

## Scope

[ROADMAP.md](./ROADMAP.md) says where the project is going. Some things are out of scope for good,
so please don't start on them without asking:

- Anything that needs the server to read task content (server-side search, a server CalDAV
  endpoint): see [decision 0002](./docs/decisions/0002-no-caldav.md) and
  [0003](./docs/decisions/0003-plaintext-routing-fields.md).
- An app's own rules, screens or kinds in core: they belong in the app's definition and repository.
- Running several server instances, and telemetry or analytics of any kind.
- Weakening the sync protocol floor for old clients: see
  [decision 0004](./docs/decisions/0004-protocol-floor-only-rises.md).

## Good first contributions

- Issues labelled [`good first issue`](https://github.com/atlastodo/atlas/labels/good%20first%20issue)
  are small and self-contained; [`help wanted`](https://github.com/atlastodo/atlas/labels/help%20wanted)
  ones are bigger.
- Translations live with the apps (Atlas Todo's: its
  [CONTRIBUTING](https://github.com/atlastodo/atlas-todo/blob/main/CONTRIBUTING.md#adding-or-changing-ui-text)).
- Docs: anything in the self-hosting guide that tripped you up is worth a fix.
- Not code: testing a pre-release (a `-rc` Docker tag), reproducing someone else's bug report,
  or answering a question in Discussions all help.

## Development environment

The environment is defined with [devenv](https://devenv.sh) (Nix). It pins Rust, Dart, Node,
PostgreSQL, sqlx-cli and the other tools.

```sh
git clone https://github.com/<you>/atlas.git
cd atlas
git remote add upstream https://github.com/atlastodo/atlas.git
git fetch upstream
git switch -c my-change upstream/dev   # branch from dev: PRs target it
cp .env.example .env   # set JWT_SECRET (openssl rand -hex 32)
devenv shell           # enter the environment
devenv up              # start PostgreSQL; leave it running in its own terminal
db:migrate             # apply the migrations
dev                    # the server on :8080 with live reload (the API; a web app with STATIC_DIR)
```

- The first `devenv shell` builds sqlx-cli from source, which takes about a minute.
- devenv starts PostgreSQL on a free port and derives `DATABASE_URL` and `TEST_DATABASE_URL`
  from it. Keep database settings out of `.env`: devenv loads it and it would override them.
  The dev database is `atlas_dev`, the test database is `atlas_test`, and the user and password
  are both `atlas`.
- The server refuses to start without `DATABASE_URL` and a valid `JWT_SECRET`.
- `dev` serves the API alone, plus a web app when `STATIC_DIR` points at one (e.g.
  `STATIC_DIR=$(nix build --print-out-paths github:atlastodo/atlas-todo#web-dist)`). To work on
  an app against this server, run it from the app's repository.

### Without Nix

devenv is the supported setup, but nothing requires it. You need the Rust of
`rust-toolchain.toml`, Dart 3, PostgreSQL 16 or later and [cargo-nextest](https://nexte.st). The server applies its
migrations when it starts, so sqlx-cli is optional.

```sh
# PostgreSQL with the dev and test databases, here in Docker:
docker run -d --name atlas-pg -p 5432:5432 \
  -e POSTGRES_USER=atlas -e POSTGRES_PASSWORD=atlas -e POSTGRES_DB=atlas_dev postgres:16
docker exec atlas-pg createdb -U atlas atlas_test

export DATABASE_URL=postgres://atlas:atlas@localhost:5432/atlas_dev
export TEST_DATABASE_URL=postgres://atlas:atlas@localhost:5432/atlas_test
export JWT_SECRET=$(openssl rand -hex 32)

cargo run -p atlas-server            # API on :8080, migrates on start
```

The exports last only for that terminal: run the server and the tests where you set them, or
put `JWT_SECRET` (not the database URLs) in `.env`. Install cargo-nextest with
`cargo install cargo-nextest --locked`.

The devenv scripts are short shell in `devenv.nix`. Without devenv, `test:all` and `lint` are:

```sh
# test:all (PostgreSQL running, TEST_DATABASE_URL set)
cargo nextest run --workspace
dart/test.sh                         # needs the Dart SDK

# lint
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --no-deps -- -D warnings
(cd dart && dart format --output=none --set-exit-if-changed .)
```

## Scripts

All of these run inside `devenv shell` (without it, see [Without Nix](#without-nix)).

| Script                   | What it does                                                          |
| ------------------------ | --------------------------------------------------------------------- |
| `dev`                    | the server (cargo watch) on :8080; a web app too with `STATIC_DIR`    |
| `deps:update`            | refresh what Dependabot can't (the Nix and devenv locks, Cargo.lock)  |
| `db:migrate`, `db:reset` | apply or reset the migrations                                         |
| `test:all`               | every test suite (see below)                                          |
| `lint`                   | rustfmt check, clippy, `dart format` check, the devenv.lock check     |
| `fmt`                    | rustfmt and `dart format`                                             |
| `core:build`             | build the client core's release archives into `dist-core/`            |
| `dart:test`              | format, analyze and test the Dart packages (`dart/test.sh`)           |
| `version:bump`           | release helper, maintainers only                                      |

The full-suite script is `test:all`, not `test`: a script named `test` collides with the shell
builtin.

## Tests

`test:all` runs, in order and stopping at the first failure:

1. `cargo nextest run --workspace`
2. `dart/test.sh`: builds the bridge, then formats, analyzes and tests each Dart package

`lint` runs `cargo fmt --check`, `cargo clippy --workspace --all-targets --no-deps -D warnings`,
the `dart format` check and the devenv.lock check.
`fmt` fixes the formatting.

Each package has its own runner. To run one test:

- Rust: `cargo nextest run -p atlas-server <name>`
- `dart/*`: `cd dart/atlas_client && dart test test/foo_test.dart`, with `ATLAS_BRIDGE_LIB` set to a
  built `libatlas_bridge.so` (as `dart/test.sh` does)

Where the tests live:

- `crates/atlas-core`: unit tests next to the code. No database needed.
- `crates/atlas-server/tests/`: integration tests over HTTP. They need PostgreSQL running
  (`devenv up`, or the container from [Without Nix](#without-nix)) and migrate
  `TEST_DATABASE_URL` themselves.
- `dart/*/test/`: each Dart package's tests.
- `manifests/`: the app manifests (entity kinds and their plaintext fields), compiled into the
  server and bundled by the clients; both sides test against them.
- `test-vectors/`: JSON fixtures. Conflict resolution, scope rules and recovery challenges are read
  by both the Rust and the Dart tests, so the two sides agree. The merge rule exists in Rust
  (`crates/atlas-client`) and in the server's SQL fold (`crates/atlas-server/src/sync/apply.rs`). If
  you change one side of that logic, change the other and extend the vectors.

## App rules and UI text

Core has no app's rules or UI text. Atlas Todo's (task rules, recurrence, quick add, filters,
the i18n catalogs) live in its repository,
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo), in the Flutter app; an app
tells core about its kinds with an app definition (see
[App definitions](docs/architecture.md#app-definitions)). A change there needs no change here.

## Commits and pull requests

- Commit messages and PR titles follow [Conventional Commits](https://www.conventionalcommits.org):
  `feat:`, `fix(server):`, `refactor(sync):`, `docs:`, … Release notes are generated from the
  commit log, so write the subject for users. The notes of each release also thank its
  contributors by name.
- Keep a PR to one change. Explain what and why, and how you tested it. The PR template has a
  short checklist.
- Run `lint` and `test:all` before you open the PR. CI runs the same checks.
- Add tests for new behaviour.
- Don't edit a version number. Versions move in lockstep across all manifests and only change
  in release commits.
- Don't commit secrets, `.env` files or build output (`target/`, `dist/`, `dist-core/`).
- Security problems go through [SECURITY.md](./SECURITY.md), not a public issue or PR.

### Branches and releases

Work lands on the long-lived `dev` branch; open pull requests against `dev`. `main` holds stable
releases only. As a contributor that is all you need: target `dev` and follow Conventional
Commits; the rest of this section is what the maintainer does. A push to `dev` only refreshes
the moving `dev` Docker image. The maintainer tags pre-releases (`v0.1.4-rc.1`) on `dev`,
and when one is good, merges `dev` into `main` through a pull request (`main` takes no direct pushes)
and tags the stable `v0.1.4`. Pre-releases go to
GitHub as prereleases, and to Docker as `0.1.4-rc.1`. Details in
[docs/releasing.md](./docs/releasing.md).

### What CI runs

GitHub Actions (`.github/workflows/ci.yml`) runs on every pull request and on pushes to `main`. A
push to `dev` runs it for the changed paths before building the `dev` image, and a tag runs
the full suite. Pull requests from forks need no secrets, so they get the same checks:

| Check          | What it runs                                                                  |
| -------------- | ----------------------------------------------------------------------------- |
| Lint           | devenv.lock against flake.lock                                                |
| Lint (Rust)    | `cargo fmt --check`, clippy with `-D warnings`                                |
| MSRV           | `cargo check` on the minimum Rust version (1.94)                              |
| Test (Rust)    | `cargo nextest run --workspace` against PostgreSQL 16                         |
| Core binaries  | the client core for Android, Linux and the web (`scripts/build-core-binaries.sh`) |
| Test (Dart)    | `dart/test.sh`: format, analyze and test the Dart packages                    |
| Audit (Rust)   | `cargo deny check` (allowed to fail)                                          |

The audits are informational, so a red audit check on a pull request does not block it.
Fixable advisories are fixed with a dependency bump, not ignored.

## Bug reports from the app

The app's _Report a problem_ screen sends a report to the server it is connected to. It shows up
in that server's admin panel, not in this repository. To report a bug in Atlas itself, open a
GitHub issue: here for the server and the client core, in
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo/issues) for the app and its
`atlas-todo` CLI.

## License

By contributing you agree that your contributions are licensed under the repository's
[AGPL-3.0-only](./LICENSE) license.
