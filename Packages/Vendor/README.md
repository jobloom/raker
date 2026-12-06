# Raker's vendored packages

The two Swift packages RakerKit builds with are kept here, so a clone of the repository builds,
tests and installs Raker with nothing fetched. `Packages/RakerKit/Package.swift` names them by
path. Each folder holds the package's own sources, byte for byte as released, with its license,
and a trimmed copy of its own manifest: only the targets Raker builds, a first comment saying
what was left out, and `-suppress-warnings`, since their warnings are not Raker's to fix.

| Folder | Package | Release | Commit | License |
|---|---|---|---|---|
| `GRDB.swift/` | [groue/GRDB.swift](https://github.com/groue/GRDB.swift) | 7.12.0 (tag `v7.12.0`) | `92a554cd0d5e8d67cb18993c6054e73fe42c066c` | MIT, `LICENSE` |
| `swift-argument-parser/` | [apple/swift-argument-parser](https://github.com/apple/swift-argument-parser) | 1.8.2 (tag `1.8.2`) | `6a52f3251125d74daf04fcbd5e6f08a75d074382` | Apache 2.0 with Runtime Library Exception, `LICENSE.txt` |

These are the versions `Package.resolved` pinned when SwiftPM still fetched them.

What each keeps:

- **GRDB.swift**: `GRDB/`, its sources, without `Documentation.docc`; `Sources/GRDBSQLite`,
  the system SQLite it builds on. Left out: the SQLCipher and custom-SQLite variants, the
  dynamic library product, tests, documentation and project files. Used by `Persistence`
  and the tests that open its databases.
- **swift-argument-parser**: `Sources/ArgumentParser`, without `Documentation.docc`, and
  `Sources/ArgumentParserToolInfo`, which it builds on. Left out: the test helpers, tests,
  examples, the `generate-manual` and `generate-docc-reference` tools and their plugins, and
  the CMake files. Used by the `raker` command-line tool.

To move to a new release:

1. Check out the release of each package and copy the folders above over these, leaving out
   what is listed as left out.
2. Bring each trimmed `Package.swift` up to date with the release's own: its tools version,
   platforms, settings and targets, keeping only the targets above.
3. Update this table, then run `make test` and `make app`.
