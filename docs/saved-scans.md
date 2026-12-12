# Saved scans

A saved scan records how much space a folder and its largest items used when a scan finished, so a later scan can show what grew. It's history only: nothing in a saved scan can become a cleanup selection, and saving, reading, comparing or removing saved scans never opens or changes the scanned files.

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
- **The retention periods** are the `savedScanRetention` table in the same database (migration v8): at most one row, STRICT, with CHECK constraints on each period (0 to 3,650 days, 0 to 120 months). No row means the standard periods.
- **The files** are `~/Library/Application Support/<bundle id>/Snapshots/<volume UUID or "unknown">/<scan UUID>.rks`. The folders are readable only by you (0700), and so are the files (0600).

The index decides which saved scans exist. To save one, Raker writes its file under a temporary name in the same folder (`.<scan UUID>.rks.partial`), flushes it to the disk with `F_FULLFSYNC`, renames it into place without replacing anything, and then inserts the row. If the row can't be written or committed, the file is removed. When the store opens, it removes files that no row lists and unfinished temporary files once they're ten minutes old, which leaves a save still in progress in another process alone. It removes only names it writes itself, only inside its volume folders, and never through a link.

A row is read on its own, so a row that this version of Raker can't interpret is listed as unreadable instead of hiding the others, and removing a saved scan never reads its row or its file.

## File format

A file starts with the eight bytes `RAKERSNP`, the format version (two bytes), the payload's length and the compressed length (eight bytes each, all little-endian) and the payload's SHA-256. The payload follows, compressed with LZFSE: a binary property list of the version's file types.

Version 1's types are frozen: `SnapshotFileV1` and its parts in the Persistence module, with explicit keys. New values of the open lists (item kinds, reasons a location couldn't be read, protected areas) can be added, and older versions read them as unknown. Any other change needs new types and a new version number, and Raker keeps reading the older versions. A version 1 file is kept in the tests (`Tests/PersistenceTests/Fixtures/golden-v1.rks`), and it must keep reading back exactly as it was written.

Opening a saved scan checks the lengths, the checksum and the version, then that the contents are consistent and match the index row, before anything is shown. Each problem has its own error: no saved scan with that identifier, a missing file, a damaged file, a format version this Raker can't read, or an index row it can't read. A damaged or unreadable saved scan is kept until you remove it.

## Comparing saved scans

Two saved scans of the same folder on the same disk can be compared, in the app's What Grew screen or with `raker snapshots compare`. The comparison pairs items by their path below the folder, as bytes, so two spellings of the same name stay two items, and lists:

