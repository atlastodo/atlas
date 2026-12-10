# 0008: Who may write an entity is a generic access class the app chooses

## Context

A shared project has owners, editors and commenters. The server cannot see what a sealed op is
(decision 0006), so until now every member could push any sealed op, and the commenter role held
only in the app's UI. Checking it on the receiving devices alone is unsound: pulled ops carry no
server sequence, and the server re-stamps membership rows, so a device cannot tell whether a change
was made before or after its author lost the editor role.

Atlas is a generic sync backend. Core must not learn what a comment is, or need a release each time
an app adds a kind members may write.

## Decision

Every op carries an **access class**, a value core defines and apps choose per kind:

- `edit` (the default, left out on the wire): the entity is the project's content. In a shared
  project only editors and owners may push it.
- `contribute`: members add their own entries (todo's comments). Any active member, a commenter
  included, may push it, but a commenter only to an entity they first pushed. Touching someone
  else's contribution, or claiming an entity that already exists as one, takes an editor.

The app definition names each kind's class (`"access": "contribute"`, default `edit`), so which
kinds are contributions is the app's change alone. The server reads only the class on the op.

The server pins an entity's class and author in the scope the op was authorized against (the
project, or the author's own data) the first time a `contribute` op of it arrives there
(`contributions`). Every op it serves carries the class from the record for the scope the entity
has in the receiving account, not the pusher's claim, so a pin made in one project never reaches
an entity of the same id held elsewhere (an id an attacker learned, or the key-trust record's,
which every account shares). A move takes the record to the new scope. A receiving client opens the op and drops it when it is marked `contribute` but the
definition says its real kind is `edit`: the server let a mere member write it. The reverse, an
`edit` op of a contribute kind, passed the stricter check and is kept, so an older client's
editors keep working.

What the server learns is that an entity is a contribution, not its kind or what it belongs to.

## Consequences

- No protocol bump: discovery lists the capability `access_classes`. A client that does not mark its
  ops still syncs, but its commenters' comments are refused until it does.
- Comments from before the change carry no record; an editor or owner re-writing one claims it.
- The rule holds only for a server that applies it. A malicious server could still let a commenter
  edit, as it could hand out membership rows; signed write capabilities would close that, and wait
  for signed membership.
