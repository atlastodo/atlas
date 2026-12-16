# Roadmap

Atlas is a sync backend whose server cannot read your data, that you can run yourself, and that
works offline on every device. Everything below serves that; a feature that needs the server to
see plaintext is out, however useful. Each app built on it keeps its own roadmap (Atlas Todo's:
[atlastodo/atlas-todo ROADMAP.md](https://github.com/atlastodo/atlas-todo/blob/main/ROADMAP.md)).

This is a direction, not a schedule. It is maintained by one person in their spare time.

## Before 1.0

- **A stable sync protocol** with a compatibility promise across minor versions
  ([sync-protocol.md](./docs/sync-protocol.md) is unstable until then).
- **An independent review of the cryptography.** Until then, [SECURITY.md](./SECURITY.md) lists
  what is and is not protected.

## Later, maybe

- Client core builds for macOS, Windows and iOS, so apps can ship there (today: Android, Linux
  and the web).
- A CalDAV bridge that runs on a device, where the keys are ([decision 0002](./docs/decisions/0002-no-caldav.md)).

## Not planned

- **Server-side features that need plaintext**, such as server-side search, email digests of
  content or a server-run CalDAV endpoint ([decision 0002](./docs/decisions/0002-no-caldav.md)).
- **App-specific logic in core**: an app's rules and UI live in its own repository, on its app
  definition.
- **Running several server instances behind a load balancer.** One instance serves a household or
  a small team.
- **Telemetry or analytics** of any kind.

Want something that isn't here? Start a thread in
[Discussions → Ideas](https://github.com/atlastodo/atlas/discussions/categories/ideas) first.