- **Grew** and **Shrank**: items recorded by both scans, with their exact change, and items only one scan recorded, with the least they can have changed. An item one scan has and the other doesn't may be new, moved, renamed, removed, or just under the other scan's threshold, so it's shown as, say, "under 10 MB or not there → 510 MB", never as created or deleted. A moved or renamed item shows up twice, where it was and where it is now.
- **Couldn't compare**: items that hold, or sit inside, a location either scan couldn't read (or an item whose size it couldn't read). Their sizes as measured are shown, but not a change, because part of them is unknown. The folder's own total is exact only when both scans read everything.

An item only one scan recorded is listed only when it's at least the other scan's threshold: when a finer scan kept it and a coarser one would have left it out anyway, its absence says nothing. A folder's change includes the changes inside it, so nested items overlap and are never added up.

Scans of different folders, of the same path on different disks, or with different settings for other volumes inside the folder can't be compared. Neither can a scan that doesn't know its disk: the scan reads the volume's UUID before and after, and keeps none when they differ or the volume has none.

Comparing runs off the main thread and stops when another pair is chosen. It reads only Raker's two files.

### Change per kind

The comparison also adds up the change per kind, with the kinds of the Overview's breakdown (`StorageKindClassifier`): a file counts by its name; an app, a developer folder such as `node_modules` or another package, such as a Photos library, a sparse bundle or a virtual machine, as one item of its kind (`kind(ofFolderNamed:)`, as the Overview and Largest Items count it); and any other folder through the items saved inside it, so nothing is counted twice. For each kind:

- **The change** is exact: it counts only items both scans recorded, with nothing either scan couldn't read in or around them, as how much the ones that grew grew and the ones that shrank shrank, and the net of the two.
- **Items only one scan recorded**, such as a new download or a removed installer, are counted apart: how many only the later scan has, and how many only the earlier one, each with the least they changed. They never go into the exact change.

Items whose change isn't known, because part of them couldn't be read, don't count anywhere, and items under the threshold aren't saved, so the kinds don't add up to the folder's change.

## Privacy and retention

Saved scans contain the names, sizes and dates of every file and folder above the threshold in the scanned folder, and the paths Raker couldn't read. They stay on this Mac in Raker's private folder, and they're never logged or sent anywhere.

Saved scans are thinned as they age (architecture §6.4). By default Raker keeps every saved scan from the last day, then the newest of each day for 30 days, then the newest of each week for 6 months, and always the newest scan of each folder, however old, so a new scan has something to be compared with. Ages go by when a scan finished, not by when it was saved, and days and weeks are the Mac's own. Scans are thinned per folder, disk and setting, the way they're compared, so many scans of one folder never push out another's. A record this version of Raker can't read stays until it's removed. The app applies retention when it opens the store and after each save, and `raker snapshots capture` after saving; the scan just saved always stays.

The three periods can be changed under **Keep Saved Scans** in What Grew. They're kept in the database, so the app and `raker snapshots capture` apply the same ones; the command line has no option to change them. Longer periods apply at once. Periods that would remove saved scans now ask first: Raker lists the saved scans again, after anything still under way, counts the ones the new periods don't keep, and names that count and the new periods. Nothing changes until you agree; Cancel keeps the current periods. Agreeing stores the periods and removes those saved scans, never the scanned files.

Removing a saved scan, or all of them with **Remove All Saved Scans** in What Grew or `raker snapshots remove --all`, deletes the rows and the files. SQLite can keep a deleted row's values in free pages until the database is compacted.

## Command line

From `Packages/RakerKit`:

```sh
swift run raker snapshots capture ~/Downloads   # scan and save; --minimum-bytes sets the threshold
swift run raker snapshots list                  # newest first; --json for every detail
swift run raker snapshots show <id>             # one saved scan, as JSON
swift run raker snapshots compare <id> <id>     # what grew and shrank, in either order; --json for every item
swift run raker snapshots remove <id>           # one saved scan, unreadable ones included
swift run raker snapshots remove --all          # every saved scan, after asking; --yes doesn't ask
```

`compare` lists 20 items of each kind; `--limit 0` lists them all. It prints the change per kind before the lists. Its JSON gives each item's `path`, `kind`, `before` and `after` (`{"bytes": n}` when recorded, `{"notRecordedUnder": threshold}` when not), `changeBytes` and whether that's `exact`. For an item in `uncertain`, `changeBytes` is the difference as measured.

The JSON's `categories` lists every kind, in the Overview's order, unchanged ones included: `kind` (`apps`, `installers`, `archives`, `media`, `documents`, `developer` or `other`), the exact change as `grewBytes` and `grewCount`, `shrankBytes` and `shrankCount`, and their net `changeBytes` (negative when the kind shrank), then the items only one scan recorded as `onlyLaterCount` and `onlyLaterAtLeastBytes`, and `onlyEarlierCount` and `onlyEarlierAtLeastBytes`.

`--database` and `--snapshot-directory` point a subcommand at another database and its own folder of saved-scan files. They're accepted only together, because the files in a folder belong to one database's index, and opening the store removes files its index doesn't list.

## The app

**What Grew**, under History in the sidebar, saves the last finished scan from Overview with **Save Scan** (items of at least 1, 10 or 100 MB), and doesn't offer to save the same scan twice.

**Saving automatically.** Each scan the Overview finishes is saved once, without Save Scan, while **Save each full scan for What Grew** is on in Settings › Saved Scans: a scan started from the Overview or the menu bar, and the one Raker runs after a cleanup inside the scanned folder. It keeps the items of at least the size set in What Grew, which starts at 10 MB each time Raker opens. A stopped scan isn't saved, and a scan saved already isn't saved again. The setting is on unless you turn it off, because What Grew has nothing to compare until scans are saved, and saved scans are small, stay on this Mac and are thinned by retention; turning it off keeps the scans already saved. The save waits for anything the store is doing, then retention runs, as after Save Scan, and What Grew chooses that folder's newest pair: it compares them at once while What Grew is the section shown, and otherwise when it next appears, so a scan never reads saved scans for a screen nobody is looking at.

**Saving on a schedule.** A scheduled scan (What Grew › Reminders and scheduled scans) is always saved, whatever that setting says, since What Grew is what it's for. It keeps the items of at least the size set in What Grew too. It waits behind anything the store is doing, retention runs after it, and What Grew keeps the folder and pair it shows, choosing the new scan's folder only when it shows none yet. Growth alerts are checked against the scan itself, before it's saved, so they see every item, not only those of the threshold and up.

For the chosen folder it compares the newest scan with the one before it on the same disk, or any earlier and later pair, and shows:

- **A timeline** of the space the folder used at each saved scan on that disk. Its size axis spans the folder's sizes rather than starting at zero (at least 5% of the largest size high), so growth of a few gigabytes in a large folder shows. A cross marks a scan that couldn't read some locations. A dashed line marks a cleanup from Raker's history that moved items inside the folder to the Trash or deleted them, between the first and the last saved scan, counting only items not put back since; a cleanup still running isn't marked yet. A triangle marks sudden growth: a saved scan the folder grew to by 1 GB or more for each day since the one before, counting at least one day; when either scan couldn't read some locations, the mark says the growth is as measured. The six newest marks are listed in words under the chart.
- **The change per kind**, as described above, with the exact change on the right and the items only one scan recorded beside it.
- **What grew and shrank**, at most 100 items each. Each folder in the lists has a sparkline: its size at the timeline's saved scans, placed by time, with a break where a scan didn't record it. Raker reads the saved scans for them one at a time, off the main thread, after the comparison: all of them, or 40 spread from the first to the last on a longer timeline. VoiceOver reads how many scans recorded the folder and its range.

A folder in the lists can be scanned again, live, with the magnifying glass; the saved scan itself never becomes a selection. Saved scans can be removed one at a time, with unreadable records, or all at once, each after asking, and **Keep Saved Scans** sets the retention periods.

The app opens the store the first time What Grew needs it, off the main thread, because opening removes leftover files. Saved scans are off when the app has no folder for them, as in tests that use a database in memory: a folder only ever goes with its own database.

## Not built yet

FSEvents checkpoints for incremental rescans, and growth alerts.
