# Atlas

[![CI](https://github.com/atlastodo/atlas/actions/workflows/ci.yml/badge.svg)](https://github.com/atlastodo/atlas/actions/workflows/ci.yml)
[![License: AGPL-3.0-only](https://img.shields.io/badge/license-AGPL--3.0--only-blue.svg)](./LICENSE)
[![Latest release](https://img.shields.io/github/v/release/atlastodo/atlas)](https://github.com/atlastodo/atlas/releases/latest)
![Status: pre-1.0](https://img.shields.io/badge/status-pre--1.0-orange.svg)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/atlastodo/atlas/badge)](https://scorecard.dev/viewer/?uri=github.com/atlastodo/atlas)

Atlas is a self-hostable, end-to-end-encrypted sync backend, and the core behind
[Atlas Todo](https://github.com/atlastodo/atlas-todo): the sync server you run (Rust +
PostgreSQL) and the client core apps are built on. Data is encrypted on your devices; the server
stores and relays it without being able to read it. Clients work fully offline, merge edits per
field when they reconnect, and can share encrypted projects with other people on the same server.

Core is generic: it knows no app's rules. An app describes itself in an app definition (its kinds
of entity, which of them belong to a shared project, which fields the server may read, and what a
commenter may add), and the server enforces that without ever seeing the content.

> **Status: pre-1.0.** Only the latest release gets fixes, and the sync protocol still changes:
> keep clients and server on recent versions. The encryption has not been independently audited;
> [SECURITY.md](./SECURITY.md) says what it protects against and what it does not. Keep a JSON
> export of anything you cannot afford to lose.

**Looking for the app?** The to-do app (web, Android and the Linux desktop), its screenshots,
features and downloads live in [atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo).
Try it at [app.atlastodo.dev](https://app.atlastodo.dev) (a test server that may be reset), or
self-host it with its image, `ghcr.io/atlastodo/atlas-todo` (this server plus the web app; see
its [self-hosting guide](https://github.com/atlastodo/atlas-todo/blob/main/docs/self-hosting.md)). Website:
[atlastodo.dev](https://atlastodo.dev).

## What is in this repository

- **The sync server** (`crates/atlas-server`): accounts, the encrypted op log, sharing, attachments,
  passkeys and the admin API, shipped as the `ghcr.io/atlastodo/atlas` image and as a NixOS
  module. It serves no app of its own: an app's web build is served by pointing `STATIC_DIR` at
  it, which the Atlas Todo image does.
- **The client core**, in Rust (`crates/atlas-client`): the sync protocol, end-to-end
  encryption, app definitions and API-token sessions. The apps load it through
  `crates/atlas-bridge`, attached to each release for Android, Linux and the web, and reach it
  from Dart through the packages in `dart/` (`atlas_core`, `atlas_client`, `atlas_sdk`).
  It is app-agnostic: each app's rules and command line live in the app's repository, on this
  core (Atlas Todo's `atlas-todo` CLI, Atlas Journal's `atlas-journal`, Atlas Vault's
  `atlas-vault` and its SecretSpec provider). See [docs/integrations.md](./docs/integrations.md).

## Architecture

```mermaid
flowchart TB
  apps["Atlas Todo apps<br/>(atlastodo/atlas-todo)"]
  cli["the apps' CLIs<br/>(atlas-todo, atlas-journal, atlas-vault)"]
  core["dart/atlas_client<br/>sync client, on crates/atlas-bridge (E2EE)"]
  rclient["crates/atlas-client<br/>Rust client core"]
  server["crates/atlas-server (Axum)"]
  atlascore["crates/atlas-core<br/>pure Rust: HLC and op types"]
  db[("PostgreSQL<br/>op log, per-user state, accounts, wrapped keys")]

  apps --> core
  cli --> rclient
  core <-->|"HTTPS + WebSocket<br/>(ciphertext ops)"| server
  rclient <-->|"HTTPS<br/>(ciphertext ops)"| server
  server --> atlascore
  server --> db
```

Clients record each edit as an operation on one field, stamped with a hybrid logical clock. The
newest stamp wins per field, so replaying operations in any order gives the same result. The
server keeps an append-only log per user and copies operations on shared projects to every
member. [docs/architecture.md](./docs/architecture.md) covers sync, the clock and the key
hierarchy, [docs/sync-protocol.md](./docs/sync-protocol.md) the wire format, and
[docs/decisions/](./docs/decisions/README.md) why the main choices were made.

## Self-hosting

You need Docker with Compose v2.24 or later. On NixOS, the repository flake has a
`services.atlas` module instead; see [NixOS](./docs/self-hosting.md#nixos).

```sh
git clone https://github.com/atlastodo/atlas.git
cd atlas
cp .env.example .env
# Edit .env and set:
#   POSTGRES_PASSWORD   e.g. the output of: openssl rand -hex 24
#   JWT_SECRET          e.g. the output of: openssl rand -hex 32
docker compose up -d
```

This runs the server alone: the API on <http://localhost:8080>, for the apps and the CLIs to sign
in to. It applies database migrations when it starts. Run compose commands from the repository
root so it reads the root `.env`. For Atlas Todo with its web app, run the
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo/blob/main/docs/self-hosting.md)
compose file instead: the same stack with the `ghcr.io/atlastodo/atlas-todo` image (its settings
are the ones documented here).

The port is published on localhost only. To use it from other devices, put a TLS reverse proxy in
front ([Caddy takes three lines](./docs/self-hosting.md#caddy)), or set `PORT_BIND=8080` in
`.env` to listen on every interface.

Signing up never makes anyone an admin. Create your account, then promote it:

```sh
docker compose exec server atlas-server promote you@example.com
```

The admin panel is an app's admin screen over the admin API (Atlas Todo: Settings → Admin, shown to admins only); the
admin API is in [docs/self-hosting.md](./docs/self-hosting.md#accounts-and-admins).

[docs/self-hosting.md](./docs/self-hosting.md) has the full settings reference, reverse-proxy
examples, backups, upgrades and closing registration.

Docker (with compose) is the supported way to run the server; the NixOS module is maintained on a
best-effort basis. The Android and desktop apps sign in to any server from the _Server_ field on
their sign-in screen; see [atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo).

## Getting help

- Questions, self-hosting help and ideas: [Discussions](https://github.com/atlastodo/atlas/discussions).
- Bugs and concrete feature requests for the server and the client core:
  [Issues](https://github.com/atlastodo/atlas/issues/new/choose). App bugs (UI, Android, desktop,
  accessibility) go to [atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo/issues).
- Vulnerabilities: privately, as [SECURITY.md](./SECURITY.md) describes, never in a public issue.

Atlas is a spare-time project with one maintainer. [SUPPORT.md](./.github/SUPPORT.md) says what
to expect, and [ROADMAP.md](./ROADMAP.md) where the project is heading.

## Development

The dev environment is [devenv](https://devenv.sh) (Nix). It provides Rust, Dart, Node and
PostgreSQL.

```sh
devenv shell           # enter the environment
cp .env.example .env   # then set JWT_SECRET
devenv up              # start PostgreSQL (in its own terminal)
db:migrate
dev                    # the server with live reload (STATIC_DIR=<dir> also serves a web app)
test:all               # all test suites
lint                   # rustfmt, clippy and dart format checks
```

[CONTRIBUTING.md](./CONTRIBUTING.md) covers the setup (including one without Nix), the test runners,
commit style and what CI checks; [docs/releasing.md](./docs/releasing.md) how a release is cut.

## Security model

Your password never leaves your device. The client derives a login hash for the server and a key
that unlocks your encryption keys. Field values are encrypted with AES-256-GCM before they sync,
and shared projects use a per-project key sealed to each member's public key.

The server sees who you are, which shared project an item belongs to (none for personal items),
when entities change, and attachment blob hashes. It cannot read item types, field names, titles,
notes, names or attachment contents.
A 24-word recovery phrase, shown at signup, is the only way back if you forget your password.
On servers that enable them, passkeys (with the WebAuthn PRF extension) can sign in and unlock your
data too, next to a password or instead of one.

There is no telemetry, analytics or crash reporting: the server talks to nothing but its database
(and an S3 bucket, if you configure one).

[SECURITY.md](./SECURITY.md) has the threat model, its limits and how to report a vulnerability.

## Repository layout

```
crates/atlas-core     Rust: HLC and op log types (pure, no I/O)
crates/atlas-server   Rust: Axum HTTP + WebSocket API over PostgreSQL (sqlx)
crates/atlas-client   Rust: client core (E2EE, sync, app definitions)
crates/atlas-bridge   Rust: the client core as a C ABI and WebAssembly, which the apps load
migrations/           sqlx migrations, the source of truth for the schema
dart/                 Dart: atlas_core (the bridge binding), atlas_client (sync client), atlas_sdk
manifests/            JSON app manifests (the kinds and fields the server reads), bundled by server and clients
test-vectors/         JSON fixtures shared by the Rust and Dart tests
docker/               Dockerfile and the compose stack (included by compose.yaml)
nix/                  Nix packages, the NixOS server module and its VM test
docs/                 Self-hosting, architecture, integration and release guides
```

## License

Copyright (C) 2026 The Atlas Todo contributors.

Atlas is licensed under the [GNU Affero General Public License v3.0 only](./LICENSE).
If you run a modified version as a network service, the AGPL requires you to offer its source
to your users.

Contributions are welcome; see [CONTRIBUTING.md](./CONTRIBUTING.md) and the
[Code of Conduct](./CODE_OF_CONDUCT.md).
