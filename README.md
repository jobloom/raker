<img src="Design/Raker.png" alt="Raker’s three-tine rake icon" width="64" height="64">

# Raker

Clear the clutter. Keep what matters.

Raker is a native macOS app that shows what uses your storage, explains every item, and removes only what you approve, with a receipt you can undo. It's open source and every feature is free.

## Screenshots

![Raker’s storage overview after scanning a sample folder](Design/Overview.png)

| Choose a folder to scan | Find the largest items |
| --- | --- |
| [![Scan choices for Downloads, Home Folder, and a selected folder](Design/Screenshots/choose-folder.png)](Design/Screenshots/choose-folder.png) | [![Studio Library folders ranked by size in Largest Items](Design/Screenshots/largest-items.png)](Design/Screenshots/largest-items.png) |
| **Explore folders in Space Lens** | **Choose which duplicate to keep** |
| [![Space Lens showing nested folders as colored rings](Design/Screenshots/space-lens.png)](Design/Screenshots/space-lens.png) | [![Two duplicate sets with a star beside each copy that stays](Design/Screenshots/duplicates.png)](Design/Screenshots/duplicates.png) |
| **Review the Tray before cleaning** | **Put items back from a receipt** |
| [![Tray review listing two selected files and their Trash destination](Design/Screenshots/tray-review.png)](Design/Screenshots/tray-review.png) | [![Example cleanup receipt with two items that can be put back from the Trash](Design/Screenshots/receipts.png)](Design/Screenshots/receipts.png) |

> **Status:** early development (milestone M0, foundations). The scanning engine, the safety policy, the rule engine with a baseline pack (app, browser and developer caches, including Xcode, simulator and package-manager data, iPhone updates, temporary files and logs, each explained), the cleanup engine (items that rebuild automatically are deleted, everything else goes to the Trash, with receipts, history and restore), Downloads & Installers and Large & Old (with where files came from and when they were last opened), exact duplicates (one copy of each always stays), exclusions and locked originals (shared by the app and the CLI), the Tray (what you choose in any section, kept across relaunches, reviewed and cleaned in one go), an inspector for the item in focus with keyboard review (Space previews, Delete stages, E excludes, L locks), "what is this?" for anything in Largest Items, which can also go in the Tray, an app uninstaller that finds each app's files across the Library and says how sure it is of each, leftovers of removed apps (only for what macOS knew as an app), Space Lens (a sunburst of any scanned folder that zooms with a morph, colored by folder or by age), a first-run welcome, an Access Center that shows which protected areas Raker can read and how to allow the rest, a command-line harness and the first SwiftUI screens work.

## Performance monitoring

Open **Performance** in the sidebar for live CPU usage, physical memory, memory pressure, compressed memory, swap, Wi-Fi and Ethernet throughput, startup-disk space, battery charge and the eight largest readable memory consumers. CPU and memory charts keep the latest 60 readings. Readings are taken every two seconds while the view is on screen, including while you use other apps, and stop when you leave the view, minimize its window or hide Raker. Nothing is saved to disk.

CPU is shown as a share of total capacity across all cores. Network rates include local transfers and exclude loopback and VPN tunnel counters to avoid counting traffic twice. Restricted measurements appear as unavailable. Battery charge is available on supported laptops; battery health and cycle counts remain future work.

The CLI offers the same system readings as a one-second sample: `raker performance`, or `raker performance --json` for scripts.

## Documents

- [docs/features.md](docs/features.md): research into Mac cleaner capabilities and the release scope
- [docs/architecture.md](docs/architecture.md): how Raker is built, its safety model, UI/UX design and roadmap

## Repository layout

```text
docs/                  research and architecture
Packages/RakerKit/     all app code, as a Swift package of focused modules
Scripts/               test and development helpers
.github/workflows/     continuous integration
```

`Scripts/package-app.sh` builds the app with its bundled CLI from the Swift package. The privileged helper and widget targets are roadmap work.

## Roadmap and release readiness

The full backlog is the [M0–R4 roadmap](docs/architecture.md#19-roadmap), with an [M0/R1 readiness audit](docs/architecture.md#release-readiness). Working development screens don't mean the first public release is ready: signing and notarization, permission tests across the supported macOS versions, profiling on reference hardware and accessibility checks remain release gates.

`Scripts/benchmark.py --files 10000 1000000 --enforce` checks warm-scan times and the size tree's estimated storage on disposable fixtures. The manual release workflow prepares notarized artifacts once its protected signing environment is set up; see [packaging and release](docs/architecture.md#171-packaging-and-release-commands).

## Requirements

- macOS 15 or later
- Swift 6 (Xcode 26 or later; Xcode 27 recommended)

The Command Line Tools alone can build and test the package. Two caveats apply until full Xcode is installed:

- SwiftUI's `@State`, `@Entry` and `#Preview` are macros whose plugin ships only with Xcode, so UI code keeps view state in `@Observable` feature models (which the architecture prefers anyway).
- `Scripts/test.sh` passes the Swift Testing macro plugin path explicitly, working around a SwiftPM quirk.

## Install

There's no download yet, so you build Raker from source. Install the Command Line Tools if you haven't (`xcode-select --install`), then:

```sh
git clone https://github.com/ismatsamadov/raker.git
cd raker
Scripts/install.sh
```

The script builds an optimized `Raker.app`, copies it to `/Applications` and opens it. The first run takes a minute or two.

To update, pull and run the script again. It quits Raker if it's open and replaces the app. Folder access you already granted is kept.

```sh
git pull
Scripts/install.sh
```

To uninstall, delete `/Applications/Raker.app`. To also remove the development signing identity, run `rm -rf ~/Library/Developer/Raker`.

## Build and run

```sh
# Tests
Scripts/test.sh

# Command-line harness. Only `clean --execute` removes anything.
cd Packages/RakerKit
swift run raker du ~/Downloads --depth 2
swift run raker largest /Applications --count 10
swift run raker downloads                   # where each download came from; installers of installed apps
swift run raker large ~ --not-opened-days 365
swift run raker dupes ~/Pictures            # identical files; ★ marks the copy that stays
swift run raker junk                        # caches, temporary files and logs, explained
swift run raker explain ~/Library/Caches    # what is this, who owns it, is it safe?
swift run raker clean                       # shows the plan; add --execute to clean
swift run raker history                     # past cleanups and their receipts
swift run raker restore <id>                # put back what a cleanup moved to the Trash
swift run raker exclude ~/Projects          # never suggest anything there (--lock: locked original)
swift run raker exclusions                  # list them; --remove <path> to drop one
swift run raker apps --by-size              # installed apps: version, source, Intel-only
swift run raker app docker                  # an app's files, and how sure Raker is of each
swift run raker leftovers                   # what removed apps left behind
swift run raker volume
swift run raker performance                 # CPU, memory, network, battery and memory consumers
swift run raker check ~/Library/Caches/com.example ~/Documents/file.pdf

# SwiftUI shell, wrapped in an app bundle and opened. Run setup-dev-signing.sh once
# first, or macOS asks for folder access again after every rebuild.
Scripts/setup-dev-signing.sh
Scripts/run-dev-app.sh
```
