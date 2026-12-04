# Saved scans

R2 starts with explicitly saved, read-only size baselines. A baseline records a completed
metadata traversal, its root, volume UUID when available, date, size threshold, measured root
sizes, counts and named access gaps. Stopped traversals cannot become baselines. Files whose
attributes were unreadable are recorded separately from directory access failures.

The root is always retained. Other folders and ordinary files are retained only above the
allocated-size threshold (10 MiB by default), following the sparse history design in
architecture §6.4. A missing entry in another sparse snapshot does **not** establish that a
file was deleted: it may have fallen below the threshold or become unreadable. Comparisons
must preserve that uncertainty. Snapshot entries are never cleanup findings or removal plans.

From `Packages/RakerKit`:

```sh
swift run raker snapshots capture ~/Downloads
swift run raker snapshots list --json
swift run raker snapshots show <uuid>
swift run raker snapshots remove <uuid>
```

`capture --minimum-bytes <bytes>` changes the threshold. Each subcommand accepts `--database`
and `--snapshot-directory` for isolated use. Removing history removes only Raker's own file
and index entry; it never opens or removes the source files.

SQLite migration v4 adds the small history index without changing cleanup receipts, the Tray
or user rules. Immutable files live in `Snapshots/<volume UUID or unknown>/<snapshot UUID>.rks`
under Application Support, with private directory/file permissions. Each file has an eight-byte
magic, a little-endian format version and compressed/uncompressed lengths, a SHA-256 payload checksum, and
an LZFSE-compressed binary plist. Payloads are capped at 64 MiB; decoding checks the declared
length, checksum, version and model/path invariants before exposing data. Unreadable or future
files are kept and reported as errors. A missing payload remains indexed until explicitly removed.

This PR provides capture, persistence and CLI inspection. The separate **What grew** PR will
add the app's history/comparison flow. Automatic daily/weekly capture and retention, timelines,
FSEvents checkpoints/incremental replay and growth alerts remain separate roadmap work; these
snapshots contain no event checkpoint and cannot justify incremental rescanning.
