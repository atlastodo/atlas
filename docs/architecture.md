# Architecture

Atlas Todo is local-first. Each client keeps a full copy of its user's data and edits it
offline. The server stores and relays encrypted edits between devices and between the members
of a shared project. It never needs to read the content.

This page is the reference for how things work. [SECURITY.md](../SECURITY.md) says what is and
is not protected, [self-hosting.md](./self-hosting.md) covers running a server,
[sync-protocol.md](./sync-protocol.md) is the wire contract, and [decisions/](./decisions/README.md)
records why the main choices were made.

## Components

The apps (`apps/mobile`, `apps/electron`) live in their own repository,
[atlastodo/atlas-todo](https://github.com/atlastodo/atlas-todo), on the client core of this one;
every `apps/` path on this page is in that repository. Core pins nothing of the apps: the todo
app pins a core release, and its image (`ghcr.io/atlastodo/atlas-todo`) is this server image plus
its web build.

| Path                  | Language          | Role                                                                                                                                                                         |
| --------------------- | ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `crates/atlas-core`   | Rust              | The hybrid logical clock, the op log types and the bundled app manifest registry. No I/O.                                                                                    |
| `manifests/`          | JSON              | One manifest per app of the suite (`todo.json`): its entity kinds, their wire kinds and their public and plaintext fields. Compiled into the server, bundled by the clients. |
| `crates/atlas-server` | Rust (Axum, sqlx) | HTTP and WebSocket API over PostgreSQL: accounts, sync, sharing, key distribution, attachments, admin. Also serves the web app.                                              |
| `migrations/`         | SQL               | The schema. Applied by the server at startup.                                                                                                                                |
| `crates/atlas-client` | Rust              | The client core: end-to-end encryption, the wire codec, conflict resolution, app definitions and the scope engine, API-token sessions and sync. The apps' CLIs build on it.  |
| `crates/atlas-bridge` | Rust              | The client core as one JSON `call(method, args)`, exported as a C ABI and through wasm-bindgen: what the apps load, shipped as release archives per platform.               |
| `dart/`               | Dart              | `atlas_core` (the bridge through dart:ffi or, on the web, its WebAssembly build), `atlas_client` (API client, accounts, passkeys, sharing, the sync engine), `atlas_sdk`.    |
| `test-vectors/`       | JSON              | Shared fixtures (crypto, conflicts, field policy, scope rules, API tokens), read by both the Rust and the Dart tests.                                                       |

## How the clients share code

There is one UI codebase, the todo app's Flutter app. It runs on Android, the web (served by the
server at `/`, calling the API at `/api` on the same origin) and Linux desktop. Its sync and
encryption go through `dart/atlas_client`, which runs every cryptographic and protocol rule in the
Rust core (`crates/atlas-bridge` over `crates/atlas-client`): through dart:ffi on Android and
desktop, and through the WebAssembly build in the browser. The app's own domain logic and local
store live in its repository.

Up to 0.1.x the clients were a React Native + Expo app with an Electron shell on the TypeScript
client core (`@atlastodo/client-core`), which Atlas Journal and Atlas Vault still use at 0.1.x. Some
sections below name a TypeScript file of that core where the Rust or Dart one has the same role.

## Data model

