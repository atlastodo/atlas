## v0.2.0-rc.5

v0.2.0-rc.4 was tagged but not released (its core binaries failed to build), so this release carries its changes.

### Features
- Access classes, so a commenter only adds their own entries

### Fixes
- Refuse the PBKDF2 password scheme
- Only an editor claims a leaving owner's project, and the owner gets it back

### Documentation
- PBKDF2 accounts in the 0.2 upgrade notes
- What upgrading to 0.2 means for a server and its users
- Core as a generic sync backend, without 0.1's app details

### Maintenance
- 1 dependency update, 3 maintenance commits (CI, build, tests) ([full list](https://github.com/atlastodo/atlas/compare/v0.2.0-rc.3...v0.2.0-rc.5))
