<img src="Design/Raker.png" alt="Raker’s three-tine rake icon" width="64" height="64">

# Raker

Clear the clutter. Keep what matters.

Raker is a native macOS app that shows what uses your storage, explains every item, and removes only what you approve, with a receipt you can undo. Every feature is free for your own personal use.

## Screenshots

![Raker’s storage overview after scanning a sample folder](Design/Overview.png)

| Choose a folder to scan | Find the largest items |
| --- | --- |
| [![Scan choices for Downloads, Home Folder, and a selected folder](Design/Screenshots/choose-folder.png)](Design/Screenshots/choose-folder.png) | [![Studio Library folders ranked by size in Largest Items](Design/Screenshots/largest-items.png)](Design/Screenshots/largest-items.png) |
| **Explore folders in Space Lens** | **Choose which duplicate to keep** |
| [![Space Lens showing nested folders as colored rings](Design/Screenshots/space-lens.png)](Design/Screenshots/space-lens.png) | [![Two duplicate sets with a star beside each copy that stays](Design/Screenshots/duplicates.png)](Design/Screenshots/duplicates.png) |
| **Review the Tray before cleaning** | **Put items back from a receipt** |
| [![Tray review listing two selected files and their Trash destination](Design/Screenshots/tray-review.png)](Design/Screenshots/tray-review.png) | [![Example cleanup receipt with two items that can be put back from the Trash](Design/Screenshots/receipts.png)](Design/Screenshots/receipts.png) |

