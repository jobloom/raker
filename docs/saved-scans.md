# Saved scans

A saved scan records how much space a folder and its largest items used when a scan finished, so a later scan can show what grew. It's history only: nothing in a saved scan can become a cleanup selection, and saving, reading or removing saved scans never opens or changes the scanned files.

## What a saved scan records

- The scanned folder's path, its size (logical, allocated and reclaimable), how many items the scan saw, and whether it crossed into other volumes.
- When the scan finished, to the millisecond, and the UUID of the volume that held the folder. The volume is read before and after the scan and kept only when both agree, so a disk swapped in at the same path is never taken for the first one.
- Every file and folder below it that uses at least the threshold: 10 MB of allocated space by default, counted in decimal units as Finder does. For each one: its path below the folder, its kind, sizes and modification date (to the second), and for a folder, how many items it holds.
- The locations the scan couldn't read, with the reason, and the items whose attributes couldn't be read.

Only a finished scan can be saved. Saved scans are sparse: an item missing from one may have fallen below the threshold or become unreadable rather than been deleted, so comparisons have to keep that uncertainty.

## Size limit

One saved scan holds at most 64 MB, measured on its encoded contents before compression. When a scan's items don't fit, Raker raises the threshold until they do and keeps the largest items. Items of the same size stay or go together, and a kept item's folders always stay, because a folder is never smaller than what it holds. The saved scan records both the requested threshold and the one it uses, and `capture` says when it raised it. Saving fails only when the unreadable locations alone don't fit.

## Where saved scans live

- **The index** is the `savedScan` table in Raker's database, `~/Library/Application Support/<bundle id>/raker.sqlite`: one row per saved scan. It's a STRICT table of scalar columns (identifier, folder path, time, volume, thresholds, counts and the folder's sizes) with CHECK constraints, and it holds no path below the scanned folder.
- **The files** are `~/Library/Application Support/<bundle id>/Snapshots/<volume UUID or "unknown">/<scan UUID>.rks`. The folders are readable only by you (0700), and so are the files (0600).

The index decides which saved scans exist. To save one, Raker writes its file under a temporary name in the same folder (`.<scan UUID>.rks.partial`), flushes it to the disk with `F_FULLFSYNC`, renames it into place without replacing anything, and then inserts the row. If the row can't be written or committed, the file is removed. When the store opens, it removes files that no row lists and unfinished temporary files once they're ten minutes old, which leaves a save still in progress in another process alone. It removes only names it writes itself, only inside its volume folders, and never through a link.

A row is read on its own, so a row that this version of Raker can't interpret is listed as unreadable instead of hiding the others, and removing a saved scan never reads its row or its file.

## File format

A file starts with the eight bytes `RAKERSNP`, the format version (two bytes), the payload's length and the compressed length (eight bytes each, all little-endian) and the payload's SHA-256. The payload follows, compressed with LZFSE: a binary property list of the version's file types.

Version 1's types are frozen: `SnapshotFileV1` and its parts in the Persistence module, with explicit keys. New values of the open lists (item kinds, reasons a location couldn't be read, protected areas) can be added, and older versions read them as unknown. Any other change needs new types and a new version number, and Raker keeps reading the older versions. A version 1 file is kept in the tests (`Tests/PersistenceTests/Fixtures/golden-v1.rks`), and it must keep reading back exactly as it was written.

Opening a saved scan checks the lengths, the checksum and the version, then that the contents are consistent and match the index row, before anything is shown. Each problem has its own error: no saved scan with that identifier, a missing file, a damaged file, a format version this Raker can't read, or an index row it can't read. A damaged or unreadable saved scan is kept until you remove it.

## Privacy and retention

Saved scans contain the names, sizes and dates of every file and folder above the threshold in the scanned folder, and the paths Raker couldn't read. They stay on this Mac in Raker's private folder, and they're never logged or sent anywhere.

There's no automatic retention yet, so saved scans stay until you remove them. The app must not offer a way to save scans, such as the planned What grew screen's Save button, until retention exists (daily snapshots for 30 days and weekly ones for 6 months, architecture §6.4); otherwise history grows without bound. Removing a saved scan deletes its row and its file. SQLite can keep a deleted row's values in free pages until the database is compacted.

## Command line

From `Packages/RakerKit`:

```sh
swift run raker snapshots capture ~/Downloads   # scan and save; --minimum-bytes sets the threshold
swift run raker snapshots list                  # newest first; --json for every detail
swift run raker snapshots show <id>             # one saved scan, as JSON
swift run raker snapshots remove <id>           # one saved scan, unreadable ones included
swift run raker snapshots remove --all          # every saved scan, after asking; --yes doesn't ask
```

`--database` and `--snapshot-directory` point a subcommand at another database and its own folder of saved-scan files. They're accepted only together, because the files in a folder belong to one database's index, and opening the store removes files its index doesn't list.

## Not built yet

Saving automatically after a full scan, retention, comparing saved scans in What grew, FSEvents checkpoints for incremental rescans, and growth alerts.
