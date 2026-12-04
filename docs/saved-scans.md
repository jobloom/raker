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

The app's **What grew** section saves the latest completed Overview scan and compares two
baselines. Choose the same folder, then an older and newer observation. The timeline uses
the scan's completion time, even if it is saved later, and includes
only completely measured observations of the selected volume and traversal policy. Matched
paths have exact allocated-size deltas; one-sided entries are labeled **Not recorded**, and
paths affected by access gaps have no exact delta. Nested folder changes overlap and are
never summed. At most 500 ranked changes are rendered at once. **Scan Folder** starts a fresh
live scan; it does not turn historical entries into cleanup findings. Removing a baseline
requires confirmation and keeps source files.

The same comparison is available as `raker snapshots compare <older> <newer> [--json]`.
Scope/volume/policy mismatches and reversed dates are refused. A baseline without a persistent
volume identity cannot verify the same disk and is not compared. Identity is captured during the
scan (and withheld if it differs at completion), rather than looked up when the scan is saved later.

Automatic daily/weekly capture and retention, cleanup annotations, per-folder sparklines,
FSEvents checkpoints/incremental replay and growth alerts remain separate roadmap work; these
snapshots contain no event checkpoint and cannot justify incremental rescanning.