> **Status:** a personal app, built from source on the Mac that runs it and published nowhere; early development (milestone M0, foundations). The scanning engine, the safety policy (data apps manage, such as an app's sandbox, Trice's library, Photos, Music and TV libraries, Logic projects and Lightroom catalogs, is never suggested or counted as a cache or old download, is listed unchecked in Leftovers once its app is removed, and staging it asks first), the rule engine with a baseline pack (app, browser and developer caches, including Xcode, simulator and package-manager data, temporary files and logs, each explained, and iPhone updates, listed for review and never chosen for you), the cleanup engine (everything goes to the Trash by default, so every cleanup can be undone until the Trash is emptied; caches and temporary files are deleted permanently only if you turn that on in Settings › Cleanup or pass `--permanently-delete-rebuildable` to `raker clean`, and each time the confirmation says how many; with receipts, history and restore, to where items were, or, when something else is there now, under another name or into a folder you choose, which Put Back asks for, never over anything, and receipts saved as text or PDF), the Trash (Clean › Trash lists the Trash of each disk with its size and what's in it; emptying one, from there, from a receipt or from the menu bar, always asks first, naming how many items and how much space and saying it's permanent, and deletes only what it counted; a receipt then shows the free space right after emptying, labeled observed; Mail's Trash is shown for information only, since Mail empties it), Device Backups (Clean › Device Backups: each iPhone, iPad and iPod backup Finder made, by device, with its name, model, system version and date from its Info.plist, whether it's encrypted, archived or the device's only backup here, and the software Finder downloaded for them; the total is what System Settings counts as iOS Files, the same as System Data's; a backup may be the only copy, so none is ever chosen for you, one goes in the Tray only after a question that names it and is checked again right then, never while Finder is still writing it, and it leaves the Tray if Finder backs up into it meanwhile; cleaning checks it once more right before it goes, so a backup Finder wrote into meanwhile stays, and moves it to the Trash, where Put Back restores it; no rule may ever target a backup or the folders holding them, and Largest Items never stages a backup or anything in one, wherever it's kept), Largest Items (sortable, with each item's kind, when it was last opened and where it came from; filters by name, kind, size and age that search every folder below the one shown; hidden items, such as Library and dot folders, and the inside of apps and other packages only when you ask, with what the hidden items take shown), Downloads & Installers and Large & Old (with where files came from and when they were last opened; Downloads also lists what Viber and Zoom saved in Documents, once Raker may read it, never chosen for you; Large & Old narrows to video, audio, archives, disk images, documents or virtual machines, each from the size that's large for it; both grouped by kind, sortable, with bulk choices by kind and by how long since a file was opened, and Invert; bulk choices never take synced items, app data or the copy of a duplicate that stays; rows drag to the Tray), Screenshots & Media (the screenshots and screen recordings macOS marked as screen captures, in the folder the Screenshot app saves to and wherever Spotlight knows of them in your home folder, by month, each checked by you and moved to the Trash; folders macOS asks about are read only once it lets Raker in; and how much Music, TV and Podcasts keep downloaded, with a button to each app, which removes its own downloads), exact duplicates (one copy of each always stays: a locked original, else the copy in the highest of your ranked preferred folders, else the strategy's choice), exclusions and locked originals (shared by the app and the CLI; nothing they name, and no folder holding some, is ever chosen for you or removed, even when you add the rule after choosing the folder), the Tray (what you choose in any section, kept across relaunches, reviewed and cleaned in one go), an inspector for the item in focus with keyboard review (Space previews, Delete stages, E excludes, L locks), "what is this?" for anything in Largest Items, which can also go in the Tray, an app uninstaller that lists every app you can remove, wherever it is (macOS's own apps apart, never removed), finds each app's files across the Library and says how sure it is of each, reads what a Homebrew cask lists for its app from Homebrew's own records, offline, quits the app first (forcing it only after asking), stops its launch agents once they're in the Trash, only the ones launchd loaded from those files, lists what it installed for every user (its launch daemons, launch agents and privileged helper tools, never chosen for you; checked ones go after an administrator's password, and their jobs stop) and its package receipts (unchecked, forgotten only after a question that names them), explains when macOS's App Management keeps an app from going, suggests a vendor's own uninstaller when one exists, and opens an app dropped on it, Startup Items (Apps › Startup Items: what launchd starts, your launch agents, agents for every user, daemons and what apps registered, each with whether it's running, the app it belongs to, a missing program and who signed it; nothing is chosen for you; a checked one's property list goes to the Trash and its job stops, yours as you and the others after an administrator's password; Stop… asks first and stops only the job loaded from the file shown; what apps registered opens System Settings › Login Items), leftovers of removed apps (only for what macOS knew as an app; an app moved to the Trash offers its leftovers in a notification), the Overview's ring (it fills in by kind while the scan runs; hovering a kind shows its three largest items and clicking it lists them all in Largest Items; what couldn't be read is a hatched sliver; and the header says how free space changed since the scan before), the whole startup disk (Macintosh HD in the scope picker: its Data volume read once, so a folder macOS links into the root, such as Users or Applications, counts once, where you know it; macOS's sealed system volume as one item, “macOS”, and the disk's Preboot, Recovery, VM and Update volumes as one item each, from what each reports; the Overview says how much of the space macOS reports as used the scan accounts for; and every location it couldn't read is named as privacy-protected, which Full Disk Access or a Files & Folders switch opens, root-only, which an administrator can measure with a command Raker copies for Terminal, or protected by System Integrity Protection, which no app may read and nothing needs to), Space Lens (a sunburst or a treemap of any scanned folder, with a list of its items beside it that lights up with it; it zooms with a morph and colors by folder, by age or by safety, from rebuilds automatically to protected, never counting data apps manage as safe, and items drag to the Tray when they may go there), reminders and scheduled scans in What Grew (every week or month; a scheduled scan reads a folder or the whole disk at low priority, waits while you scan or clean or the Mac is in Low Power Mode or warm, saves the scan and tells you what grew, and never removes anything), growth alerts (the bell on a folder in What Grew tells you once when it grows past a limit, and again only after it was back under), grow-back in History (each receipt says how much of what it removed has come back since, from the saved scans made after it), System Data explained (System › System Data: how much System Settings counts as System Data, worked out the way System Settings does, from the used space less every other category it shows, and what it's made of: swap and the sleep image, caches and temporary files, logs, simulator runtimes, VM and container disks, Mail downloads, indexes and document versions, macOS's startup, recovery and update volumes, app data and hidden items, each with its largest places and a clone of an app counted with the app, and what isn't attributed as its own part; folders only root can read are measured after an administrator's password, only when you ask; iOS Files links to Device Backups), local snapshots and purgeable space (System › Snapshots: each snapshot with its date and who made it, explained, never deleted; a receipt's note about snapshots shows only when they may hold space, and links there), a Monitor under System in the sidebar (CPU, memory and memory pressure, network, the startup disk, battery charge and the processes using the most memory, read every two seconds while it's on screen and never saved), root operations for the few jobs only root can do (`sudo raker root …`: moving items out of /Library/Caches, /Library/Logs and /private/var/log, or an app's launch daemon, launch agent for every user or privileged helper tool, to your Trash, and with `--bootout` stopping the job launchd loaded from a property list that went, forgetting package receipts, booting out a daemon or an agent for every user in your session, flushing the DNS cache, reindexing Spotlight and measuring folders only root can read, each only inside its own fixed list of places and never in /System, /usr, /bin, /sbin, /private/var/db or /Library/Apple, every item checked again right before and every result recorded; items in the Tray from those folders go after one administrator password prompt, and Put Back on their receipt, or `sudo raker root restore`, puts them back), a first-run welcome, an Access Center that shows which protected areas Raker can read and how to allow the rest, a command-line harness and the first SwiftUI screens work.