Every piece of user data is an entity: a bag of named fields with a client-generated UUIDv7 id,
of a kind its app defines (todo's include `task`, `project`, `section`, `comment` and `activity`;
see [App definitions](#app-definitions)). The engine has no list of an app's kinds.

Clients never update rows in place. Every change is an operation: it sets one field or deletes
the entity (`"op": "delete"`, a tombstone), and its id makes pushes idempotent. Clients hold
operations by real kind and field name. On the wire (sync protocol 7,
[decision 0006](./decisions/0006-opaque-sync-metadata.md)) the server sees only a wire kind, the
scope whose key encrypted the op, and an opaque per-entity tag for the field:

```json
{
  "id": "<uuid>",
  "entity": "todo.sealed",
  "entity_id": "<uuid>",
  "scope": "<project uuid, or null>",
  "op": "set",
  "field": "<tag: 32 hex digits>",
  "value": { "__enc": 3, "kid": "dek", "iv": "…", "ct": "…" },
  "ts": { "wall_ms": 1767225600000, "counter": 0, "node": "<device uuid>" }
}
```

The real kind and field travel inside the value (see [Field values](#field-values)). Codecs:
`crates/atlas-client/src/wire.rs` and `dart/atlas_client/lib/wire.dart`; the server's types are
`WireKind` and `WireOperation` in `atlas-core`.

## Apps and manifests

Atlas is becoming a suite of end-to-end encrypted apps (todo, journal and the vault now; notes
later) on one generic server and one account. Each app has a first-party manifest in
`manifests/<app>.json`: its id, a display name, a version, and its entity kinds, each with the
wire kind it travels as, the `public_fields` that keep their names on the wire, the
`plaintext_fields` whose values stay readable, and the `legacy_plaintext_fields` that rows written
before protocol 7 carry. The manifests are part of the release: `atlas-core` compiles
them in (`manifest.rs`, the `Registry`), and `dart/atlas_client` bundles the same files
(`policy.dart`), so server and clients read one table. Operators never load a manifest from
disk. Bump a manifest's `version` whenever its kinds or their fields change.

Todo's kinds keep their original bare names (`task`, `project`, …); every later app must
namespace its kinds as `<app>.<kind>` (`notes.note`), which the registry enforces. The registry
maps each kind to its app by wire name. The server matches only on wire kinds, which stay a closed
enum (`WireKind`); the Rust `EntityKind` enum names the kinds the manifests list, which rows
written before protocol 7 carry as their wire kind, and a test keeps the two in step. A new kind
of an existing app is not a manifest change: see [App definitions](#app-definitions).

Enablement has two levels:

- Instance: `ATLAS_APPS` (default `todo`; `todo,journal,vault` to offer Atlas Journal and Atlas Vault) names the bundled apps the server offers. An id the
  release does not bundle stops the server at startup.
- Account: the `account_apps` table (`user_id`, `app`, `enabled_at`). A trigger gives every new
  user row `todo`, and the migration backfilled existing accounts. `GET /auth/apps` lists the
  instance's apps with the caller's enablement and `PUT /auth/apps/:app` enables one; both take
  an interactive session (an API token gets `403 interactive_session_required`).

The release bundles `todo`, `journal` (Atlas Journal: `journal.entry`, `journal.preference`,
every field encrypted) and `vault` (Atlas Vault: `vault.item`, `vault.folder`,
`vault.preference`, every field encrypted). Their clients are separate apps; this repository
ships their manifests and the server rules (the token policy), and their rules, CLIs and clients
live in the apps' repositories, as todo's do: atlastodo/atlas-journal (`atlas-journal-rules`, the
`atlas-journal` CLI) and atlastodo/atlas-vault (`atlas-vault-rules`, the `atlas-vault` CLI,
`secretspec-provider-atlas`, and `itemRules.ts` and `VaultClient` in `@atlastodo/vault-core`).
Both are personal, so they register no app definition beyond their manifests.

A manifest may also carry an `api_tokens` policy (`expiry_required`, `max_lifetime_days`,
`write_by_default`, `exclusive`; `TokenPolicy` in `atlas-core`, `token_policy_for` in atlas-client) that the
server enforces for every API token that includes the app, taking the strictest when a token is
for several. The vault's requires an expiry at most 365 days out and makes tokens read-only
unless writes are opted in, and is `exclusive`: a vault token is for the vault alone (400
`api_token_app_exclusive` otherwise), so no other app's key travels with a vault secret and its
write flag means one thing; see [API tokens](#api-tokens).

#### App-scoped sessions

All of an account's apps share one partition and one sequence, but each client syncs only its
own apps: a request names them in `x-atlas-sync-apps` (`apps.rs`, `SessionApps`), and a request
without the header is a todo session, which every client predating the header is. A session's
apps are its scope intersected with the apps enabled for the instance and the account.

- Pull, the snapshot, the WebSocket backfill and live stream, and `GET /auth/export` serve only
  the session's apps. Pull and the snapshot filter in SQL on the kinds of those apps. A pull that
  is caught up answers the partition head as its cursor, read before the ops (every seq up to the
  head is committed, see [One lock for sync writes](#one-lock-for-sync-writes)), so a Journal
  client's cursor moves past todo's ops and the reverse.
- The hub broadcasts each partition's live batch once; every socket narrows it to its session's
  apps and keeps `from` and `cursor`, so a batch of another app's ops arrives as an empty message
  that moves the cursor without a gap. The socket's scope is the one its ticket request named.
- Push refuses an op outside the scope with 403 `app_not_enabled`, scope `session`; an app the
  instance or account has off is scope `instance` or `account`.
- An app named in the header must be enabled, or the request is 403: a cursor that walked past
  the app's ops unseen would lose them for that client. A request without the header keeps the
  older behaviour of hiding a switched-off todo silently. Hidden data is kept and comes back,
  from the snapshot, once the app is enabled again.
- A cursor belongs to the scope it was pulled under. A client changing its scope bootstraps from
  the snapshot again.
- Fan-out to a shared project's members skips members whose account lacks the op's app.
- The scope needs no protocol bump: it is optional and defaults to todo. Clients detect it by the
  `app_scoped_sync` capability.

#### Journal is personal

Journal v1 has no sharing. Push resolves fan-out through `may_fan_out` and the project matches in
`sync/push.rs`, which list every `WireKind` with no wildcard arm: `journal.sealed` is owner-only,
its ops have no scope (the server refuses one), and they never reach another partition. A new
wire kind fails to compile until it chooses.

The vault is personal in v1 too, for the same reasons and the same way: its kinds are owner-only
in those matches and the server reads none of their fields, so it sees an item's id and the
times it changed, never its type, name, folder or URLs. Item, folder and field names are
encrypted like the secrets. Sharing a collection of items with a person or a machine (on the
project-key machinery) is later work.

#### Enabling an app

enabling an app on the client (`crates/atlas-client/src/crypto/root_key.rs`) generates the app's 32-byte key and X25519
identity, wraps them under the root ([Account root key](#account-root-key)), stores them with
`PUT /auth/app-keys/:app` and then enables the app with `PUT /auth/apps/:app`. The key is set once:
a device that loses a race gets 409 `key_already_stored`, loads the stored row from
`GET /auth/root-key` and opens it, so both devices end with one key. It needs the unlocked root:
an account from before root keys migrates at its next password sign-in or unlock (`ensureRootKey`)
and can enable apps after that. Both routes are interactive only, and both take only an app this
build bundles and the instance offers: `PUT /auth/app-keys/:app` answers 400 for an unbundled id
and 403 `app_not_enabled` (scope `instance`) for one `ATLAS_APPS` leaves out (`PUT /auth/apps/:app`
answers 404 and 403), so no key row lands under the root for an app nothing can use. The
`app_keys` of signup, migration and recovery must name bundled apps too.

### App definitions

The engine knows no app's rules. A manifest is the server's half of an app: its wire kinds and
the fields the server acts on. The client's half is an **app definition**, which the app
registers at start-up (`registerApp` in `dart/atlas_client/lib/policy.dart`,
`atlas_client::apps::register_app` in Rust) and which lives in the app's repository (todo's is
`@atlastodo/todo-core` and `atlas-todo-rules` in atlastodo/atlas-todo):

```json
{
  "app": "todo",
  "kinds": {
    "task": { "scope": [{ "field": "project_id" }] },
    "comment": {
      "scope": [{ "field": "task_id", "kind": "task" }],
      "actor_field": "author_id",
      "access": "contribute"
    },
    "activity": {
      "scope": [{ "field": "task_id", "kind": "task" }, { "field": "project_id" }],
      "actor_field": "actor_id"
    },
    "label": {}
  }
}
```

- **Kinds.** A kind the manifest does not list travels as `<app>.sealed` with every field
  encrypted; the server never learns it exists. So a new kind, field or link is the app's
  change alone. Only a kind the server must read something of (a public field, a share
  container) needs a manifest change here.
- **`scope`** says which key encrypts an entity, which is also the scope the server routes and
  authorizes it by. `"self"`: the entity is a share container (a project; only, and every, kind
  travelling as `<app>.project`). Links: the first one set wins; `{ field }` names the project,
  `{ field, kind }` an entity whose scope it takes, recursively. No rule: personal. The same
  rules decide which fields a batch must read to scope its ops, and what a move or a first share
  re-encrypts (`rescopeEntity`, `rescopeProject`).
- **`actor_field`** names the account that wrote an entry: an op setting it to anyone but the
  account that pushed it is dropped as forged, and only that account re-writes it.
- **`access`** is the kind's access class ([decision 0008](./decisions/0008-access-classes.md)):
  `edit` (the default) for the project's content, which in a shared project only editors and
  owners write, or `contribute` for members' own entries, which any member writes and a commenter
  only their own. The engine marks every op with it, the server enforces it by role, and a client
  drops an op marked `contribute` whose real kind is `edit`. Core knows the two classes, never
  which kinds use them.

`registerApp` refuses a definition the server would not accept: an app without a bundled
manifest, another app's kind, an un-namespaced kind of a later app, a wire kind other than the
manifest's or `<app>.sealed`, links in an app without share containers, a link to an unknown kind,
or a cycle. `test-vectors/scope_rule_vectors.json` pins all of this for both clients, with a test
app whose kinds core has no code for. Sharing itself (projects as share containers, members and
roles, project keys), blob storage for attachments and accounts stay the engine's.

### Discovery

`GET /discovery` is public and reads no database (here with `ATLAS_APPS=todo,journal,vault`):

```json
{
  "service": "atlas-server",
  "version": "0.1.11",
  "protocol_version": 6,
  "min_protocol_version": 6,
  "capabilities": [
    "api_tokens",
    "app_manifests",
    "account_apps",
    "root_key",
    "app_scoped_sync",
    "app_scoped_api_tokens",
    "api_token_policies"
  ],
  "apps": [
    { "id": "todo", "name": "Atlas Todo", "version": 1 },
    { "id": "journal", "name": "Atlas Journal", "version": 1 },
    { "id": "vault", "name": "Atlas Vault", "version": 1 }
  ]
}
```

It sits next to every other route (at `/` and under `/api`), not at `/.well-known/atlas`: clients
know the server by its API base URL, which may be a path such as `https://host/api` behind a
proxy, and a well-known path at the origin root could belong to something else there.
`protocol_version` is the newest sync protocol the server speaks (`SYNC_PROTOCOL`),
`min_protocol_version` the oldest client it accepts. Capabilities are only ever added.

The client's discovery call (`crates/atlas-client/src/discovery.rs`, `api.dart`) reads it. A server that predates the endpoint answers
404, or the web app's HTML in its place, and counts as legacy: protocol 1, no capabilities, todo.
`assertServerCompatible` checks a minimum protocol, capabilities and apps and throws
`ServerIncompatibleError`; the app runs it before signing in or up (`auth/serverCompat.ts`) and
says the server must be updated, or does not offer the app.

## Hybrid logical clock and last-writer-wins

Each device has a hybrid logical clock (HLC). A timestamp is `(wall_ms, counter, node)`:

- `wall_ms` follows the device's clock but never goes backwards.
- `counter` breaks ties within the same millisecond, so each stamp is strictly greater than the
  last one the device issued.
- `node` is the device id. It is the final tiebreak, so any two timestamps are ordered.

Receiving an operation moves the clock past its timestamp, so the next local edit wins over it.
The server refuses operations stamped more than five minutes ahead of its own clock. A client
likewise ignores a received timestamp that far ahead when it moves its clock, because one bad
timestamp would otherwise make every later local edit look too far in the future.

Merging is per field: the write with the greatest timestamp wins. The rule only compares
timestamps, so applying the same operations in any order gives the same state. Retries,
duplicates and out-of-order delivery are harmless. In Postgres the same ordering is a row
comparison on `(wall_ms, counter, node)`.

A delete is a tombstone with its own timestamp. Field writes older than the tombstone are
hidden. A field written after the tombstone is visible again, so an edit made after a delete
brings the entity back.

The rule runs on every client (`crates/atlas-client`) and on the server, which folds each pushed
op into the snapshot state with the same comparison. `test-vectors/conflict_vectors.json` holds
the cases both resolve; the server test pushes them one at a time and in reverse as one batch.

What this means in practice:

- Merging is per field, not per character. When two devices edit the same note offline, the
  later edit wins whole; the other is not merged in. Different fields of one task (title on one
  device, due date on another) both survive.
- An edit made concurrently with a delete, but stamped after it, brings the entity back with only
  the fields written after the delete. The other fields stay hidden by the tombstone.
- The rule has no notion of meaning. The server checks an op's shape, size, clock and the
  caller's role in the project, never what an encrypted value says. A buggy client can write a
  value no other client understands; the protocol floor (see [Protocol versions](#protocol-versions))
  is the lever for keeping such clients off.
- A device whose clock runs more than five minutes fast has its pushes refused with
  `clock_skew`. The client then runs its clock by the server's and re-stamps the edits it had
  queued with the fast clock, so they sync at once (see [Clock skew](#clock-skew)). Other devices
  order those edits by the corrected time, not by the time the fast clock showed. The app shows
  the skew in Sync details only while pushes stay refused.

## Sync

### On the device

The local store (`crates/atlas-client/src/store.rs`; the app's own in its repository) is the client's source of truth. A local edit:

1. gets an HLC stamp,
2. updates the in-memory read model at once, so the UI never waits for the network,
3. is written to the persistent op log (SQLite or IndexedDB) and queued in the outbox.

On start-up the store replays its persisted log to rebuild the read model. Once most of the log
is superseded, it rewrites the log in one transaction to what the state needs: the winning
write of each field, the tombstones, and every change not yet synced.

### Local-only mode

The app also runs without an account. With no session it mounts the same `LocalStore` over a
database of its own (`atlas-local`, next to the per-account `atlas-<userId>` ones), with a
device id kept in AsyncStorage as the HLC node, and no `SyncClient`, keys or attachment queue
(`apps/mobile/src/auth/localMode.tsx`). Nothing reaches a server. Since nothing is ever pushed,
`LocalStore.compactLocal` drops superseded ops from the outbox too, which `compact` must not do
for an account.

Ops are encrypted only when pushed, so moving local data into an account is a copy: the outbox
is copied, still unsynced, into the account's database before its store mounts, and the first
sync encrypts and pushes it like any offline edit (`apps/mobile/src/auth/LocalUpgradeGate.tsx`).
A new account takes everything. An existing one is asked whether to merge or discard, and never
takes this device's preferences. Onboarding asks right after its welcome step whether to create
an account, sign in, or stay on the device.

Syncing a local-only store through a file in a cloud folder is sketched in
[local-file-sync.md](local-file-sync.md).

### Push, pull and live updates

`SyncClient` runs a cycle: push the outbox, then pull what is new.

- `POST /sync/push` sends a batch of operations. The server validates them and appends them to
  its log. When it confirms, the client marks them synced.
- `GET /sync/pull?since=<cursor>` returns the operations after the client's cursor, which is a
  server sequence number.
- `GET /sync/ws` is a WebSocket that streams the same pull-shaped messages as other devices
  push. It only makes delivery faster. The pull stays the source of record.
- `GET /sync/snapshot` gives a new device the current merged state instead of the whole history.

#### The WebSocket

Browsers and React Native cannot set headers on a WebSocket, so the socket authenticates with a
query parameter that proxies may log. That parameter is never the access token. Before each
connect the client asks `POST /sync/ws-ticket` for a single-use ticket: 256 random bits, valid
for 30 seconds, bound to the user and device that asked. The handshake consumes it. A bad, used
or expired ticket fails the HTTP upgrade before any socket exists. The socket closes when that
device's access token expires.

The first message is a backfill of the operations since the client's cursor. Every later message
is the same `{ operations, from, cursor }` shape, fanned out from the server's broadcast hub.
`from` and `cursor` give the range of sequence numbers a message covers, and the client only
moves its cursor when there is no gap. A socket that falls behind is closed with code 1013
instead of silently dropping messages.

#### Protocol versions

Every sync request carries the client's protocol version (`x-atlas-sync-protocol`, or a
`protocol` query parameter on the WebSocket). The server answers `426 Upgrade Required` below its
minimum, and the app asks the user to update. The minimum is 7, the current version
(`MIN_SYNC_PROTOCOL` in `sync/mod.rs`, `SYNC_PROTOCOL` in `crates/atlas-client`). The minimums exist because
older builds do harm that the server cannot detect:

- 3: load every project key and encrypt with the project's canonical key. Older builds minted
  their own keys and forked a shared project's encryption.
- 4: write field values in the bound `__enc: 2` envelope, which older builds cannot open.
- 5: open the WebSocket with a single-use ticket instead of the access token in the URL.
- 6: load only key deliveries signed by the owner, and follow rotations. A protocol 5 build keeps
  writing under a key that a rotation retired, which the member who left can still read.
- 7: send wire kinds, scopes, field tags and `__enc: 3` envelopes. A protocol 6 build sends real
  kinds, field names and plaintext links, everything decision 0006 hides.

#### Clock skew

A push holding an op stamped more than five minutes past the server's clock is refused whole with
`400 {"code": "clock_skew", "server_time": <ms>}`, before anything is written. The client
(`SyncClient.pushOutbox`, `LocalStore.restampAhead`) then:

1. sets its clock offset to `server_time` (`alignClock`), so new edits are stamped by the
   server's clock. The offset lives in memory and is dropped when the device clock is set.
2. re-stamps every unsynced op stamped past `server_time` plus five minutes. The server could
   never have accepted such an op, not even in an earlier push whose answer was lost, so it keeps
   its op id. Unsynced ops at or below that limit keep their stamps.
3. pushes again, once in the same cycle.

The new stamps come from the corrected clock, started from a floor: the newest stamp among the
ops the server holds that this device has seen (its own acknowledged ones and every op it
pulled) and the unsynced ops it keeps. The re-stamped ops are taken in their old order. So they
keep their order among themselves, stay above every op they beat before, and nothing an earlier
cycle acknowledged can beat a later edit. No comparison the read model made changes, so the
store only updates the stamps of the field values and tombstones these ops won, and rewrites
their rows in the op log in one transaction (a failed write is retried, like a failed append).
The HLC is wound back to the newest of these stamps, so later edits use the corrected clock and
still beat everything the device has seen. A second refusal in the same cycle leaves the ops
queued, as before, and re-stamping again changes nothing.

### On the server

Each user has a private partition (rows keyed by user id) in three tables:

- `operations`: the append-only log, ordered by a global `server_seq`.
- `entity_fields` and `entity_tombstones`: the merged state, folded from each pushed op with
  the same last-writer-wins rule, so the server converges exactly like a client. The snapshot
  reads from here.

A push writes into the caller's partition. For a shared project the server also copies each op
into every active member's partition (fan-out). It finds the project from the op's `scope`: an
entity's scope is that of its newest op, kept in `entity_scopes` per partition, so a newer op
under another scope moves the entity (the old project's members get the move, and those who
cannot follow get a tombstone and a `revoked_entities` row). Pull, the WebSocket and the snapshot
only read the caller's own partition, and every op they serve names its `pushed_by`.

Rows written before protocol 7 keep their real kinds, field names and plaintext links. The server
refuses new writes to those kinds but keeps reading them: revocation, the accept backfill, blob
liveness and retention follow their plaintext links as before, until the client that holds them
re-encodes them and drops them (`GET /sync/legacy/keys`, `POST /sync/legacy/drop`;
`client-core/src/legacy.ts`). Project creators, which authorize a project's first share, are
recorded in `project_creators` on the first write, so no op has to be kept for them.

#### One lock for sync writes

Every transaction that inserts into `operations` takes one PostgreSQL advisory lock first
(`SYNC_WRITE_LOCK`). That covers client pushes, server-authored fan-out and the retention
purge. The lock key halves spell `atla` and `s_sy`.

`server_seq` is allocated when a row is inserted but only becomes visible at commit. Without
the lock, transaction A could allocate seq 10, transaction B allocate 11 and commit first, and
B's pull would move the client's cursor to 11. A's seq 10 would then never be delivered, a
permanent and silent loss. With the lock held from before the first insert until the end of the
transaction, allocation order equals commit order. The allocated but uncommitted seqs are always
a contiguous suffix above every committed one, so a cursor can never skip one. That also makes
the cursors in push responses and live pushes safe.

Waiting for the lock happens in the server process, not in Postgres: a sync write waits for an
in-process turn before it checks out a pool connection, so queued writes never hold the
connections every other request needs. Each account's writes also queue behind each other, so
one busy account has at most one write competing for the turn. A write that waits more than 30
seconds is refused with 429.

A lock per caller would not be enough, because a partition also receives rows fanned out from
other users' transactions, so two pushers who share a project can interleave inside one target
partition. Locking every partition a transaction might write, in sorted order, would work but
needs the full write set up front. Pushes are short, so one global lock is the simplest choice
that is provably correct, and a single key taken first cannot deadlock. Pushes from all users
queue on it, each holding a pooled connection while it waits, so `DB_MAX_CONNECTIONS` bounds how
many can wait at once.

Server-authored ops (membership rows, revocation tombstones) are stamped by one server clock.
Receiving a push moves that clock past the push's newest stamp, so these ops order after what
the server has already accepted. A client may stamp up to five minutes ahead, and the server
clock then follows it. That is by design: those ops touch only server-managed membership rows,
or delete a task the caller lost access to, and both must win.

The live fan-out to open sockets and the socket tickets are kept in the server's memory. That is
enough while one server instance serves every client, which is how Atlas Todo is deployed. A user
holds at most 8 unredeemed tickets (a new one replaces the oldest) and the server at most
10,000, beyond which a ticket request answers `429`. Several instances would need a shared ticket
store and a shared fan-out.

#### Snapshot

`GET /sync/snapshot` returns the caller's merged state in the same wire shape as pull: field
`set` ops and tombstone `delete` ops, each with its true HLC. A deleted entity arrives the way
the log would replay it, with its stored field writes and its delete. The client's ordinary
rule (a field newer than the tombstone stays visible) then gives the state the server folded.

Pages are keyset-paginated over `(entity, entity_id)`, so they stay stable under concurrent
pushes, and `limit` bounds entity keys per page. The cursor handed back is the partition's
highest `server_seq`, read on the first page before anything is materialized and repeated on
every page. Ops committed during the walk are therefore delivered again by the pull that
follows, which is harmless because ops are idempotent.

#### Retention and the pull watermark

Old operations are purged after `OP_RETENTION_DAYS` (30 by default). New devices load the
snapshot. A device whose cursor points into purged history gets `410 Gone` from pull
(`cursor_expired`) and reloads from the snapshot too. The Resync button in Sync details
(Settings) does the same on request, after pushing what the device has not sent yet.

A purge commits its deletions and its watermark together. Pull therefore reads the ops first and
the watermark second: any purge that could have thinned the page is visible by then, and the
answer is `410`.

### Sharing

Membership lives in `project_member` rows, which only the server writes into each member's
partition. Roles are owner, editor and commenter: in a shared project an op of the `edit` class
takes an editor, one of the `contribute` class any member, and a commenter only on what they
first pushed (App definitions, `access`). An owner invites an existing account by
email, and the invitee accepts or declines. Membership is changed through REST, not through the
op log, and a successful change triggers a sync so the updated `project_member` entities
arrive.

When someone accepts, the server copies the project's existing history into their partition
(the backfill). It reads the project from one database snapshot without the sync write lock,
then takes the lock only to correct for keys written since and to write the copy. A large
project therefore does not hold up every other push.

A project must not end with an owner who deletes their account. Once every active owner has
scheduled their deletion, an active editor can claim it (`POST /projects/:id/claim-ownership`);
a commenter cannot. The claim checks and changes the roles under a lock on those owners' accounts
and memberships, so it cannot interleave with an owner cancelling their deletion: the owners
become editors and the claimant an owner. An owner who cancels their deletion within the grace
period gets the owner role back in every project claimed from them, and the claimant stays an
owner too. Once anyone sets that member's role by hand, the claim no longer has a say in it.

A member who was removed and then accepts a new invite still holds the tombstones the removal
wrote, which are newer than the owner's fields. A device cannot drop a tombstone, only outrank
it, so the backfill rewrites each hidden field just above its tombstone.

When a task moves to a project some members cannot see, or out of any project, the server
deletes it from those members' partitions and records the revocation in `revoked_tasks`. A
tombstone alone would not keep it away: an edit a member made while offline outranks it, and
retention purges it. So the server refuses a member's edits of a revoked task until it is back
in a shared project they belong to.

## Accounts and sessions

Access tokens are JWTs that live 15 minutes by default. Refresh tokens last 30 days and are
single-use: the server consumes one and issues a replacement. Presenting a consumed token again
is treated as theft and revokes the device's whole token family.

Every authenticated request also checks that the token's device still has a live refresh
family, so signing a device out (or ending its session from another one) takes effect on its
next request, not when its access token expires.

A sign-in (password, passkey, account creation or recovery) mints a new device id; the server
never takes one from the request. With it the client sends a device name, shown in the account's
device list, and an **install key**: a random value the app keeps for as long as it is installed,
across sign-outs (a browser keeps one per origin). The server stores only its hash. A sign-in
carrying the install key of live sessions of the same account signs those sessions out first, so
signing out and in again, or signing in twice, leaves one entry per install.
`dart/atlas_client`'s `signUp`, `signIn`, `signInWithPasskey` and `recoverAccount` take both.

The client takes care not to trip this itself (`crates/atlas-client/src/api.rs`, `dart/atlas_client/lib/api.dart`):

- Concurrent 401s share one rotation. A cold start fires a sync, `me()` and `listInvites()`
  together with an expired token. If each refreshed on its own, the loser would present the token
  the winner just consumed, the server would revoke the family including the winner's new token,
  and the user would have to log in again.
- Clients that share a session, such as browser tabs, rotate under the token store's
  `withRefreshLock`. The client re-reads the stored pair first, adopts it if a sibling already
  rotated, and writes the new pair before releasing the lock.
- Where there is no cross-client lock (plain-http origins have no `navigator.locks`), the refresh
  asks for the server's reuse grace. A reuse right after a rotation then gets a non-revoking
  `refresh_superseded` 401, and the client waits briefly for the sibling's pair and retries.
- A rejected refresh (401 or 403) is final. It is reported through `onAuthExpired` and the token
  is dropped, so a dead token cannot loop into the auth rate limit. A 429 or a network failure is
  transient and leaves the session alone.

### API tokens

Integrations sign in with a personal API token instead of a password
(`crates/atlas-server/src/auth/api_tokens.rs`, `crates/atlas-client/src/crypto/api_token.rs`;
usage in [integrations.md](./integrations.md)).

- **Creating a token.** The app generates it: a 16-byte id and a 32-byte secret. HKDF over the
  secret gives an auth value and a wrapping key. The app uploads the id, the auth value and the
  DEK and X25519 private key wrapped under that key (`POST /auth/api-tokens`). The server stores
  the auth value's SHA-256 and the wraps (`api_tokens`), and never sees the secret. A token is
  one more key slot, like the recovery wraps, and only its holder can open it.
- **Opening a session.** `POST /auth/api-token/session` checks the id and auth value and returns
  an access token with `kind: "api_token"` and `did` set to the token id, plus the wraps. There is
  no refresh token: the holder exchanges again. `authenticate_bearer` treats such a session as
  live while its `api_tokens` row is unrevoked.
- **Limits.**
  - `InteractiveAuthUser` refuses a token session with 403 `interactive_session_required` on the
    account-critical routes: credentials, recovery, sessions, API tokens, account deletion,
    export, the signing-key upload, the account root key and app keys, and admin.
  - A token is scoped to apps (`api_tokens.apps`, `{todo}` for every token made before scopes
    and whenever the client names none). It carries a copy of each of their keys: todo's as
    before (`wrapped_dek`, `wrapped_private_key`, sent exactly when the token is for todo),
    every other app's key and identity in `app_keys`, one entry per app with `wrapped_key` and
    `wrapped_private_key` (associated data slots `app_key:<app>` and `app_private_key:<app>`,
    `wrapAppKeysForApiToken`). Creating one needs the app enabled and keyed for the account.
    It never carries the account root key.
  - A token session syncs only its token's apps: a scope naming another app, or the implicit
    todo scope of a token without todo, is 403 `app_not_enabled` with scope `token`. The session
    response lists the token's `apps`. The app's settings screen still makes todo tokens only.
  - Sync, project keys, members and attachments accept token sessions.
  - A token may expire (`expires_at`, unix ms) and may be read-only (`write: false`), both chosen
    at creation within its apps' manifest policies (`api_token_policies` capability, migration
    `20261019000001_api_token_access.sql`: `api_tokens.expires_at`, `can_write`). A vault token
    needs an expiry at most 365 days out (400 `api_token_expiry_required`,
    `api_token_expiry_in_past`, `api_token_expiry_too_far`) and is read-only unless `write: true`;
    todo and journal tokens default to no expiry and write access, as before. Past its expiry the
    exchange answers 401 `api_token_expired` and so does every request of a session it opened
    (`authenticate_bearer` checks it on each one); the access token it hands out ends no later
    than the token. A read-only token's sessions reach only `GET`/`HEAD` routes and
    `POST /sync/ws-ticket`; anything else is 403 `api_token_read_only`, refused in `AuthUser`
    before any handler runs, so a write route added later is covered without change. The session
    response and the token list carry `expires_at` and `write`. An expired token stays listed
    until revoked and no longer counts against the cap; an hourly sweep
    (`api_tokens::spawn_expiry_sweep`) drops its key wraps, as revoking does, so they don't wait at
    rest for a leak.
  - An account holds at most 25 live (unexpired) tokens.
- **Revoking.** Revoking a token, recovering the account or scheduling its deletion sets
  `revoked_at` and nulls the wraps (`app_keys` too), so a token string that leaks afterwards opens nothing. A
  password change leaves tokens alone, since the DEK does not change.

### Where a web session is stored

Native apps keep the session in the OS keychain (`expo-secure-store`). The browser build, which
the desktop app also runs, stores it in `localStorage`: `session.web.ts` replaces `session.ts`,
and the two have the same signatures so the auth context is identical everywhere.

A token in `localStorage` is readable by any script on the origin, so an XSS bug could take the
refresh token. The usual fix, an httpOnly refresh cookie, is not used. It needs credentialed
CORS, which does not fit a bring-your-own-server URL and any-origin servers. And when the web app
and the API are on different subdomains, the cookie would be third-party and subject to browser
blocking. The remaining risk is limited by refresh-token reuse detection, a Content-Security-Policy
on the web app, auth rate limiting and the short access-token lifetime. The cookie approach is
worth revisiting only if the API and the web app share one origin.

The unlocked E2EE keys are covered under [Key storage on the client](#key-storage-on-the-client).

## End-to-end encryption

All cryptography runs on the client (`crates/atlas-client/src/crypto`). The server stores only
ciphertext and wrapped keys.

### Key hierarchy

```
password + salt ── Argon2id (or PBKDF2) ── HKDF ──┬── auth hash ──► server (stored as Argon2id)
                                                  └── MEK (master encryption key, device only)
                                                         │ wraps (password slot)
recovery phrase ── recovery key ─── wraps (recovery slot) ──┐
                                                         ▼
                                    account root key (random 256-bit)
                                                         │ wraps, one per app (account_app_keys)
                               ┌─────────────────────────┴──────────── … notes, vault (later)
                               todo app key = the DEK (personal data key)
                               │ encrypts                    │ wraps
                               personal fields               X25519 private key (todo identity)
                               │ wraps                       │ opens
                               ├── Ed25519 identity key      PEKs sealed to this user
                               │   (signs PEK deliveries)    │
                               │ wraps (own copy)            │
                               PEK (one per shared project) ◄┘
                               │ encrypts
                               fields of the project's tasks, sections, comments, …

recovery phrase (24 words, BIP-39) ── HKDF ──┬── recovery key: wraps the root key (recovery slot)
                                             └── recovery X25519 keypair: answers the recovery challenge
```

Deprecated, still written for clients predating the root key: the DEK and the X25519 private key
wrapped directly under the MEK (`users.encrypted_dek`, `users.encrypted_private_key`) and under
the recovery key (`users.recovery_encrypted_dek`, `users.recovery_encrypted_private_key`). See
[Account root key](#account-root-key).

- The DEK is a random 256-bit key that encrypts personal data.
- Each shared project has a random 256-bit project key (PEK).
- Each account has an X25519 key (deliveries are sealed to it) and an Ed25519 signing key,
  created at signup and wrapped under the DEK, so password changes and recovery leave them
  alone. Accounts that predate the signing key get one on their first unlock. That upload is
  permanent and co-members pin the key, so `PUT /auth/signing-key` takes it only from a session
  that signed in with a credential in the last 10 minutes, or with `current_password` or
  `reauth_token`. A token refreshed from an old session keeps that session's sign-in time
  (`refresh_tokens.signed_in_at`).
- A password change re-wraps the root key (and the deprecated DEK and private key wraps) under the
  new MEK on the device. Neither the root nor the DEK changes.

### Account root key

Atlas is becoming a suite of apps on one account. Each app gets its own key, and one account root
key sits above them (`crates/atlas-server/src/auth/root_key.rs`,
`crates/atlas-client/src/crypto/root_key.rs` for the formats, `dart/atlas_client/lib/account.dart`
for the flows; vectors in `test-vectors/root_key_vectors.json`).

- **Slots.** An unlock slot is the root wrapped under that slot's 32-byte key with AES-256-GCM:
  `{ "v": 1, "iv", "ct" }`, associated data `["atlas-root-key", 1, user_id, slot]`. The slots
  today are `password` (under the MEK, `users.encrypted_root_key`) and `recovery` (under the
  phrase's recovery key, `users.recovery_encrypted_root_key`). `users.root_key_created_at` says
  whether the root exists; no slot does, so an account without a password slot is possible.
- **App keys.** `account_app_keys(user_id, app, wrapped_key, wrapped_private_key)`: the app's key
  under the root, associated data `["atlas-app-key", 1, user_id, app]`, and the app's X25519
  identity under the app key (`["atlas-app-identity", 1, user_id, app, "x25519"]`). The account's
  existing DEK is the `todo` key, unchanged, and its existing keypairs are the todo identity, so
  no data was re-encrypted: field values, PEK copies under the DEK, the signing key and API token
  wraps all keep working. `PUT /auth/app-keys/:app` adds a new app's key, once.
- **Hard rule.** Nothing belonging to another app, and never the root, is wrapped under the old
  DEK (the todo key): API tokens carry a copy of it. Every route that reads or writes the root or
  an app key row (`/auth/root-key`, `/auth/root-key/recovery`, `/auth/app-keys/:app`, and the
  credential routes) is `InteractiveAuthUser`, so a token session gets 403
  `interactive_session_required`. A token session opens as before and never receives the root.
- **Opening.** Sign-in, refresh and cancelling a deletion return `encrypted_root_key`, `app_keys`,
  `has_root_key`, `has_recovery_root_key` and `recovery_public_key`. The client opens root, then
  the todo key, then the todo identity, and falls back to the legacy MEK wraps when the account
  has no root or the slot does not open.
- **Signup.** The client picks the account id (`user_id`, a v4 UUID, since the wraps bind it),
  generates the root, and sends the password slot, the recovery slot (under the phrase's recovery
  key) and the todo key with the legacy wraps.
- **Migration.** An account from before root keys migrates on its next password sign-in or
  unlock, on the device: a new root, the DEK as the todo key under it, the root under the MEK, and
  `POST /auth/root-key` with the current auth hash. The phrase is not at hand then, so the
  recovery slot is the root **sealed** to the account's recovery public key (ephemeral X25519,
  HKDF info `atlas-root-seal-v1`, associated data
  `["atlas-root-key", 1, user_id, "recovery-sealed", recovery_public_key]`, wire form
  `{ "v", "epk", "iv", "ct" }`). An account with no phrase-derived recovery key (version 1) gets
  no recovery slot until it registers one; the next sign-in or unlock then seals one
  (`PUT /auth/root-key/recovery`, also used after a phrase replaced by an old client). The server
  sets the root once, in a transaction: a second device gets 409 `root_key_exists` and loads the
  stored root (`GET /auth/root-key`). A failed migration leaves the legacy path working and is
  retried at the next sign-in.
- **Credential changes.** Password change and KDF upgrade send the root re-wrapped under the new
  MEK; phrase replacement sends it wrapped under the new phrase. Each lands in the `UPDATE` that
  swaps the credential, together with the legacy wraps.
- **Recovery.** `GET /auth/recovery-keys` adds the account id, the recovery slot and the todo
  key, with same-shaped dummies when absent (the slot is always padded with an `epk`, and the
  client tries both forms). The client opens the slot with the phrase and keeps that root only if
  it opens the todo key to the DEK the phrase recovered from the legacy recovery wrap: anyone can
  seal to the recovery public key, so an unchecked sealed slot could hold a root the server chose.
  It then re-wraps the root under the new MEK and writes the slot in the phrase-wrapped form. When
  there is no usable slot (an account without a recovery key, or not migrated), the client sends
  a new root and todo key instead (`app_keys`), which the server accepts only while the account
  has no recovery slot.
- **Older clients.** Clients predating root keys keep signing in on the legacy wraps, which every
  write keeps current. Their password change, KDF upgrade or recovery carries no root slot, so the
  stored one would no longer open: the server drops the root and its app keys
  (`drop_for_legacy_write`), and the next current client re-creates them. If an app other than
  `todo` holds a key, that would lose it, so the server refuses such a write with 409
  `root_key_required` instead. Their phrase replacement empties the recovery slot. The legacy
  wraps go once no supported client needs them; the recovery check above must then rely on the
  phrase-wrapped form.
- **Passkeys.** A passkey is one more slot, `passkey:<credential id>`, in a table of its own (see
  [Passkeys](#passkeys)). A passkey-only account has no password slot; `root_key_created_at`
  still marks the root.

### Passkeys

Passkeys sign in and unlock (`crates/atlas-server/src/auth/passkeys.rs` for the routes,
`auth/webauthn.rs` for the relying party, `crates/atlas-client/src/crypto/passkey.rs` and
`passkeys.dart` on the client; vectors in `test-vectors/passkey_vectors.json`). They are on when
the server has `WEBAUTHN_RP_ID`, which adds the `passkeys` capability to discovery.

- **PRF is required.** Every ceremony asks for the WebAuthn PRF extension with one fixed input,
  SHA-256 of `atlas-passkey-prf-v1`: a discoverable sign-in cannot know which passkey will answer,
  so it cannot name a per-credential input. Outputs still differ per passkey (the authenticator's
  PRF secret is per credential). The slot key is HKDF-SHA256 over the 32-byte output, salt = the
  raw credential id, info `atlas-passkey-slot-v1`; it wraps the root like any slot. A registration
  whose `create()` returns no PRF output is followed by one `get()` of the new credential (some
  authenticators only evaluate PRF on assertions); none at all is refused. The client strips the
  output from every response, and the server refuses a response that carries `prf.results`. The
  server stores the input per credential (`passkeys.prf_salt`) so a later scheme can differ.
- **Storage.** `passkeys` holds the credential id (base64url), the credential as webauthn-rs
  stores it (`Passkey`: public key, algorithm, counter, flags), copies of the signature counter, transports, backup flags, name, created and last-used times, and the
  wrapped root. Challenges live in `webauthn_challenges` (purpose, account, the ceremony state webauthn-rs
  verifies against, expiry), each spent by
  the `DELETE … RETURNING` that answers it, within six minutes.
- **Verification.** webauthn-rs (`auth/webauthn.rs` adapts it): `clientDataJSON` type, challenge
  and exact origin (`WEBAUTHN_ORIGINS`, plus the Android app's `android:apk-key-hash:` origin), the
  RP ID hash, user presence and user verification, the signature (ES256, RS256) and a counter
  that must increase unless both sides are zero (synced passkeys keep none). Attestation is not
  verified: options ask for `none`. webauthn-rs does not model PRF, so the extension is added to
  the options JSON; registration options also ask for a discoverable credential, and a modal
  discoverable sign-in drops the conditional mediation webauthn-rs sets. It links OpenSSL.
- **Ceremonies.** `POST /auth/passkeys/signup/options` (unauthenticated, for the client-chosen
  account id, which is the passkey's user handle) then `POST /auth/signup` with `passkey` and no
  password: the account gets the passkey's slot and the recovery slot, no password slot, no
  `password_hash` and no MEK-wrapped legacy keys. `POST /auth/passkeys/register/options` and
  `POST /auth/passkeys` add one to a signed-in account, with the current password or a passkey
  proof. `POST /auth/passkeys/login/options` (discoverable, or email-first with each credential
  named; an unknown email gets a stand-in) and `POST /auth/passkeys/login` open a normal session
  plus `passkey`: the credential and its wrapped root, from which the client opens the todo key and
  identity.
- **Re-authentication.** `POST /auth/passkeys/reauth/options` and `POST /auth/passkeys/reauth`
  answer a single-use proof valid five minutes (only its SHA-256 is stored, in
  `passkey_reauth_proofs`), and the passkey's slot, so a re-authentication also unlocks a locked
  session. Every route that took `current_password` takes `reauth_token` instead: password change
  (which is how a passkey-only account adds a password), recovery-key registration and
  replacement, account deletion, the root-key routes, adding and removing passkeys and
  `DELETE /auth/password`. API token creation never asked for the password and does not now.
- **Lifecycle.** Passkeys can be renamed and removed; the last way in (the last passkey of an
  account without a password, or the password of an account without passkeys) cannot be removed
  (409 `last_unlock_method`). A password change keeps the passkeys (the root is unchanged). A
  recovery, a scheduled deletion and a dropped root delete them. Recovery of a passkey-only
  account sets a password; the user adds passkeys again afterwards. Cancelling a deletion takes
  the password, so a passkey-only account recovers first.
- **Platforms.** The web app uses `navigator.credentials`; Android uses Credential Manager through
  the app's `modules/atlas-passkeys`, which passes WebAuthn JSON through unchanged and needs the
  domain's Digital Asset Links (`/.well-known/assetlinks.json`, served from
  `ANDROID_APP_PACKAGE` / `ANDROID_APP_CERT_SHA256`). The desktop app runs from `app://atlas-todo`,
  an origin no relying party ID can match, so it offers no passkeys; iOS has no support yet. Every
  route here except sign-up and sign-in is `InteractiveAuthUser`.

### Login and the password KDF

A signed-in client can check the account password without the server, for example before a
plaintext export made offline. `passwordCheck` fetches the material once (the salt, the KDF and
the password-wrapped root key slot) and the app keeps it; `checkPassword` derives the MEK from a
password and opens that slot, as the online check does. The device already holds the opened
keys, so keeping the slot gives someone with the device nothing new.

The client asks for the account's salt and KDF (`GET /auth/salt`), derives the auth hash and
the MEK, and sends only the auth hash. The server compares it with an Argon2id hash. The
password and the MEK never leave the device.

Each account names its KDF version and parameters (`users.kdf_version`, `users.kdf_params`). The
KDF turns the password and salt into a 32-byte master key, and HKDF expands that into the auth
hash (`atlas-auth-v1`) and the MEK (`atlas-mek-v1`), the same for every version. The code is
`crates/atlas-client/src/crypto/kdf.rs`, with shared vectors in
`test-vectors/password_kdf_vectors.json`.

- Version 2 is the current one: Argon2id (RFC 9106, v1.3) over the NFC-normalized password, with
  64 MiB of memory, 3 passes and 1 lane.
- Version 1 is PBKDF2-HMAC-SHA256 with 600 000 iterations over the password as typed. Accounts
  from before version 2 keep it until the owner next signs in. The client then derives the
  version 2 key, re-wraps the DEK and private key under the new MEK, and swaps the credential,
  the wraps and the version in one request (`POST /auth/change-password` with `kdf_upgrade`),
  authenticated by the version 1 auth hash. If that fails, the account stays on version 1.

Signup, password changes and recovery always write version 2. The client refuses parameters
below version 2's or beyond what a phone can run, and the server refuses to store them. For an
address with no account, `GET /auth/salt` answers with version 2, like a new account would.

Why these Argon2id parameters: RFC 9106 section 4 recommends 3 passes and 64 MiB for constrained
memory, paired with 4 lanes. The libraries used here (Bouncy Castle, hash-wasm and
@noble/hashes) all run lanes serially. Extra lanes would cost the device the same time and save
an attacker's parallel hardware some, so the app uses 1 lane. The cost is about 0.13 s in
WebAssembly on a desktop, 0.2 s in Bouncy Castle on the JVM and 0.7 s in pure JS under Node. A
mid-range Android phone takes 1 to 2 seconds, about as long as a sign-in should wait.

The web and desktop apps run Argon2id in WebAssembly (hash-wasm), Android in a native module
(Bouncy Castle, `apps/mobile/modules/atlas-argon2`), and anything else in pure JS.

### Field values

A field value is serialized to JSON as `[kind, field, value]` (the real kind and field travel with
it), padded to a size bucket (at least 64 bytes, then powers of two up to 1 KiB, then whole KiB)
and encrypted with AES-256-GCM and a random 96-bit IV. The wire form is
`{ "__enc": 3, "kid": …, "iv": …, "ct": … }`, where `kid` is the key's id: `dek`, or the PEK's
fingerprint.

The associated data binds the value to the envelope version, the wire kind, the entity id, the
wire field (its tag, or a public field's name), the key scope (`personal` or `project:<id>`) and
the key id. A value copied somewhere else does not open (`crypto/mod.rs`). The tag is
`HMAC-SHA256` over the entity id, kind and field under a key HKDF derives from the encrypting key,
so the same field of two entities, or of one entity under two keys, has unrelated tags. A move or a
key rotation gives a field a new tag; the superseded row stays on the server, and clients resolve
the two by their stamps after opening them.

A value no held key opens stays aside under its wire kind and tag (with the scope it arrived in)
until a key arrives (`reviveLockedValues`). A delete names no real kind: the client finds the
entity by its id, or keeps the tombstone until the entity arrives.

Rows written before protocol 7 carry version 2 envelopes (`{ "__enc": 2, … }`, the real kind and
field name in their associated data), which are still read.

The key is the project's PEK if the entity belongs to a shared project, and the DEK otherwise. A
value is only opened with a key of the scope its entity is in, and automatic repairs only
re-encrypt within that scope (`scope.rs`).

Clients before sync protocol 4 wrote `{ "__enc": 1, "iv": …, "ct": … }` with nothing bound and no
padding. It is still read and never written; see
[SECURITY.md](../SECURITY.md#upgrading-from-a-pre-public-build).

### Project keys

`project_keys` is an append-only history per `(project, user, key_id)`. The `key_id` is a
fingerprint of the PEK computed by the client, and it is not secret. Each row is one of two
kinds:

- `wrapped`: the user's own copy of the PEK under their DEK, with the project id as associated
  data (`{ "v": 2, "iv": …, "ct": … }`), so the server cannot return one project's key as
  another's. Older copies are `{ "iv": …, "ct": … }` with nothing bound.
- `sealed`: a delivery from an owner, sealed to the user's X-Wing key once they published one
  (`{ "kem": "xwing", "encapsulated": …, "encryptedKey": … }`, see
  [Post-quantum keys](#post-quantum-keys)), else to their X25519 public key with an ephemeral ECDH
  and AES-256-GCM. The user's client opens it and stores it back as its own `wrapped` copy.

The history keeps every key a user ever held, so content encrypted under a forked or retired key
stays readable.

#### The canonical key

The server names one canonical key per shared project, so all members encrypt with the same one.
After a rotation it is the key the rotation made canonical (`project_key_state`). Before any
rotation it comes from the project's earliest active owner (by `project_members.created_at`). It
is the first fingerprinted `wrapped` copy of theirs that another member also holds, or, while
nobody else holds one, simply the first.

Both orderings are fixed once established, so the canonical key never flips between two keys,
which would fork the project again. Preferring a key others hold matters when ownership changes
hands. The new owner's first row may name a key only they have, and the server cannot check what
a fingerprint stands for. Making that key canonical would leave every other member unable to
write. When the earliest owner has not fingerprinted a key yet, the project has no canonical key
rather than borrowing a later owner's.

A project shared before project keys existed gets its first key from its owner's key maintenance.
`PUT /projects/:id/keys` refuses a second key for a shared project while anyone holds one.

#### Signed deliveries

An owner signs each delivery with its Ed25519 identity key. The signature covers a
length-prefixed encoding of a domain string, the project id, the recipient's id, the key id and
the sealed bytes (`crypto/identity.rs`, vectors in `test-vectors/identity_vectors.json`). The
server stores the signature with the signer and hands both back with the signer's published
keys. It checks only that the signature is well formed. The recipient verifies it against the
key it pinned for that owner.

An owner with post-quantum keys signs a hybrid signature instead: Ed25519 then ML-DSA-65, both
over a version 2 message that also names the seal's form (`x25519` or `xwing`). Once the
recipient has pinned the owner's post-quantum keys, only a hybrid signature with both halves valid
counts.

Both public halves of an account's identity are published (`GET /users/public-key`, the member
list).

#### Rotation

When someone who held a project's key leaves it, the server marks the project
(`project_key_state`, `request_rotations`) and lists it to its active owners
(`GET /project-keys/rotations`). The first owner client to get to it mints a new PEK, stores its
own copy, delivers it signed to the remaining members it has pinned, and completes the rotation
with `POST /projects/:id/key-rotation`.

The new key becomes canonical and every older key is retired. Members keep retired keys to read
what was written under them, since values are not re-encrypted. Owners also deliver retired keys
to members who join later. Clients never make a retired key canonical again. A request made while
another is outstanding only raises a counter, so the owner that serves it rotates once for both.

### Key trust

The server distributes keys, names canonical keys and lists members with their public keys.
Apart from the owners' signatures, none of that is authenticated. So the client acts on it only
within what the user did, and records those decisions in its own encrypted state.

The state is fields of one `preference` entity, encrypted under the DEK and synced across the
user's devices, so the server cannot forge it (`crates/atlas-client/src/trust.rs`). Each fact is
its own field, so two devices recording different facts never overwrite each other, and the
field's encryption binds the value to its name.

| Field                           | Value                        | Meaning                                                                                                                                                                |
| ------------------------------- | ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `accepted:<projectId>`          |                              | The user accepted this project's invite. Keys sealed to the user are accepted only for these projects.                                                                 |
| `minted:<projectId>`            | key id                       | The user created the project's key when sharing it. It stays canonical whatever the server names.                                                                      |
| `pin:<projectId>:<userId>`      | public key                   | The invitee's public key as fetched at invite time (trust on first use), or the X25519 key of an owner whose signed delivery was loaded. Keys go only to pinned pairs. |
| `identity:<userId>`             | `<X25519 hex>:<Ed25519 hex>` | Another account's identity keys, pinned on first sight. The Ed25519 half may be filled in later. A key that differs from the pin is reported, never adopted.           |
| `pq:<userId>`                   | post-quantum fingerprint     | `pqFingerprint` of another account's X-Wing and ML-DSA-65 keys, pinned on first sight. Once pinned, keys that are missing or differ read as a changed identity.        |
| `verified:<userId>`             | safety number                | Compared out of band. Counts only while it matches the pinned keys.                                                                                                    |
| `retired:<projectId>:<keyId>`   |                              | A rotation retired this key. It is never made canonical again.                                                                                                         |
| `first_key_members:<projectId>` | comma-separated user ids     | Members of a project shared before project keys existed, as they stood when it got its first key. Each is pinned on first delivery.                                    |
| `legacy_shares_recorded`        |                              | Shares joined before invites were recorded here were recorded as accepted.                                                                                             |
| `keys_initialized`              |                              | The baseline was recorded. Before it, an upgraded account loads keys as it used to.                                                                                    |
| `legacy_migrated`               |                              | The account's own old-format values were rewritten, so plaintext in an encrypted field, or a version 1 value under the personal key, can only be a forgery.            |

The server can withhold this state, but it cannot forge or erase it:

- A served delete of the entity is dropped. No device deletes it, as facts are cleared field by
  field.
- A page that carries `legacy_migrated` closes the plaintext gate for the whole page, so a forgery
  served ahead of it on a fresh device is dropped.
- Once the device knows the account is migrated, the legacy pass only drops covered keys. It never
  re-encodes what it holds, which on a fresh device may be a forgery accepted before the state
  arrived.

What withholding still does is make an account look like one from before the state existed. A
device that never receives the entity loads keys as an upgraded account used to, and reads
plaintext as old-client content. Closing that needs the facts in key material the server must hand
over, which is not done yet.

Loading a sealed key follows these rules (`project_keys.rs`):

- Anyone can seal a key to the user's public key, so a sealed key loads only with its owner's
  signature under the key pinned for that owner, and only for a project whose invite the user
  accepted. For the user's own project it must come from a co-owner they invited.
- The canonical key is the one the user minted for their own project, or the server's choice for
  a project they joined.
- A delivery stored before signing existed loads only if it holds a key already in the keyring.
  Its owner re-delivers it signed.
- The client re-encrypts a value under another key on its own only within one project, and never
  moves a personal value into a project or one project's value into another. That happens only
  when the user shares a project or moves a task or section.

#### Trust on first use and safety numbers

The first time the client sees a member's keys, it believes what the server shows. A server that
swapped in its own keys at that moment, for a new member or for the owner who first sends a key,
would go unnoticed. Safety numbers close that gap.

The share dialog shows a safety number per member, derived from both accounts' identity keys and
identical on both screens: Signal's iterated SHA-512 over each side's account id and both
identity keys, 30 digits per side, sorted so both see the same 60. A side with post-quantum keys
uses version 2, which adds its post-quantum fingerprint to the hashed keys. The two compare it in person
or on a call and can mark the member verified. The mark is kept in the synced trust state and
holds only for those exact keys. If a key changes, the dialog shows a warning instead.

#### Sharing flow

The share dialog (`ShareDialog.tsx`) ties this together:

- The first share mints the project's key and re-encrypts the project under it. Each invitee then
  gets it sealed to their public key.
- The server accepts a member's key only once they have a membership row, so the invite goes
  first.
- The invitee's public key comes from the server, so the invite pins it. Every later delivery,
  from a retry in the dialog or background maintenance, goes only to the pinned key. A different
  key is reported, not used.
- Removing a member rotates the project key.

### Attachments

The server stores AES-GCM ciphertext only. Attachment metadata syncs through the op log as an
`attachment` entity. The binary transport is `PUT/GET /attachments/blobs/:sha256`, backed by a
content-addressed store: files under `BLOB_DIR`, or objects in an S3 bucket.

#### Keys and metadata

Each file gets a fresh attachment key (AEK). The file's name, type and plaintext hash are
encrypted under it in the `meta` field with a `__aenc: 1` marker. That marker differs from
`__enc` so the sync layer never mistakes it for a scope-key payload.

The AEK is wrapped under the scope key (project PEK or personal DEK) into `wrapped_key`:
`{ "v": 2, "kid": …, "iv": …, "ct": … }`. The attachment id, key scope and key id are the
associated data, as for a field value, and `kid` names the wrapping key so a project with
several keys finds the right one. Older clients wrapped it with no associated data. That form is
still read and never written.

#### Blob format

The blob's address is `sha256(body)`, taken over exactly the bytes the client sends. It is both
the name and the integrity check. The server never parses the body. Two layouts exist, both
AES-256-GCM under the file's AEK:

```text
chunked (current)                        single-shot (older clients; still read)
0..8    magic "ATLSBLOB"                  0..12    96-bit IV, random per file
8       format version (2)                12..N-16 ciphertext of the whole file
9..13   chunk size, u32 big-endian        N-16..N  128-bit tag
13..21  random nonce prefix
then per chunk: ciphertext || 16-byte tag
```

Chunked blobs follow the STREAM construction (`crypto/blob.rs`): 64 KiB chunks, where chunk `i`
uses the nonce `prefix || u32(i)` and authenticates the header plus a flag marking the final
chunk. A client can encrypt, upload, download and decrypt without holding the whole file, and
truncated, reordered or appended chunks fail to decrypt.

The address is the hash of the ciphertext, which leaks nothing because plaintext is never on the
wire. It makes the address verifiable by the server and `PUT` idempotent: re-uploading the same
ciphertext, as an offline queue retry does, finds the existing object and stores no second copy.
Distinct blobs are never deduplicated. Deterministic encryption of identical files would be a
content side channel, so clients always encrypt with a fresh IV.

#### Transfers

Upload bodies stream to a temporary file in the blob's shard (or the S3 store's staging
directory), hashed and counted on the way. Past `MAX_BLOB_BYTES` the upload stops with 413. A
body whose hash does not match its address stops with 409. Both happen before the file is
committed to the address, and the temporary file is removed. Downloads stream from the store.

A transfer holds one small buffer, and at most `MAX_BLOB_TRANSFERS` run at once across all users.
One more answers 503 with `Retry-After`.

#### Who may upload and download

Upload authorization is loose on purpose. Any logged-in user may `PUT`, bounded by the
per-request size cap, a per-uploader quota and the per-user rate limit. A membership check would
let offline-first ordering block an upload, because the metadata op carrying `blob_sha` fans out
like any comment. Blobs nobody references are deleted after `BLOB_GC_GRACE_DAYS`, so abuse is
capped rather than prevented at the authorization layer.

Download is authorized by data, not grants. The caller's partition must contain a live
attachment op whose `blob_sha` (or `thumb_sha`) names the requested hash. "Live" uses the same
tombstone and field-HLC rules as the rest of sync, applied to the attachment, its task and its
project, so deleting the attachment or its task revokes access and frees the blob.

A reference only counts when it sits in the uploader's partition or in the partition of an active
member of the project the blob is bound to (`blobs.project_id`). Anyone can push an attachment op
naming any hash they have seen, so without that binding a forged op would grant a download and
keep the blob from being collected. Membership is read from `project_members`, not from
tombstones. Retention eventually purges the project tombstone a removed member holds, and access
must not come back when it does.

#### On the client

The upload queue (`packages/client-core/src/attachments.ts`) is durable and local to the device,
and never a syncable field:

- It encrypts when a file is queued and uploads the blob first, one at a time.
- After the first settled upload attempt it releases the metadata op to the ordinary sync outbox.
- Terminal answers (400, 404, 405, 409, 413, and 403 with a live task) mark the entry failed.
  Transient ones back off exponentially.
- An uploaded blob keeps its `stored` entry until the server acknowledged the metadata, and is
  uploaded again if the last upload is older than `BLOB_REFRESH_MS`, because the server collects
  unreferenced blobs after a grace period of at least a day.

A file is read in ranges and encrypted as it is read. On the web the ciphertext waits as a `Blob`
in IndexedDB, outside the JS heap, and `fetch` streams it as the request body. On Android and iOS
it waits in SQLite and goes up from one buffer, since React Native cannot stream a request body.
Downloads are decrypted chunk by chunk and the hash is checked again.

### Recovery

`POST /auth/recover` requires answering a challenge sealed to the recovery keypair, which only
the 24-word phrase can derive. An account with a recovery X-Wing key gets a version 3 challenge
sealed with X-Wing; an address without one gets a stand-in of version 2 or 3, fixed per address, so
the version reveals nothing. The client then unwraps its keys with the recovery key, recovers
the root key (see [Account root key](#account-root-key)) and sets a new password. It deletes the account's passkeys; a passkey-only account comes out of recovery with a
password.

A signed-in user can replace the phrase from Settings. The client generates a new one, derives
its recovery key and keypair as signup does, and sends the recovery public key with the root,
the DEK and the private key wrapped under the new key to `POST /auth/recovery-key/replace`. That
checks the current password and swaps them in one `UPDATE`. Challenges are bound to the key they were
sealed to, so the old phrase stops working at once.

### Post-quantum keys

Every public-key step has a post-quantum half, so recording today's traffic does not let a future
quantum computer open it ([ADR 0007](decisions/0007-hybrid-post-quantum-keys.md)). Formats are
pinned by `test-vectors/pq_vectors.json`, which the Rust and Dart tests both assert.

| Key                          | Derived from                                                | Use                                                               |
| ---------------------------- | ----------------------------------------------------------- | ----------------------------------------------------------------- |
| X-Wing (ML-KEM-768 + X25519) | `HKDF-SHA256(DEK, "atlas-xwing-identity-v1")` as the seed   | Project key deliveries (`sealKeyPq`, `HKDF(ss, "atlas-seal-v2")`) |
| ML-DSA-65                    | `HKDF-SHA256(DEK, "atlas-mldsa65-identity-v1")` as the seed | The second half of hybrid delivery signatures                     |
| Recovery X-Wing              | `HKDF-SHA256(phrase seed, salt, "atlas-recovery-kem-v1")`   | The recovery challenge (version 3) and the sealed recovery slot   |

The keys come from the DEK and the phrase, never from an X25519 or Ed25519 secret: a quantum
computer could recover those from their public halves. Every device derives them, so nothing new
is stored.

- **Publishing.** Signup sends `kem_public_key`, `pq_signing_public_key` and
  `recovery_kem_public_key`. An older account publishes its keys once with
  `PUT /auth/pq-identity`, which needs a fresh sign-in or install proof like the signing key and
  refuses different keys afterwards (`409 pq_identity_already_set`). Replacing or recovering with
  the phrase sends its new recovery X-Wing key.
- **Sealing.** A key goes to a member's X-Wing key whenever they published one; X25519 is only for
  members who never have. The sealed recovery slot is X-Wing only
  (`{ v: 1, iv, ct, kem: "xwing", enc }`, `HKDF(ss, "atlas-root-seal-v2")`, the recipient bound in
  the associated data). New clients never write a classical one. The server pads every recovery
  slot with stand-in `epk`, `kem` and `enc`, so clients try each form in turn.
- **Signing.** Delivery signatures are hybrid once the sender has published its keys (see
  [Signed deliveries](#signed-deliveries)).
- **Trust.** The `pq:<userId>` pin stops a server from stripping the keys to force a classical
  seal or an Ed25519-only signature.

### Key storage on the client

On Android and iOS the unlocked key set lives in the OS keychain with the session. The browser
and desktop builds keep it as follows (`apps/mobile/src/auth/webKeyStore.ts`).

- Browser: the DEK, private key and signing key are stored only AES-GCM-wrapped under a
  non-extractable WebCrypto key kept in IndexedDB, and every tab of the origin shares that
  wrapping key. This keeps the plain keys out of `localStorage`, but it is not protection at
  rest. The browser stores the wrapping key's bytes in the same profile, so a copy of the profile
  holds both, and script on the origin can unwrap the keys. The synced data itself sits
  unencrypted in IndexedDB regardless.
- Desktop: the key set is sealed with the OS key store through the preload's
  `atlasDesktop.safeStorage` (macOS Keychain, Windows DPAPI, Secret Service or KWallet on Linux),
  so a copy of the profile alone does not open it. Script in the app can still ask the bridge to
  open the keys. Where the bridge answers null, for example Linux without a keyring, the browser
  wrap is used.
- Without WebCrypto (`crypto.subtle` exists only in secure contexts) or IndexedDB there is no
  wrapping key. `seal` answers null, the keys stay in memory, and the app asks for the password
  after a reload.

The sealed format has two versions: version 1 is AES-GCM under the browser wrapping key over the
`SessionKeys` JSON with the user id as associated data, and version 2 is the OS key store over
`{user, keys}`. A session stored before wrapping existed is wrapped on its first read. A key set
sealed by the browser wrap is sealed again with the OS key store when next saved, or right after
loading (`session.web.ts`).

### Sealed local stores

The persistent op log holds what the store merged, values already decrypted. A client that
locks, such as a password manager, must not leave them readable on disk while locked, so
client-core offers `sealPersistence(inner, key)` (`packages/client-core/src/sealedPersistence.ts`):
any backend (SQLite, IndexedDB, memory) with each `set` op's value, and each stored bootstrap
repair's, kept as a v2 field envelope under `key` with the key id `local-v1` (never a wire key id,
and bound to its entity, field and scope like a wire envelope). Op ids, entities, entity ids, field
names, clocks and the cursor stay as they are: the metadata the server sees anyway. The key comes
from `deriveLocalStoreKey(appKey, userId)` (HKDF-SHA256, info `atlas-local-store-v1`), so it is
held only while the app key is, and a locked client cannot read its own store. A store that does
not open under the key (another key, tampering, or written unsealed) fails to load with
`SealedStoreError`; the client starts it over. Attachment queue rows are not sealed.

## What stays readable

Every field travels under a tag in a sealed value unless its app manifest lists it in
`public_fields` (its name goes on the wire) and `plaintext_fields` (its value too). Only todo lists
any: a project's `deleted_at` and `archived_at` are public so the server can keep them owner-only,
and an attachment's `blob_sha` and `thumb_sha` are public and plaintext because blob downloads are
authorized and blobs kept alive by them. The server refuses any other field name or plaintext
value. See [SECURITY.md](../SECURITY.md#fields-the-server-reads-and-why) for the table.

## Server surfaces

| Routes                                                                                             | Purpose                                                                       |
| -------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| `/auth/*`                                                                                          | signup, login, refresh, sessions, password change, recovery, account deletion |
| `/sync/*`                                                                                          | push, pull, snapshot, WebSocket and its tickets                               |
| `/projects/:id/*`, `/invites`                                                                      | membership, invites, roles                                                    |
| `/projects/:id/keys`, `/projects/:id/member-keys/:member_id`, `/project-keys`, `/users/public-key` | key distribution                                                              |
| `/project-keys/rotations`, `/projects/:id/key-rotation`                                            | project key rotation                                                          |
| `/attachments/blobs/:sha256`                                                                       | encrypted attachment blobs                                                    |
| `/reports`                                                                                         | anonymous bug and crash reports                                               |
| `/admin/*`                                                                                         | users, signup invites, reports, instance settings, audit log                  |
| `/health`                                                                                          | liveness                                                                      |
| `/discovery`                                                                                       | public: server version, sync protocol, capabilities, offered apps             |
| `/auth/apps`, `/auth/apps/:app`                                                                    | the account's apps: list, enable (interactive sessions only)                  |

Every route is mounted both at `/` and under `/api`. Other paths serve the web app.
