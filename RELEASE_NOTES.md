## v0.2.0

### Upgrading from 0.1

**On the server, nothing to do.** Pull the new image (or update the flake input) and restart. The
four new migrations (contributions, claimed owners, contribution scopes, and stabilization indexes
with `ON DELETE SET NULL` foreign keys for account purges) run at start-up and change no existing
rows of a 0.1 server: the third fills in a column of the contributions table the first creates, so
it rewrites rows only on a server that already ran a 0.2 release candidate. The sync protocol stays
at version 7 with the same floor, so every 0.1 client keeps syncing.

What changes for people using it:

- **A commenter only adds their own comments.** In a shared project the server now enforces the
  commenter role (decision [0008](https://github.com/atlastodo/atlas/blob/main/docs/decisions/0008-access-classes.md)): a commenter's device
  may add comments and edit or delete the ones it added, and the server refuses anything else.
  A 0.1 app sends a comment as an ordinary edit, so a commenter on a 0.1 app can no longer
  comment; they can once they update. Editors and owners are not affected.
- **PBKDF2 accounts must be upgraded first.** 0.2 clients refuse the old PBKDF2 password scheme,
  so a hostile server cannot downgrade a sign-in to it. An account made before Argon2id that
  nobody has signed in to since signs in once with a 0.1 client, which moves it to Argon2id.
- **Claiming a project needs an editor.** Once every owner of a project has scheduled their
  account's deletion, an editor (no longer any member) can claim it, and an owner who cancels
  the deletion gets the role back.
- **The npm packages are discontinued.** `@atlastodo/client-core` and `@atlastodo/sdk` stop at
  0.1.x. The client core now ships as Rust crates and Dart packages, by git tag, and as binaries
  attached to each release; see [docs/integrations.md](https://github.com/atlastodo/atlas/blob/main/docs/integrations.md).

The apps have their own upgrade notes: Atlas Todo 0.2 is a new app (Flutter, for Android, the web
and the Linux desktop) whose release notes say what its users need to do.

### Features
- Access classes, so a commenter only adds their own entries
- A refused change no longer blocks sync
- Sign-ins carry an install key; the password checks offline
- Drop the TypeScript packages; ship the client core as release assets
- Dart client packages for the Flutter app
- Run the client crypto in the Rust client core

### Fixes
- Send changes held back by a refused edit in the same round
- Handle mismatched-scope reseal, project revocation tracking, and rejected-parent orphans
- Harden offline queueing, scope moves, key backfill, and left-project pruning
- Harden trust, sync, crypto, bridge, and Dart client packages
- Harden shared moves, backfill isolation, retention watermarks, purge, and WS
- Harden auth, passkeys, recovery slots, reports, and static ETags
- A web app's files revalidate by build, and go out precompressed
- Keep a contribution record in the scope it was made in
- Refuse the PBKDF2 password scheme
- Only an editor claims a leaving owner's project, and the owner gets it back
- Atlas_client re-exports coreReady and CoreError
- Lock the core-native workspace and allow atlas-bridge's licence in cargo-deny

### Documentation
- Upgrading to 0.2 runs three migrations
- Core as a generic backend, without 0.1's client code
- PBKDF2 accounts in the 0.2 upgrade notes
- What upgrading to 0.2 means for a server and its users
- Core as a generic sync backend, without 0.1's app details
- Work spec-driven: the specs lead, the code follows

### Maintenance
- 2 dependency updates, 8 maintenance commits (CI, build, tests) ([full list](https://github.com/atlastodo/atlas/compare/v0.1.22...v0.2.0))