## Documents

- [docs/features.md](docs/features.md): research into Mac cleaner capabilities and the release scope
- [docs/architecture.md](docs/architecture.md): how Raker is built, its safety model, UI/UX design and roadmap
- [docs/saved-scans.md](docs/saved-scans.md): what a saved scan records, where it's kept, how long, and how two are compared
- [docs/storage-monitor.md](docs/storage-monitor.md): free space in the menu bar and low-space notifications: what's read, how often, and what's kept

## Repository layout

```text
docs/                  research and architecture
Packages/RakerKit/     all app code, as a Swift package of focused modules
Packages/Vendor/       GRDB.swift and swift-argument-parser, kept here so nothing is fetched
Scripts/               build, install, test and development helpers
Makefile               make app, make install, make test, make check
```

`make app` (`Scripts/package-app.sh`) builds the app with its bundled CLI from the Swift package. Root operations run in that CLI, with `sudo` or through macOS's administrator prompt, so there's no privileged helper; the widget target is roadmap work.

## Roadmap

The full backlog is the [M0–R4 roadmap](docs/architecture.md#19-roadmap), with a [readiness audit](docs/architecture.md#readiness-audit) of what works and what hasn't been checked yet. Raker is for personal use and nothing is released, so none of it is a release gate.

`Scripts/benchmark.py --files 10000 1000000 --enforce` checks warm-scan times and the size tree's estimated storage on disposable fixtures. How Raker is built, signed and installed is in [Build and install](docs/architecture.md#17-build-and-install).

## Requirements

- macOS 15 or later
- The Command Line Tools with Swift 6 (`xcode-select --install`); Xcode isn't needed

The Command Line Tools alone build, test and install Raker. Two caveats apply without full Xcode:

- SwiftUI's `@State`, `@Entry` and `#Preview` are macros whose plugin ships only with Xcode, so UI code keeps view state in `@Observable` feature models (which the architecture prefers anyway).
- `Scripts/test.sh` passes the Swift Testing macro plugin path explicitly, working around a SwiftPM quirk.

## Install

Raker is a personal app: there's no download and no release, so you build it from source on the Mac that runs it. Install the Command Line Tools if you haven't (`xcode-select --install`), then:

```sh
git clone https://github.com/jobloom/raker.git
cd raker
make install
```

`make install` builds an optimized `Raker.app`, signs it with a local identity it creates the first time (`Scripts/setup-dev-signing.sh`), copies it to `/Applications` and opens it. Nothing is downloaded: the two packages Raker uses are in `Packages/Vendor/`. The first run takes a minute or two.

To update, pull and run it again. It quits Raker if it's open and replaces the app. Folder access you already granted is kept, because every build is signed with the same identity.

```sh
git pull
make install
```

To uninstall, delete `/Applications/Raker.app`. To also remove the development signing identity, run `rm -rf ~/Library/Developer/Raker`.

## Build and run

```sh
make test      # every test suite (Scripts/test.sh)
make check     # the scripts parse
make app       # build/Raker.app, without installing it

# Command-line harness. Only `clean --execute`, `trash empty` and `root` remove anything, and each asks first.
cd Packages/RakerKit
swift run raker du ~/Downloads --depth 2
swift run raker du --disk --show-skipped    # the whole startup disk, with what macOS reports used; gaps named
swift run raker largest /Applications --count 10
swift run raker downloads                   # where each download came from; installers of installed apps
swift run raker large ~ --not-opened-days 365
swift run raker screenshots                 # screenshots and screen recordings by month, from the screenshot folder and Spotlight
swift run raker media                       # what Music, TV and Podcasts keep downloaded, and how to remove it there
swift run raker dupes ~/Pictures            # identical files; ★ marks the copy that stays
swift run raker junk                        # caches, temporary files and logs, explained
swift run raker explain ~/Library/Caches    # what is this, who owns it, is it safe?
swift run raker clean                       # shows the plan; --execute moves it to the Trash
swift run raker trash                       # every Trash with its size, and Mail's Trash for information
swift run raker trash empty                 # empties the home folder's Trash for good, after a yes; or name a disk
swift run raker device-backups              # iPhone and iPad backups by device, and .ipsw files: iOS Files
swift run raker history                     # past cleanups and their receipts
swift run raker history <id>                # one cleanup's whole receipt as text; --output saves it
swift run raker restore <id>                # put back what a cleanup moved to the Trash, never over anything
swift run raker restore <id> --to ~/Desktop # into a folder instead; --keep-both renames a taken name
swift run raker exclude ~/Projects          # never suggest anything there (--lock: locked original)
swift run raker exclusions                  # list them; --remove <path> to drop one
swift run raker apps --by-size              # apps you can remove, wherever they are; --show macos for macOS's own
swift run raker app docker                  # an app's files, what it installed for every user, its receipts and its cask's list
swift run raker leftovers                   # what removed apps left behind
swift run raker startup-items               # what launchd starts: loaded or not, owner, program, signature
swift run raker volume
swift run raker system-data                 # what System Settings counts as System Data, and what it's made of
swift run raker local-snapshots             # the startup disk's local snapshots and purgeable space, explained
swift run raker performance                 # CPU, memory, network, battery and memory consumers
swift run raker snapshots capture ~/Downloads # save the folder's size and its items of 10 MB and up
swift run raker snapshots list              # saved scans, newest first; --json for every detail
swift run raker snapshots show <id>         # one saved scan; never a cleanup plan
swift run raker snapshots compare <id> <id> # what grew and shrank between two saved scans of a folder
swift run raker snapshots remove <id>       # Raker's own history only; --all removes every saved scan
swift run raker check ~/Library/Caches/com.example ~/Documents/file.pdf

# Root operations, with the installed app's CLI and sudo. --dry-run changes nothing and works without sudo.
sudo /Applications/Raker.app/Contents/Helpers/raker root remove-caches --dry-run   # what's in the system's caches and logs
sudo /Applications/Raker.app/Contents/Helpers/raker root remove-caches /Library/Caches/com.example  # to your Trash
sudo /Applications/Raker.app/Contents/Helpers/raker root restore <id>      # put back what a root removal moved
sudo /Applications/Raker.app/Contents/Helpers/raker root measure /private/var/root  # a folder only root can read
sudo /Applications/Raker.app/Contents/Helpers/raker root measure --json /Library/Caches | /Applications/Raker.app/Contents/Helpers/raker system-data --root-measurements -  # System Data with what root read
sudo /Applications/Raker.app/Contents/Helpers/raker root remove-components --bootout /Library/LaunchDaemons/com.example.helper.plist  # to your Trash, and stops its job
sudo /Applications/Raker.app/Contents/Helpers/raker root flush-dns         # also forget-receipt, bootout, reindex-spotlight

# SwiftUI shell, wrapped in an app bundle and opened. Run setup-dev-signing.sh once
# first, or macOS asks for folder access again after every rebuild.
Scripts/setup-dev-signing.sh
Scripts/run-dev-app.sh
```

## License

Raker is free for individuals' private, noncommercial use under the
[Raker Personal Use License](LICENSE). You may build and run it, clean up your own files with it,
and make private changes for your own use. Commercial use, use for an organization or on other
people's computers, redistribution, and publishing modified versions require a separate written
license from Ismat Samadov.

These terms cover Raker's original code, rules and design. The vendored libraries in
`Packages/Vendor/`, GRDB.swift (MIT) and Swift Argument Parser (Apache 2.0), keep their own
licenses. The full terms are in [LICENSE](LICENSE), also included in built apps at
`Contents/Resources/LICENSE`, with the libraries' licenses in `Contents/Resources/ThirdParty/`.
This is a restricted personal use license, not an open source license.
