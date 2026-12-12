# Raker: Architecture

> **Status:** Proposal v0.1, for review before any code is written · **Date:** 2026-11-22
> **Scope:** a native macOS app that finds what uses storage, explains it, and removes what the user approves. Built for personal use, and every feature is free.
> **Read with:** [`features.md`](features.md), the capability research and release scope this architecture implements.
> "Raker" is the working name, taken from the repository.

## Contents

1. [Summary and key decisions](#1-summary-and-key-decisions)
2. [Context, goals and constraints](#2-context-goals-and-constraints)
3. [System overview](#3-system-overview)
4. [Code structure](#4-code-structure)
5. [Core domain: the cleanup pipeline](#5-core-domain-the-cleanup-pipeline)
6. [Scanning and indexing](#6-scanning-and-indexing)
7. [Knowledge base: rule packs](#7-knowledge-base-rule-packs)
8. [Cleaning engine and safety](#8-cleaning-engine-and-safety)
9. [Permissions and privileged operations](#9-permissions-and-privileged-operations)
10. [Feature modules and the capability map](#10-feature-modules-and-the-capability-map)
11. [Experience architecture (UI/UX)](#11-experience-architecture-uiux)
12. [Concurrency and performance](#12-concurrency-and-performance)
13. [Persistence and data](#13-persistence-and-data)
14. [Security and privacy](#14-security-and-privacy)
15. [Dependencies](#15-dependencies)
16. [Testing](#16-testing)
17. [Build and install](#17-build-and-install)
18. [Observability and support](#18-observability-and-support)
19. [Roadmap](#19-roadmap)
20. [Risks and validation spikes](#20-risks-and-validation-spikes)
21. [Decisions needed from the owner](#21-decisions-needed-from-the-owner)

Appendices: [A. Glossary](#appendix-a-glossary) · [B. Info.plist and entitlements](#appendix-b-infoplist-and-entitlements) · [C. Helper XPC interface](#appendix-c-helper-xpc-interface)

A *spike* below is a short, time-boxed experiment in milestone M0 that must confirm an assumption before the design depends on it.

---

## 1. Summary and key decisions

Raker is a native macOS app written in **Swift 6** with **SwiftUI**, using AppKit where SwiftUI falls short. It ships outside the Mac App Store as a **Developer ID–signed, notarized** app (GitHub Releases, Homebrew cask, Sparkle updates), because whole-disk analysis, app removal and system-level tasks don't work inside the App Sandbox.

A single pipeline powers every feature: **scope → scan → findings → review → plan → execute → receipt**. Knowledge about what is safe to remove lives in **signed, declarative rule packs** that contributors can extend without writing Swift. Removal goes to the **Trash by default**, every action is journaled, and each cleanup reports separately what was selected, what moved, and how free space actually changed.

The interface is part of the architecture, not a skin applied at the end: a calm glass-and-light design (Liquid Glass on macOS 26 and later), visualizations that fill in live while a scan runs, one review surface where every item explains itself, and a receipt you can undo (§11).

### Decisions at a glance

| ID | Topic | Decision | See |
|---|---|---|---|
| D1 | Languages | Swift 6 everywhere: app, privileged helper, CLI, build tools. **Go isn't needed**; it's reserved for a server component if one is ever added. | §2.4 |
| D2 | UI stack | SwiftUI first; AppKit for very large tables and window details; Metal shaders for signature visuals. `@Observable` feature models, no UI framework dependency. | §11 |
| D3 | Minimum macOS | 15 Sequoia, the oldest version Apple still patches. Liquid Glass refinements on 26+. Tested on 15, 26 and 27, including 27.3's Full Disk Access changes. Universal binary. | §2.5 |
| D4 | Distribution | Developer ID + notarization; DMG on GitHub Releases, Homebrew cask, Sparkle 2. No Mac App Store build for now; the core stays edition-agnostic. | §2.6, §17 |
| D5 | Sandbox | Not sandboxed. Hardened runtime. Least privilege through permissions requested at the point of need. | §9 |
| D6 | Processes | One GUI process (window, menu bar, background jobs), an optional root helper registered with `SMAppService`, and a `raker` CLI. **Built instead of the helper:** root operations in the CLI, run with `sudo` or through macOS's administrator prompt (§9.4). | §3 |
| D7 | Code layout | Monorepo: a thin Xcode project plus one local Swift package of focused modules. | §4 |
| D8 | Core model | Plan-centric: nothing is removed except through a reviewed, validated `CleanupPlan`. | §5 |
| D9 | Removal | The Trash for everything by default. Permanent deletion only for data a rule marks as rebuilding itself, with a setting that's off by default and a confirmation that names the count. Journal with restore. | §8 |
| D10 | Knowledge | YAML rules compiled into signed JSON packs. Rules can't run shell commands. Homebrew cask `zap` data imported. | §7 |
| D11 | Storage | SQLite through GRDB for history and settings data; compact compressed snapshots for disk trees. | §13 |
| D12 | Privacy | No telemetry, no accounts, works offline. Every network endpoint is listed and can be switched off. | §14 |
| D13 | License | Apache-2.0 with DCO sign-off recommended; the owner decides. | §21 |

---

## 2. Context, goals and constraints

### 2.1 Product thesis

From `features.md`: the first release helps someone who is running out of space find files they recognize, decide what to remove, and verify how much space came back. Later releases explain recurring growth, then add app, system and specialist tools. The owner adds two requirements: **advanced features are free** (no paid tier, no feature gating), and **the interface must be outstanding**.

### 2.2 Goals

1. **Safe by construction.** Bugs and bad rules must not destroy data. Personal files are never preselected. Every action is reversible, or labeled permanent before it runs.
2. **Understandable.** Every finding says what it is, why it was found, what happens if it's removed, and where it goes.
3. **Outstanding native experience.** Fluid at 120 Hz, beautiful in light and dark, fully accessible, unmistakably a Mac app.
4. **Fast.** Results stream in while scanning; a typical home folder takes seconds.
5. **Complete and free.** Covers the storage, app, developer and maintenance capabilities surveyed in `features.md`, without paywalls.
6. **Open and extensible.** Cleanup knowledge is data that contributors review and extend.
7. **Private.** Processing stays on the Mac. Nothing leaves it unless the user turns on a network feature.

### 2.3 Non-goals

| Not building | Reason |
|---|---|
| Antivirus, VPN, ad blocking, breach alerts | Different jobs that need their own evidence (`features.md`: separate product decision). |
| A "free up RAM" button | macOS manages memory. Raker shows memory pressure and the top consumers instead. |
| File shredding | Per-file secure erase isn't dependable on APFS and SSDs; FileVault is the real protection, and Raker says so. |
| Removing languages or CPU architectures from app bundles | Modifying signed bundles breaks code signatures and trips app-protection checks, for small gains. |
| Email inbox cleanup, browser tab management | Not local storage, and both need account access. |
| Windows or Linux versions | Mac only. The rule format stays language-neutral in case that ever changes. |
| A Mac App Store edition, for now | The App Sandbox can't support whole-disk and app cleanup. §2.6 keeps the option open. |

### 2.4 Language: Swift only, with Go reserved (D1)

| Need | Swift | Go |
|---|---|---|
| Native UI (SwiftUI, AppKit, Metal) | First-class | None; the UI would be Swift anyway |
| Apple frameworks: ServiceManagement, Security, Launch Services, Spotlight, Vision, Quick Look, FSEvents | Direct | Through cgo or Objective-C bridges |
| Fastest directory enumeration (`getattrlistbulk`) | Direct, through the Darwin module | Raw syscalls; the standard library walks with `readdir` plus one `stat` per file |
| Parallelism | Structured concurrency plus dedicated threads | Goroutines |
| Signing, notarization, universal binaries | One toolchain | A second toolchain and signing path |
| Contributors for Mac desktop work | Large pool | Small pool |
| Cross-platform reuse | Limited | Strong |
| Server software | Possible | Excellent |

**Decision.** Everything that ships in the app is Swift: UI, engines, privileged helper, CLI and rule tooling. A second language would add an IPC boundary, a duplicated domain model and a second build and signing pipeline without making anything faster. The expensive work is filesystem metadata I/O, and Swift reaches it through the same syscalls Go would.

**Where Go fits.** If Raker ever needs a backend, for example a rule-pack registry or an opt-in endpoint for "this finding was wrong" reports, that service would be written in Go and would consume the same JSON Schema the app uses. Releases R1–R4 don't need a backend: app updates and rule packs are static files on GitHub.

> Prior art: Mole, a popular open-source cleaner CLI, is written in Shell with Go for its concurrent disk analyzer. Raker gets the same concurrency in Swift, plus `getattrlistbulk`, which returns names, sizes and identifiers for a whole batch of directory entries in one call.

### 2.5 Minimum macOS 15 (D3)

Policy: support every macOS version Apple still ships security updates for when a major Raker version is released. In late 2026 that means macOS 27, 26 and 15.

- **What macOS 15 provides:** Observation (`@Observable`), the Synchronization module (`Mutex`, `Atomic`), Vision's Swift API (feature prints, aesthetics scores, face-capture quality), current SwiftUI APIs, and Swift Charts sector marks.
- **Who it includes:** Apple silicon Macs plus the 2018–2020 Intel Macs that run Sequoia, a large group of owners with small SSDs.
- **Newer APIs behind availability checks:** Liquid Glass (`glassEffect`, `GlassEffectContainer`, macOS 26) with material fallbacks, and Swift XPC peer requirements (`XPCPeerRequirement`, macOS 26). Until the minimum reaches 26, the helper uses `NSXPCConnection` code-signing requirements (macOS 13+).
- **Intel:** a universal binary for as long as macOS 15 and 26 Intel Macs are supported.

### 2.6 Distribution: Developer ID, outside the Mac App Store (D4)

`features.md` asks for this decision before committing to whole-disk cleanup.

- Whole-volume scanning, removing other apps, and root-level maintenance can't run inside the App Sandbox, which the Mac App Store requires. Raker ships signed with **Developer ID** and **notarized**.
- Notarization is effectively mandatory. macOS 15 removed the Control-click bypass for unsigned apps, Apple requires apps that contain `SMAppService` launch daemons to be notarized, and Homebrew requires casks to pass its Gatekeeper checks.
- An **Apple Developer Program** membership is required before the first public build.
- **Edition-agnostic core.** Every feature declares the access it needs (`AccessRequirement`), and an `AccessBroker` decides how to obtain it. Today that means macOS privacy permissions and the helper. Because the first release's scope (Downloads, user-selected folders, duplicates, Trash) also works with sandbox-style security-scoped bookmarks, a sandboxed App Store "Lite" edition could later be built from the same core.

### 2.7 Constraints

- Platform protections that shape the design: privacy permissions (TCC), System Integrity Protection, the sealed system volume, app bundle protection, Gatekeeper and notarization, and macOS 27.3's Full Disk Access changes (§9).
- A small open-source team: few dependencies, conventional technology, strong automated tests, written decisions.

### 2.8 Quality attributes, in priority order

When goals conflict, the higher one wins: **1. Safety · 2. Honesty · 3. Experience quality · 4. Performance · 5. Maintainability · 6. Extensibility.**

---

## 3. System overview

### 3.1 Context and processes

```mermaid
flowchart LR
    user(("User"))
    subgraph mac["The user's Mac"]
        app["Raker.app<br/>window, menu bar, background jobs<br/>runs as the user"]
        helper["RakerHelper<br/>launchd daemon, root<br/>optional, on demand"]
        cli["raker CLI<br/>runs in a terminal"]
        subgraph os["macOS"]
            vol[("APFS volumes")]
            tcc["Privacy permissions (TCC)"]
            ls["Launch Services"]
            md["Spotlight"]
            fse["FSEvents"]
            bg["Login items and background tasks"]
        end
    end
    subgraph net["Network: every endpoint optional"]
        feed["Raker updates<br/>Sparkle appcast on GitHub"]
        packs["Rule packs<br/>GitHub Pages"]
        appinfo["Third-party app versions<br/>Sparkle feeds, App Store lookup, Homebrew API"]
    end
    user --> app
    user --> cli
    app -- "XPC, code-signing checked" --> helper
    app --> vol
    helper --> vol
    cli --> vol
    app --> tcc
    app --> ls
    app --> md
    app --> fse
    app --> bg
    app -. "HTTPS" .-> feed
    app -. "HTTPS" .-> packs
    app -. "HTTPS, opt-in" .-> appinfo
```

| Process | Runs as | Lifetime | Does | Why it's separate |
|---|---|---|---|---|
| `Raker.app` | the user | while a window is open; optionally from login in menu-bar mode | UI, scans, user-domain cleanup, scheduling, menu-bar monitor, Trash watcher | — |
| `RakerHelper` | root | started by launchd when the app sends an XPC message; exits after 60 s idle | a short allow-list of privileged operations (§9.4) | privilege separation. **Not built:** `raker root` does these jobs, as root only for one command (§9.4) |
| `raker` | the user, or root through `sudo` | one command | scripting and automation on the same engines | headless use |
| Widgets (later) | sandboxed extension | managed by the system | desktop and Notification Center widgets | WidgetKit requires an extension |

**One GUI process, not a separate menu-bar agent (D6).** macOS attributes privacy permissions to an app's code identity. Keeping the window, menu-bar extra, scheduler and Trash watcher in one process means one Full Disk Access decision covers all of them, whereas a separate login-item app would need its own grants. When the last window closes, Raker saves what it needs, drops scan data, switches to the accessory activation policy (no Dock icon) and keeps only the menu-bar extra alive. Launch at login uses `SMAppService.mainApp`; spike S5 confirms starting directly in menu-bar mode.

### 3.2 Bundle layout

```text
Raker.app/Contents/
├── Info.plist
├── MacOS/
│   ├── Raker                       GUI app
│   └── RakerHelper                 privileged helper (BundleProgram of the daemon plist)
├── Helpers/
│   └── raker                       CLI; Homebrew or a Settings button links it into PATH
├── Library/LaunchDaemons/
│   └── app.raker.helper.plist      registered with SMAppService.daemon(plistName:)
├── Frameworks/
│   └── Sparkle.framework
├── PlugIns/                        later: widget extension
└── Resources/
    ├── Rules/base.rakerpack        signed baseline rule pack; works offline
    └── Assets.car, string catalogs, …
```

`app.raker` stands in for the bundle identifier prefix until the owner picks one (§21).

---

## 4. Code structure

### 4.1 Layers

```text
┌────────────────────────────────────────────────────────────────────────────────┐
│ Shells    Raker.app · raker CLI · RakerHelper                composition roots │
├────────────────────────────────────────────────────────────────────────────────┤
│ Features  Overview, Explore, Duplicates, Apps, …               SwiftUI screens │
│ UI kits   DesignSystem · VisualizationKit · ReviewKit                shared UI │
├────────────────────────────────────────────────────────────────────────────────┤
│ Engines   Scan, Index, Rules, Duplicates, Apps, Clean, …   domain logic, no UI │
├────────────────────────────────────────────────────────────────────────────────┤
│ Domain    RakerModel · SafetyPolicy                     pure types, invariants │
├────────────────────────────────────────────────────────────────────────────────┤
│ Platform  FileSystemKit · SystemKit · PrivilegedClient    only code calling OS │
└────────────────────────────────────────────────────────────────────────────────┘
```

1. Dependencies point downward only. Engines never import SwiftUI or AppKit.
2. Only platform modules call OS APIs. Engines receive them through protocols, so tests can use fakes and temporary folders.
3. `SafetyPolicy` has no dependencies and is linked into both `CleanEngine` and `RakerHelper`, so the app and the helper enforce identical rules independently.
4. Features depend on engine protocols injected by the shell, never on other features. Shared UI lives in the UI kits.
5. Engine APIs are `async`, cancellable, and report progress as values, never by calling back into UI code.
6. A module is created when its first feature lands; M0 starts with the subset R1 needs.

### 4.2 Module catalog

| Module | Layer | Responsibility | First needed |
|---|---|---|---|
| `RakerFoundation` | base | byte counts and formatting, path normalization, logging categories, async utilities, feature flags | M0 |
| `RakerModel` | domain | findings, plans, destinations, receipts, journal entries, access requirements, categories | M0 |
| `SafetyPolicy` | domain | deny-list, allowed roots, canonical path comparison, user exclusions and locked originals | M0 |
| `FileSystemKit` | platform | `getattrlistbulk` walker, volume information, clone-aware sizing, safe removal, every Trash and putting items back from it, FSEvents, cloud-file detection, a runner for command-line tools (absolute paths and argument lists only, never a shell, with a time limit) | M0 |
| `SystemKit` | platform | Launch Services, Spotlight, code signatures, Mach-O, process runner, `launchctl`, `pluginkit`, package receipts, access probes, system statistics | M0 |
| `HelperProtocol` | platform | XPC interface, Codable messages, operation risk tiers | R3 |
| `PrivilegedClient` | platform | `SMAppService` lifecycle, XPC connection, version handshake | R3 |
| `HelperService` | platform (root) | helper implementation, independent validation, authorization checks | R3 |
| `RuleEngine` | engine | rule schema, pack loading and Ed25519 verification, pattern matching, handler registry | M0 |
| `ScanEngine` | engine | scan sessions, traversal consumers, skipped-location reporting | M0 |
| `SpaceIndex` | engine | compact size tree, snapshots, diffs ("What grew?"), incremental refresh | R1 |
| `DuplicateEngine` | engine | exact duplicates, which-copy-stays strategies, folder comparison | M0 |
| `MediaSimilarity` | engine | similar and low-quality photos (Vision) | R4 |
| `AppCatalog` | engine | app inventory, associated files, leftovers, reset, update checks, Trash-watcher logic | R2 |
| `SystemInsights` | engine | System Data explainer, snapshots, device backups, Mail and Messages, background items, extensions | R2 |
| `BrowserAdapters` | engine | per-browser profiles and data categories | R4 |
| `CleanEngine` | engine | plan validation, execution, receipts, journal, restore, emptying the Trash | M0 |
| `Maintenance` | engine | typed maintenance and developer actions (DNS flush, `simctl`, `brew cleanup`, …) | R4 |
| `Persistence` | engine | GRDB database, migrations, repositories | M0 |
| `Scheduler` | engine | background jobs aware of power and thermal state | R2 |
| `DesignSystem` | presentation | tokens, typography, motion, components, glass with fallbacks | M0 |
| `VisualizationKit` | presentation | layouts (ring, sunburst, treemap, timeline) and Canvas or Metal renderers | R1 |
| `ReviewKit` | presentation | shared review list, inspector, Quick Look, the Tray | R1 |
| `Feature…` | presentation | one module per area: Overview, Explore, Duplicates, Clean, Apps, System, History, MenuBar, Onboarding, Settings, CommandPalette; for now one file per sidebar area in `AppShell/Areas/` (§4.5) | R1 onward |
| `AppShell` | shell | composition root, dependency wiring, routing, scenes, menus, Sparkle, App Intents | M0 |
| `RakerCLI` | shell | the `raker` executable (swift-argument-parser) | M0 as a developer harness |
| `RuleTool` | tooling | `raker-rules`: compile, lint, test, sign, import Homebrew data | R1 |

### 4.3 Module dependencies

```mermaid
flowchart TB
    subgraph shells["Shells"]
        AppShell
        RakerCLI
        HelperMain["RakerHelper"]
    end
    subgraph ui["Presentation"]
        Features["Feature modules"]
        ReviewKit
        VisualizationKit
        DesignSystem
    end
    subgraph engines["Engines"]
        ScanEngine
        SpaceIndex
        RuleEngine
        DuplicateEngine
        AppCatalog
        SystemInsights
        CleanEngine
        Maintenance
        Persistence
        Scheduler
    end
    subgraph domain["Domain"]
        RakerModel
        SafetyPolicy
    end
    subgraph platform["Platform"]
        FileSystemKit
        SystemKit
        PrivilegedClient
        HelperProtocol
        HelperService
    end
    AppShell --> Features
    AppShell --> engines
    RakerCLI --> engines
    HelperMain --> HelperService
    Features --> ReviewKit
    ReviewKit --> VisualizationKit
    VisualizationKit --> DesignSystem
    Features --> RakerModel
    engines --> domain
    engines --> platform
    CleanEngine --> PrivilegedClient
    PrivilegedClient --> HelperProtocol
    HelperService --> HelperProtocol
    HelperService --> SafetyPolicy
    HelperService --> FileSystemKit
```

### 4.4 Repository layout

```text
raker/
├── README.md, LICENSE, NOTICE, CONTRIBUTING.md, SECURITY.md, CODE_OF_CONDUCT.md
├── docs/
│   ├── features.md                 capability research and release scope
│   ├── architecture.md             this document
│   └── adr/                        one file per architecture decision
├── App/
│   ├── Raker.xcodeproj             thin: app, helper and (later) widget targets
│   ├── Raker/                      @main, Info.plist, entitlements, assets, app icon
│   ├── RakerHelper/                main.swift, launchd plist
│   └── Config/                     .xcconfig files for signing and versions
├── Packages/RakerKit/
│   ├── Package.swift
│   ├── Sources/<Module>/
│   └── Tests/<Module>Tests/
├── Packages/Vendor/                GRDB.swift and swift-argument-parser, kept in the repository
├── Rules/
│   ├── schema/rule.schema.json     language-neutral contract
│   ├── packs/<category>/*.yaml     human-written rules
│   ├── fixtures/<rule-id>/         fixture trees and expected matches
│   └── i18n/
├── Design/                         tokens, icon sources, screen specs
├── Scripts/                        build, install and test helpers
└── Makefile                        make app, make install, make test, make check
```

Xcode's synchronized folders (Xcode 16 and later) keep `project.pbxproj` changes rare, so no project generator such as Tuist or XcodeGen is needed. The package builds and tests with plain `swift build` and `swift test`, so engines can be worked on without opening Xcode.

### 4.5 Sidebar areas in code

`Package.swift` doesn't change, so the feature modules of §4.2 are files for now: each group of the sidebar has a file in `Packages/RakerKit/Sources/AppShell/Areas/`, and each area's commands have one in `RakerCLI/Areas/`. A new screen, list, Tray source, kind of evidence or command goes in its area's files, so work on two areas at once never edits the same file.

| File | Holds |
|---|---|
| `AppShell/Areas/SidebarArea.swift` | what every area uses: `AppModel.Section`, `SidebarArea`, `SectionScreen`, `CleanedItems`, and `Sidebar`, which lists the areas top to bottom |
| `AppShell/Areas/OverviewArea.swift` | the Overview. Its scan stays in `AppModel`, because the other areas read it |
| `AppShell/Areas/ExploreArea.swift` | Largest Items and Space Lens (`SpaceLensModel`: the layout, the treemap and the safety colors), Downloads & Installers, Large & Old, Screenshots & Media (`ScreenshotsModel`, in `ScreenshotsView.swift`), Duplicates, and Explore's menu items |
| `AppShell/Areas/CleanArea.swift` | Caches & Temporary Files; Trash: every Trash, emptying one after asking, and putting a cleanup's items back from the Trash, from its receipt or History (`TrashModel`, `PutBackModel`); Empty Trash… in Raker's menu; and Device Backups (`DeviceBackupsModel`, in `DeviceBackupsView.swift`) |
| `AppShell/Areas/AppsArea.swift` | Applications and Leftovers, and what removing apps needs besides (`AppRemovalModel`): Homebrew's casks, quitting an app first, why macOS refused removing one, the app's package receipts, and the Trash watcher; and Startup Items (`StartupItemsModel`, in `StartupItemsView.swift`) |
| `AppShell/Areas/SystemArea.swift` | System Data (`SystemDataModel`) and Snapshots (`LocalSnapshotsModel`), each in `SystemDataView.swift`, and the Monitor; `RootCommandRunning`, through which System Data's measuring and Put Back run a `raker root` command after macOS's administrator prompt |
| `AppShell/Areas/HistoryArea.swift` | What Grew and Receipts, with each receipt's grow-back, and the scheduler (`Scheduler`): reminders, scheduled scans and growth alerts, started at launch |
| `RakerCLI/Areas/<Area>Area.swift` | the area's commands, as a group; `raker --help` lists them under Explore, Clean, Apps, System and History |

An area's file declares:

- **Its sections and their screens.** Each section is a static `AppModel.Section` with a `SectionScreen`: the title, symbol and color; the screen; the inspector beside it (the item inspector unless it names another, as Largest Items does); whether items can be staged there, which shows the Tray even while it's empty; the item in focus that the inspector and the Item menu act on; and what staging that item does. The sidebar, the window, the Tray and the Item menu read these, so `RakerScenes.swift` doesn't list sections.
- **Its Tray sources.** `TrayItem.Source` is a stored name rather than a closed list. The first seven are declared in `RakerModel`; an area that adds a list declares its source, with the name Tray rows show.
- **Its evidence lines.** `Evidence.custom(kind:values:)` carries evidence of a kind added later, such as a Homebrew cask that lists a file. The area that adds the kind says what the inspector shows for it; a kind no area knows is left out.
- **Its feature models.** What its screens do, as `AppModel` extensions in its file. A screen added later keeps its state in a model of its own, made the first time it's needed through `AppModel.featureModel(_:)`, as the Monitor's readings and saved scans are. Today's screens keep their stored state in `AppModel.swift`, under their area's name, because Swift keeps stored properties in the class.
- **Its part in what happens across the app**, through hooks that do nothing unless the area says otherwise: at launch; when a full Overview scan finishes (Large & Old lists from it, and What Grew saves it, §6.4); after a cleanup (lists drop what it removed, and Caches looks again); when exclusions or locked originals change; when a row is dropped on the Tray; and when the last window closes (What Grew lets go of its comparison).

What stays shared: `AppModel.swift` (the Overview's scan, the Tray and cleaning, the person's rules, access, the first run, the inspector's plumbing and the stored state above), `RakerScenes.swift`, `TrayView.swift`, `InspectorView.swift`, `SettingsView.swift`, and `RakerCommand.swift`, which only combines the areas' command groups. `SidebarTests` and `SidebarAreaTests` check that each section and Tray source is declared once and that the screens keep their names, and that what the areas do after a cleanup leaves only what it removed out of their lists.

---

## 5. Core domain: the cleanup pipeline

### 5.1 One pipeline for every feature

```mermaid
flowchart LR
    A["Scope<br/>folder, volume, app"] --> B["Scan<br/>walk, rules, catalogs"]
    B --> C["Findings<br/>evidence and safety level"]
    C --> D["Review<br/>select, stage in the Tray"]
    D --> E["CleanupPlan<br/>validated, immutable"]
    E --> F["Execute<br/>Trash, delete, move, actions"]
    F --> G["Receipt<br/>moved, skipped, failed, observed space"]
    G --> H["Journal<br/>history and restore"]
```

Large files, Downloads, duplicates, app leftovers, caches and developer data are all producers of `Finding`s. They share one review surface (`features.md`: "the same review screen serves large files, old installers, and duplicate groups"), one validator and one executor. A new feature never adds a new way to delete files.

### 5.2 Core types (sketch)

```swift
public enum SafetyLevel: Int, Codable, Sendable, Comparable {
    case regenerable   // caches, logs, build output: the owning app recreates it
    case review        // personal data or a judgment call: never preselected
    case expert        // system-level or lossy: hidden unless Expert mode is on
}

public struct Finding: Identifiable, Codable, Sendable {
    public let id: FindingID
    public let subject: Subject              // .file(FileRef), .duplicateSet(SetID), .app(AppRef), .action(ActionRef)
    public let category: CategoryID          // "downloads.installers", "dev.xcode.derivedData", …
    public let safety: SafetyLevel
    public let size: SizeEstimate
    public let evidence: [Evidence]          // rule, age, download source, matched bundle ID, …
    public let explanation: LocalizedText    // what it is and what happens if it's removed
    public let constraints: [Constraint]     // .requiresQuit(app), .requiresHelper, .synced(provider), .notRestorable
    public let preselected: Bool             // true only for .regenerable items from trusted rules
}

public struct FileRef: Codable, Sendable, Hashable {
    public let path: FilePath
    public let identity: FileIdentity        // device, inode, size and mtime captured during the scan
    public let scope: RemovalScope           // .item, or .contents(ContentFilter) to empty a folder but keep it
}

public struct SizeEstimate: Codable, Sendable {
    public let logical: UInt64               // the size Finder shows
    public let allocated: UInt64             // blocks on disk; smaller for sparse and compressed files
    public let reclaimable: UInt64?          // freed immediately on deletion; nil when unknown
}

public enum Destination: Codable, Sendable {
    case trash                               // the default for everything
    case delete                              // rule-marked regenerable data, only with the setting on
    case move(to: FilePath)                  // for example, setting duplicates aside in a folder
    case removeDownload                      // iCloud Drive: keep the cloud copy, free the local one
    case action(ActionID)                    // typed maintenance or developer action
}

public struct CleanupPlan: Codable, Sendable {
    public let id: PlanID
    public let items: [PlanItem]             // finding plus destination
    public let spaceBefore: VolumeSpace      // measured when the plan is created
}
```

### 5.3 Honest space accounting

`features.md` asks Raker to report "the size of selected files, the amount moved to Trash, and the observed change in available space separately". APFS makes naive sums wrong, so the model tracks each effect explicitly.

The key primitive is APFS **private size** (`ATTR_CMNEXT_PRIVATESIZE`, read through `getattrlistbulk`): the bytes "not trapped inside a clone or snapshot, and which would be freed immediately if the file were deleted". Summed over a selection, it's the honest reclaimable estimate.

| Effect | What goes wrong naively | How Raker handles it |
|---|---|---|
| APFS clones share blocks | Deleting one copy frees little or nothing | Private size, plus `ATTR_CMNEXT_CLONE_REFCNT` and `URLResourceKey.fileContentIdentifierKey` / `mayShareFileContentKey` to label duplicate sets as "already space-efficient" |
| Hard links | The same data appears under several paths | Each (device, inode) pair counts once |
| Sparse and compressed files | Logical size far above disk use (VM disks, `Docker.raw`) | Allocated size is the primary number |
| Local Time Machine snapshots | Removed data stays referenced until snapshots expire | Private size excludes snapshot-trapped bytes; the receipt explains the gap; System Data lists snapshots |
| Purgeable space | macOS already counts it as available | Free space and "available including purgeable" (`volumeAvailableCapacityForImportantUsage`) shown separately |
| Trash | Moving to Trash frees nothing until it's emptied | The receipt separates "moved to Trash" from "freed" and offers to empty the Trash, then keeps the free space read right after emptying as its second reading |
| Dataless cloud files | Large in the cloud, almost nothing on disk | Allocated size, plus separate synced-file handling (§8.5) |
| Other disk activity | Apps write while Raker cleans | The change is labeled "observed" and measured before and after, with a short settling period |

### 5.4 From scan to receipt

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant M as Feature model
    participant S as ScanEngine
    participant C as CleanEngine
    participant H as RakerHelper
    participant J as Journal
    U->>M: Scan Downloads
    M->>S: scan(scope)
    S-->>M: Progress and findings, streamed and throttled
    U->>M: Review, stage items in the Tray
    U->>M: Clean
    M->>C: validate(plan)
    C-->>M: Apps to quit, admin needed, warnings
    U->>M: Confirm
    M->>C: execute(plan)
    C->>C: Re-check each item's identity
    C->>C: Trash or delete user-domain items
    C->>H: remove(batch, authorization)
    H->>H: Re-validate with SafetyPolicy
    H-->>C: Per-item results
    C->>J: Record entries
    C-->>M: Receipt with moved, skipped, failed and observed space
```

---

## 6. Scanning and indexing

### 6.1 BulkWalker

- **One syscall per batch.** `getattrlistbulk(2)` on a directory descriptor returns many entries at once, each with name, type, inode, flags, logical and allocated size, dates, link count and mount status. With `FSOPT_ATTR_CMN_EXTENDED` it can also return APFS private size and clone counts (spike S6 confirms support on each volume type). That avoids the per-file `stat` calls and object allocations of `FileManager` enumeration and `readdir`-based walkers.
- **Descriptor-relative and symlink-safe.** Directories are opened with `openat(…, O_DIRECTORY | O_NOFOLLOW)`. The walker never follows symlinks, isn't limited by path length, and doesn't cross mount points unless the scope includes them (`ATTR_DIR_MOUNTSTATUS`).
- **Dedicated threads.** A pool of worker threads (the performance-core count by default, fewer for rotational and network volumes) takes directories from a work-stealing queue. Blocking syscalls never run on Swift's cooperative thread pool, so UI tasks are never starved.
- **Sizes bubble up while scanning.** Each directory tracks its pending children; when the count reaches zero, its totals propagate to the parent. Folder sizes appear progressively.
- **Cancellable at any time.** Workers check a flag per batch. Partial results stay valid and are labeled partial.
- **Named gaps.** Every unreadable location becomes a `SkippedLocation` with a reason (privacy area, root-only, SIP-protected, I/O error) and the fix, so Raker can "name any skipped locations" as `features.md` requires. **Built so far** (`FileSystemKit/WalkSupport.swift`, `UnreadableFolder`): a folder whose permissions keep the person out (`EACCES`) is root-only, and the fix is measuring it as an administrator, with a `sudo du` command the list copies for Terminal; one macOS refused (`EPERM`) in the home folder or on another disk is privacy-protected, named by its area, and Full Disk Access or the area's Files & Folders switch opens it; and one macOS refused anywhere else, or sealed off even from looking at it, or flagged as needing an entitlement (`UF_DATAVAULT`, `SF_RESTRICTED`), is protected by System Integrity Protection, which no app may read and nothing needs to. A SIP-protected or root-only location never counts against Full Disk Access in the Access Center. The Overview's Skipped card lists them grouped that way, the ones the person can open first, and the command line names each the same way in every scan's summary (`Output.describe`). Rule scans name a SIP-protected folder they were refused too, and list each location with its gap's name.
- **Never reads contents.** The walk touches metadata only, so it can't trigger downloads of iCloud or File Provider files that aren't on the Mac (`SF_DATALESS`).
- **Packages as items.** Bundles such as `.app` and `.photoslibrary` are measured completely but shown as one item unless the user expands them (`features.md`: "treat an app package as a single item").
- **Volume-aware.** On the startup disk the walker covers the Data volume once (firmlinks would otherwise double-count `/Users` and other folders), reports the sealed system volume as a single "macOS" entry, and skips other mounts unless they're selected. **Built so far** (`FileSystemKit/StartupDisk.swift`, `SpaceIndex/TreeBuilder.swift`): the scope picker's Macintosh HD walks the Data volume from its mount point, /System/Volumes/Data, and lays its top level out as the root shows it. A folder the root shows through a firmlink, the same folder by device and file ID at both paths, is below the root (/Users, /Applications, /Library, /private…), once; the Data volume's other folders stay at their own path below System/Volumes/Data, among them its System and usr, which only hold what firmlinks show further down. The sealed system volume is one item, “macOS”, at /System, and each other volume of the disk's APFS container (Preboot, VM, Update, and Recovery, which is mounted in /Volumes) is one item at its mount point, each sized from `getattrlist`'s `ATTR_VOL_SPACEUSED` as `df` shows it, never read. They're items of kind other that no list of files takes and the safety policy never lets anyone choose. Every path in the tree is one that exists, so Reveal, Quick Look and “what is this?” work as anywhere else. The Overview compares the scan's total with the used space Finder shows (the disk's size less what's available, purgeable space counting as available): on the owner's Mac, with Full Disk Access, 120.87 GB against 119.73 GB, 101 %, in about 6 s for 829,000 items. `raker du --disk` does the same in Terminal.

### 6.2 One walk, many consumers

The walker feeds batches to registered consumers on its worker threads. Each consumer keeps per-thread state and merges at the end.

| Consumer | Produces | Used by |
|---|---|---|
| `TreeBuilder` | compact size tree | Largest items, Space Lens, What grew |
| `LargestItems` | top-N files per kind | Large and old files |
| `DownloadsClassifier` | installers, archives, disk images, media, screenshots | Downloads and installers |
| `DuplicateCandidates` | files grouped by size | Duplicates |
| `ProjectArtifacts` | `node_modules`, `DerivedData`, `.build`, `target`, `.venv` in inactive projects | Developer storage |
| `RuleMatcher` | rule matches inside the walked scope | Caches and logs |

Rule-based cleanup (caches, logs, developer caches) doesn't walk the disk. It evaluates only rule roots such as `~/Library/Caches/*`, so it finishes in seconds.

### 6.3 Metadata that makes files recognizable

Recognition is the heart of the first release, so findings carry context beyond name and size:

- **Where a download came from:** the `com.apple.metadata:kMDItemWhereFroms` and `com.apple.quarantine` extended attributes, read directly ("from docker.com, via Safari").
- **When it was last opened:** Spotlight's `kMDItemLastUsedDate`, falling back to file dates when Spotlight has nothing.
- **Screenshots:** Spotlight's `kMDItemIsScreenCapture` and the screenshot-location setting. **Built** (`ScanEngine/ScreenshotFinder.swift`): the folder comes from com.apple.screencapture's `location` setting, else the Desktop, and a file counts only when it carries the `com.apple.metadata:kMDItemIsScreenCapture` attribute macOS gives every screen capture it saves, read from the file itself, so a name proves nothing and the list is right with Spotlight off.
- **"App already installed"** for installers: disk-image, package and archive names matched against the app catalog by name and version.
- **Thumbnails and icons:** Quick Look thumbnails and real app icons in every list.

Spotlight results are hints. Each one is confirmed on disk before display, and every feature still works when Spotlight indexing is off.

### 6.4 Snapshots and "What grew?"

- A finished scan of a scope can be saved as a snapshot: the folder and every file and folder of at least a threshold (10 MB of allocated space by default), with sizes, item counts, modification dates, when the scan finished, the volume UUID and the locations it couldn't read. Each is tens of kilobytes to a few megabytes, compressed with Apple's Compression framework. One snapshot holds at most 64 MB before compression; when a scan's items don't fit, the threshold goes up until they do, and the snapshot records both thresholds. [`saved-scans.md`](saved-scans.md) has the details.
- **Built so far:** saving, listing, reading, comparing and removing snapshots, from the `raker snapshots` command and the app's What Grew screen (§11.9), with retention, totals per category, and a timeline with cleanups and sudden growth marked and a sparkline per listed folder. Capture and the totals per category live in `ScanEngine`, storage and retention in `Persistence`, and comparison in `SpaceIndex`. Each full scan from the Overview is saved too, unless that's turned off in Settings › Saved Scans. Not yet: the FSEvents event ID.
- **Diff:** comparing two snapshots by path ranks the folders that grew or shrank most, lists new large items, and totals the change per category. An item missing from one sparse snapshot may have fallen below the threshold, moved or become unreadable, so a diff keeps that uncertainty: an item one snapshot lacks gets the least change it can have had, and only when it's at least that snapshot's threshold, and items next to an unreadable location get none. It pairs items in one pass over both sorted lists and checks each against the unreadable locations in a few lookups, so large snapshots with many such locations stay fast.
- **Incremental refresh:** FSEvents, replayed from the stored event ID, names the directories that changed, and only those are rescanned. If FSEvents reports lost history (`MustScanSubDirs` or dropped events), Raker does a full scan.
- **Retention:** every snapshot from the last day, then daily snapshots for 30 days and weekly snapshots for 6 months, and always the newest snapshot of each folder. The three periods are set in What Grew and kept in the database, so the app and `raker snapshots capture` apply the same ones; periods that would remove snapshots ask first. Snapshots are thinned per folder, volume and setting, after each save and when the store opens. One or all can also be removed by hand (What Grew, or `raker snapshots remove`, one or `--all`).

### 6.5 Performance budgets

The baseline machine is an M1 MacBook Air with an internal SSD, the oldest Apple silicon. `Scripts/benchmark.py --enforce`, run by hand on the Mac, checks these budgets on synthetic trees.

| Scenario | Budget |
|---|---|
| Launch to interactive window | < 1 s |
| Scan Downloads (10,000 items) | < 1 s |
| Rule-based cache scan | < 5 s typical |
| Home folder with 1 million entries, warm cache | < 10 s |
| The same, cold cache | < 40 s |
| Memory for a 1-million-entry tree | < 150 MB |
| UI while scanning | 120 Hz on ProMotion displays, no main-thread stall over 8 ms |
| Menu-bar mode, idle | < 0.5 % CPU on average, < 60 MB of memory |

---

## 7. Knowledge base: rule packs

### 7.1 Why knowledge is data

Hundreds of apps and tools keep their own caches, logs and leftovers, and the details change faster than app releases. Raker keeps that knowledge in reviewed YAML files, compiles them into a signed pack, verifies the signature before use, and can update packs without an app release.

### 7.2 Examples

```yaml
# Rules/packs/browsers/google-chrome.yaml
schema: 1
id: browser.chrome
app: { name: Google Chrome, bundleIds: [com.google.Chrome] }
verified: { macOS: ["15.7", "26.4", "27.2"] }
items:
  - id: browser.chrome.cache
    title: Cache
    explanation: >
      Copies of pages and images Chrome keeps to load sites faster.
      Chrome downloads them again when needed.
    category: caches.browsers
    safety: regenerable
    whileRunning: skip               # skip | requireQuit | allow
    targets:
      - path: "~/Library/Caches/Google/Chrome/*/Cache"
        remove: contents             # contents | item
      - path: "~/Library/Caches/Google/Chrome/*/Code Cache"
        remove: contents
```

```yaml
# Rules/packs/developer/xcode.yaml (excerpt)
  - id: dev.xcode.derivedData
    title: Xcode build data (DerivedData)
    explanation: Intermediate build products. Xcode recreates them; the next build takes longer.
    category: developer.xcode
    safety: regenerable
    whileRunning: requireQuit
    processes: [com.apple.dt.Xcode]
    targets:
      - path: "~/Library/Developer/Xcode/DerivedData/*"
        remove: item
        olderThan: 14d
  - id: dev.xcode.simulators.unavailable
    title: Simulators for runtimes that are no longer installed
    category: developer.xcode
    safety: regenerable
    action: { handler: simctl.deleteUnavailable }   # built-in Swift handler; rules can't run commands
    requires: { tool: xcrun }
```

### 7.3 Semantics

- **Variables:** `~` (the current user's home, injected so tests can use a fake home), `$DARWIN_USER_CACHE_DIR` and `$DARWIN_USER_TEMP_DIR` (from `confstr`), `$DARWIN_USER_ROOT` (the per-user folder under /private/var/folders that holds the 0, C, T and X folders; `$DARWIN_USER_DIR` is only its 0 folder), and `$APP(bundle-id)` (where an app is installed).
- **Patterns:** `*`, `**`, `?` and `{a,b}`. Matching follows the volume: case- and Unicode-normalization-insensitive on the default case-insensitive APFS format.
- **Filters:** `olderThan`, `largerThan`, `kind`, `exclude`.
- **Conditions:** `ifInstalled` and `ifNotInstalled` (bundle IDs), `requires.tool` (resolved from known absolute paths, never from `PATH`), a macOS version range, and CPU architecture.
- **Safety:** `regenerable` may be preselected, `review` never is, and `expert` stays hidden unless Expert mode is on.
- **Actions:** removal with a destination, or a built-in handler referenced by ID with typed parameters. **Rule packs can't contain shell commands or define new handlers.**
- **Confinement:** rules may only target allowed roots (the user Library, per-user cache and temp folders, known tool caches in the home folder, `/Library/Caches`, `/Library/Logs`, and so on). The compiler and the app both enforce `SafetyPolicy`.
- **Kill switch:** a pack can disable any rule by ID, so a misbehaving rule can be switched off without an app release.
- **Data apps manage:** the pack lists it (`managedData`): a location or a library package type, the app that manages it, its bundle IDs and one sentence on why removing it here breaks the app. Validation refuses a rule that could reach a listed location, and each entry has fixtures it must and must not protect (§8.2).

### 7.4 Packaging, signing and updates

- `raker-rules compile` validates every file against `Rules/schema/rule.schema.json` (JSON Schema, which any language can consume), lints it, runs its fixtures, and emits `rules.json` plus string catalogs for translators.
- `raker-rules sign` signs the canonical bytes with Ed25519 (CryptoKit). The manifest carries the pack version (CalVer, for example `2026.11.2`), the minimum app version and the key ID.
- The app embeds two public keys (current and next) so keys can rotate. Packs come from GitHub over HTTPS; the app verifies a pack, then activates it atomically. On any failure it keeps the last good pack, and the signed baseline inside the app always works offline.
- Channels: `stable` and `beta`. The app checks at most once a day, sends nothing beyond a plain HTTPS request, and users can turn checking off.

### 7.5 Contribution workflow

A pull request adds or changes YAML plus fixtures. CI validates the schema, lints (denied or out-of-root paths, missing explanations, unjustified `regenerable`, duplicate IDs) and runs fixture tests in a temporary home folder. A maintainer for that category reviews it (CODEOWNERS). After merge, a protected release workflow signs it and publishes to `beta`, and a maintainer later promotes it to `stable`.

### 7.6 Imported knowledge: Homebrew `zap` data

Homebrew's cask API (`formulae.brew.sh/api/cask.json`) describes thousands of Mac apps: the bundle IDs to quit, the launchd labels and package receipts to remove on uninstall, and curated `zap` lists of support files. `raker-rules import-homebrew` turns these into `apps.homebrew` rules when the pack is built. Homebrew's cask repository is BSD-2-Clause licensed, so attribution goes in `NOTICE`. The uninstaller treats these paths as strong evidence (§10.4). Users don't need Homebrew installed. **Built so far:** for the casks Homebrew installed on the Mac, the uninstaller reads the same data offline from each cask's install receipt in the Caskroom (`AppCatalog/HomebrewCasks.swift`); importing the API's data for apps Homebrew didn't install is still to come.

---

## 8. Cleaning engine and safety

### 8.1 Defense in depth

| # | Layer | Where | What it guarantees |
|---|---|---|---|
| 1 | Rule checks | CI | Rules can't target denied or out-of-root paths, or data apps manage, and each must explain itself. |
| 2 | Finding policy | Scan | Personal files and data apps manage are never preselected, synced files and app data are flagged, and locked originals are excluded. A folder holding something the person excluded or locked, or data an app manages, is never preselected by any list: rule scans find the rest of it around what's kept and leave out a folder holding app data, and the uninstaller and Leftovers list such a folder unchecked. |
| 3 | Human review | UI | Each item shows its path, size, date, reason and destination (`features.md`). |
| 4 | Plan validation | `CleanEngine` | Deny-list, at least one kept copy per duplicate set, running apps, required access; nothing the person excluded or locked, and no folder holding some, each refused with a reason that names it ("it holds “.env”, which you excluded"); data an app manages, and a folder holding some, only with the person's confirmation and while the app isn't running. |
| 5 | Just-in-time re-check | Executor | The person's exclusions and locked originals are read again right before each item, so one added after the item was staged, in the app or with `raker exclude`, even while the cleanup runs, still keeps what it names and every folder holding it; the rules' items are compared where they are on disk, so a rule spelled through a symlink counts too, and a folder is looked through by name for a library package an app manages. What a list noted about an item beyond its identity, its witness (`ItemWitness`), must still hold: a device backup's Status.plist and Info.plist, so Finder hasn't backed up into the folder since, and a launch job's label and program; a witness the cleanup has no check for keeps the item where it is. Each item's device, inode, size and mtime must still match the scan, checked last, after the slower checks; otherwise it's skipped as "changed since scan". |
| 6 | Safe removal primitive | `FileSystemKit` | Descriptor-relative deletion (`openat`/`unlinkat`, `O_NOFOLLOW`): no symlink following, no mount crossing. The item's device and inode are compared once more through its open parent folder right before it's removed, and before a Trash move, which can only take a path. Emptying a Trash removes each item through the Trash folder held open and locked, and stops if the item leaves the Trash meanwhile. |
| 7 | Independent root check | `raker root` | Root operations (`sudo raker root …`, or the app's job through macOS's administrator prompt) re-run `SafetyPolicy` and their fixed allow-lists themselves, with the person's exclusions and locked originals read from their journal, never trusting the app's checks, and check each item on disk again right before acting (§9.4). |
| 8 | Reversibility | Journal | Everything to the Trash by default, original paths journaled, restore while items remain in the Trash: to where they were, under another name or into a chosen folder, never over anything. Permanent deletion only for rule-marked rebuildable items, with the setting on and the count confirmed (§8.4), and when the person empties a Trash, which expires the journal entries of what went (§8.6). |

### 8.2 SafetyPolicy

`SafetyPolicy` lives in code, not in rule packs, and the app and `raker root` share it.

- **Never removable:** `/System`, `/usr` (except `/usr/local`), `/bin`, `/sbin`, `/private/var/db`, the sealed system volume, `~/Library/Keychains`, Photos library internals, the Mail and Messages databases, the iCloud Drive root, home-folder and volume roots, and other users' home folders. The root's folders other than the ones people use (Applications, Library, Users, Volumes, private, opt and `/usr/local`) are macOS's too, by however they're spelled: the Data volume's own, such as `/System/Volumes/Data/MobileSoftwareUpdate`, `mnt` and `sw`, folders macOS links in, such as `/pkg` and `/AppleInternal`, and where other volumes are mounted, such as `/home` or `/nix`. Root owns them, so a cleanup couldn't remove them anyway. The home folder keeps its own rules wherever it is.
- **Selection only:** folders such as `~/Documents` and `~/Desktop` are never rule targets. Their contents can be removed only after the user selects them. Finder's device backups (`~/Library/Application Support/MobileSync/Backup` and everything in it) and the `MobileSync` folder holding them are selection-only too (`Reason.deviceBackups`): a backup may be the only copy of what was on a device.
- **Canonical paths:** resolve `..`, repeated separators and firmlinks, then compare case- and normalization-insensitively. On default APFS, `/SYSTEM` is `/System`.
- **Ownership:** the app removes user-owned items as the user. Root-owned items go only through root operations, each with its fixed allow-list (`SafetyPolicy.rootTarget`, §9.4).
- **User rules:** exclusions and locked originals are part of the policy, so no plan can include them, nor a folder holding one, since removing the folder would remove it too: the policy refuses such a folder (`holdsExcludedItem`, `holdsLockedOriginal`) and says what it holds (`keptItem(inside:)`). Rule scans claim what the person keeps before any rule runs, so a rule finds the rest of a folder holding some, piece by piece, as it does around another rule's claim; the uninstaller and Leftovers list such a folder unchecked; the Tray never takes one from any list and lets one go when the person keeps something inside it later; and the executor reads the rules again before each item (§8.1, L4 and L5).
- **Data apps manage:** an app that keeps its own record of a library breaks when part of it is removed from outside. Everything in an app's sandbox container (`~/Library/Containers/<id>`) and in group containers is the app's data, except `Library/Caches` and `tmp`, the only parts that may count as cache or temporary. The rule pack lists more (§7.3): Trice's library, Gosmos's learning progress, Raker's own history, Photos, Music, TV, iMovie, Final Cut, Logic and Lightroom libraries, and Mail and Messages data. App data is never a rule's target, never preselected, and never a cache or old download; a folder that holds some counts too. A folder's path tells when it holds a listed location, such as Trice's library or Gosmos's `learner.sqlite`; a library package, such as a Photos or Music library moved somewhere else, is found by name inside it: by the scan's tree in Largest Items and Space Lens, by the measuring walk in rule scans, by a walk of each folder the uninstaller and Leftovers list, and by the executor, rule findings included, right before removal (`BulkWalker.firstItem(inside:named:)`). Protection is strongest while the app is installed: once it's removed, Leftovers lists its data as the app's, unchecked, since it may be the biggest thing left behind. Lists show it with "Managed by <App>" and Reveal in <App>, and staging it asks first, saying that removing it here breaks the app's library and that the app is the place to remove it. The executor refuses it without that confirmation and skips it while the app runs. A library package is one item: nothing inside it is removed on its own. Settings › Access lists the built-in entries; people protect more with exclusions and locked originals.
- **Testing:** property-based tests and a canary suite (§16).

### 8.3 Execution

- Plan → validation report (blocking problems, warnings, apps to quit, items needing an administrator) → confirmation sheet → streamed progress → receipt.
- Order of work: quit apps (politely, and force only after asking) → user-domain removals → one batch for an administrator, after one password prompt (`raker root remove`, §9.4) → actions → space measurement.
- Removal runs with bounded parallelism per volume; Trash moves are serialized per volume.
- A failed item never aborts the plan. It's recorded with its reason and a suggested fix. The one exception is the journal: when a result can't be recorded, the cleanup stops before touching anything else (§8.6).

### 8.4 Destinations

| Destination | Used for | Undo |
|---|---|---|
| Trash (`FileManager.trashItem`) | everything by default: personal files, installers, duplicates, apps, and caches, logs and build output too | Restore from History while the item is in the Trash: to where it was, under another name, or into a chosen folder on the same disk |
| Permanent deletion | only items a rule marks as rebuilding themselves (caches, temporary files, logs, build output), and only while Settings › Cleanup's "Delete caches and temporary files permanently instead of moving them to the Trash" is on (it's off by default) or with `raker clean --permanently-delete-rebuildable`. The Tray's review lists them in a section of their own with their count and the space they free at once, and cleaning asks once more, naming the count. Nothing else, a person's own files included: the plan builder never chooses it for them and the executor refuses it | None: receipts and History say "deleted permanently, can't be restored", and restore never offers them |
| Move to folder | setting duplicates aside (`features.md`) | Move back |
| Remove download | iCloud Drive files (`FileManager.evictUbiquitousItem`) | The file downloads again when opened |
| The person's Trash, moved there as root | root-owned items in the system's caches and logs, launch daemons and privileged helper tools (`raker root`, §9.4); they stay root-owned, so emptying them in Finder asks for a password. A forgotten package receipt can't go to a Trash: what it said is recorded instead | `sudo raker root restore`, to where each was, never over anything |

The Trash folder itself is privacy-protected. On the owner's Mac Raker has Full Disk Access, so it lists, empties and restores from the Trash directly (spike S1, how that would work without it, isn't needed for personal use). Without access, listing or emptying a Trash says so and nothing counts as emptied; Finder automation would be the fallback.

### 8.5 Synced files

- **Detection:** location (`~/Library/Mobile Documents`, `~/Library/CloudStorage/…`, iCloud-synced Desktop and Documents), `URLResourceKey.isUbiquitousItemKey`, download status, and the `SF_DATALESS` flag, checked when a finding is made and again just before removal. An item whose status can't be read counts as synced. The default folders of sync clients in the home folder (`~/Dropbox`, `~/Dropbox (Team)`, `~/OneDrive`, `~/OneDrive - Company`, `~/Google Drive`, `~/Box`, `~/Box Sync`, `~/Creative Cloud Files…`) count as synced by location, because their files carry no iCloud metadata. Sync folders elsewhere are found from each client's own records when an item is checked (`FileSystemKit/SyncFolders.swift`): the folders named in Dropbox's `~/.dropbox/info.json`, Syncthing's `config.xml`, Google Drive's `root_preference_sqlite.db` (the folders it syncs from this Mac, read-only) and Box Sync's `SyncRootFolder` preference, each read again when it changes; folders holding Syncthing's `.stfolder` or Dropbox's `.dropbox.cache`; and folders Creative Cloud names "Creative Cloud Files…". OneDrive, Dropbox and Box keep their folders in `~/Library/CloudStorage` and leave a link where the person put them, so the folders on an item's way are resolved before it's checked. An item in such a folder, the folder itself and a folder holding one count as synced. When a client's records are there but can't be read, items outside macOS's temporary folders count as synced too. What's found about a folder is kept for a second, so a long list of files in the same folders stays quick.
- **First release:** synced files are explained, never removed. Deleting a synced file deletes it on every device, so Raker offers "Show in Finder" and points to the provider's own local-storage control instead (`features.md`).
- **Later:** iCloud Drive "Remove Download" through `evictUbiquitousItem`, and deletion from the cloud as a separate, explicitly confirmed action.
- **Hashing safety:** duplicate-hashing threads set the `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES` I/O policy to `OFF`, so an accidental read fails instead of downloading the file.

### 8.6 Journal and restore

Each executed item records the plan, finding, rule or source, original path, destination (Trash location, folder, or deleted), identity, sizes, time and outcome. History groups entries by cleanup, and receipts, History and `raker history` call each removed item "moved to the Trash, can be put back" or "deleted permanently, can't be restored"; restore offers only the first kind. Restore moves items back when the original location is free; otherwise the person gives another name or chooses a folder: the receipt and History ask, one item at a time, starting with the first free name there, and a name that's taken too asks again (`PutBackModel`). An entry expires when Raker empties the Trash that held its item ("emptied from the Trash, can't be restored"); History still finds items that left the Trash some other way. What a root removal moved out of a system folder stays root's in the Trash, and its folder may not let the person in, so Put Back sends such items to `raker root restore` after the person's own, through one administrator password prompt (`PutBackModel`, §9.4), and reads from the journal what it put back. Root puts an item back only where it was, never elsewhere: one whose place is taken stays in the Trash without a prompt, and the receipt says beforehand how many items will ask.

The executor first saves every planned path and destination with an unknown ("interrupted") outcome, then commits each actual result before starting the next item. A missing or unwritable journal prevents removal, and a later journal error stops the rest of the plan. If the process stops between a Trash move and the commit of its result, that outcome stays unknown in History: Raker asks the person to check both locations and never retries it on its own. SQLite and the file system don't share a transaction, so this narrows the gap rather than closing it. History checks in the background whether Trash items are still there: only `ENOENT` marks one gone, because a privacy denial is an access problem, not an emptied Trash. Restore reports what it put back, what was gone, and what it couldn't reach. Each Trash move also records the item's device and inode, so an unrelated file that later takes the same name in the Trash is treated as gone, never put back in its place. Until a cleanup finishes, History and `raker restore` show it as running and offer nothing to put back; it counts as running while the process that started it is alive, matched by process ID and start time, and as interrupted afterwards. Finishing updates only the cleanup's own record, so a restore made meanwhile is never undone.

**Restoring, to where it was or elsewhere.** Restore moves an item out of its Trash folder itself (`PutBack`): it looks the item up in that folder, held open and locked, checks it still has the device and inode the cleanup recorded, and moves it with one `renameatx_np(RENAME_EXCL)`, which fails rather than replace anything, a dangling symlink included. It goes to where it was (its folder made again if it's gone, only on the item's own volume), under another name there, or into a folder the person chose, which must exist and be on the same disk: items are moved back, never copied. With "keep both" (`raker restore --keep-both`), a taken name becomes the first free one, such as "report 2.pdf". The way to the folder is opened without following symlinks; a chosen folder's own path is resolved first, since the person picked it. The journal records where an item went when that wasn't its original path.

**Emptying a Trash.** `TrashLocations` finds the home folder's `.Trash` and each other mounted local, writable volume's `.Trashes/<uid>`, searching a volume's write-only `.Trashes` without reading it; network volumes are left out, because emptying matches items by file ID. A listing reads one Trash through open folders: each item at its top with its device, inode, size and modification time, folders sized whole without following symlinks or leaving the volume, a hard-linked file counted once. `TrashEmptier` then deletes only the items of a listing the person saw. It refuses without a journal, while any cleanup is running in this or another Raker process, while Raker is putting something back from the same Trash (both take an exclusive `flock` on the Trash folder), and when the Trash folder isn't the one listed or has become a symlink. Each item goes only while the entry with its name still has the listed device and inode, and for a file the listed size and modification time, removed through the open Trash folder by `SafeRemover`: symlinks are removed and never followed, nothing on another volume is touched, immutable files are reported and never unlocked, and an item that leaves the Trash meanwhile is left with whatever it still holds. Anything trashed after the listing stays; a folder in the Trash goes with whatever it holds when it's emptied, as with Finder. The emptying is saved before anything is deleted, each cleanup item that goes with it is marked expired as it goes, and a journal error stops it before the next item. Free space on the Trash's volume is read before and after; for the home folder's Trash, the reading after is the second reading on each receipt whose items went, the observed change after emptying that `features.md` asks for.

**Emptying from the app.** Clean › Trash lists every Trash, one per disk, with its size and its largest items, and empties one at a time; the receipt empties the Trash that holds its cleanup's items, as the person would expect "the Trash" to mean there, and says how much of it came from the cleanup; the menu bar empties every Trash, as Finder's Empty Trash does; and Empty Trash… in Raker's menu (⇧⌘⌫) opens Clean › Trash to ask about every Trash. Each way asks first (`TrashModel`): it lists the Trash again and asks "Empty the Trash permanently?", naming how many items and how much space, saying they can't be put back, from Raker or from Finder, naming the disks, and naming a Trash it couldn't read, which stays as it is. That listing is what `TrashEmptier` is given, so only what the question counted can go. Only the question's own destructive button answers yes: closing a dialog just hides it, Cancel and a newer question answer no, and each question is answered once. Emptying starts in the yes button's own action, so nothing in between can change what goes, and it's refused while a cleanup runs in the app, before anything is opened, as well as by the engine for a cleanup in another process. Afterwards every Trash is listed again, History and the receipt are read again, the free space is read again, and the result is shown where it was asked for: what was deleted and released, what stayed and why, and the free space on the Trash's disk before and after, labeled observed. On the receipt, emptying the home folder's Trash gives the second reading, "After emptying the Trash", observed since before the cleanup. Mail's Trash is shown for information only (`MailTrash`): the Trash mailboxes of the newest `~/Library/Mail/V<n>` folder, in each account and On My Mac, measured through open folders without following symlinks. Raker never removes mail, since Mail keeps its own index of every mailbox; it points to Mail's Mailbox › Erase Deleted Items instead.

**Export.** A receipt exports as plain text (`CleanupReceipt.exportedText`, `raker history <id> --output`): when it ran, every total, the free space before, after and after emptying the Trash, each labeled observed, and every item with its full path, size and what became of it, including where it is now. The receipt and History save it as a text file or as a PDF of the same text, set in a fixed-width font on A4 pages with Core Text (`ReceiptExport`).

---

## 9. Permissions and privileged operations

### 9.1 Principles

1. **Useful with no special permission.** Downloads and user-selected folders work on first launch (`features.md`).
2. **Ask at the point of need**, explaining exactly what the permission unlocks.
3. **Prefer narrow grants.** On macOS 27.3 and later, users can give an app Full Disk Access to specific protected folders or apps only, and Raker tells them which areas each feature needs.
4. **Degrade per location.** Unreadable areas are listed as skipped, each with an explanation and a one-click fix.
5. **Request nothing unused.** No Accessibility, Input Monitoring or Screen Recording. Spike S3 checks whether removing other developers' apps requires app-management access or System & App Protection Override.

### 9.2 Permission matrix

| Permission | Unlocks | Asked when | How Raker knows |
|---|---|---|---|
| Files & Folders: Downloads, Desktop, Documents | scanning those folders (usage strings in Info.plist) | first scan of that folder | system prompt; probe |
| Folders chosen in an Open panel or dropped on the window | scanning anything the user picks | user action | implicit consent |
| Removable and network volumes | external drives and shares | when selected | system prompt |
| Full Disk Access (whole disk, or specific areas on 27.3+) | Library-wide caches and logs, Mail, Safari and Messages data, other apps' containers, device backups, the Trash | when the user opens a feature that needs it | probing protected locations (there's no API) |
| App bundle protection ("App Management") | removing apps from other developers | first uninstall | operation error and guided fix (spike S3): when a cleanup can't move an app it was given, Applications explains it with a button to Privacy & Security › App Management, or says the app needs an administrator when it was installed for all users |
| Background item approval | privileged helper, launch at login | first privileged task; turning on launch at login | `SMAppService.status` |
| Notifications | low-space alerts, scheduled results, Trash watcher | turning those on | `UNUserNotificationCenter` |
| Photos (later) | duplicates inside the Photos library, through PhotoKit | that feature | PhotoKit authorization |
| Automation of Finder (fallback only) | Trash restore or emptying, if direct access is denied | first such action | Apple Events result |

### 9.3 Access Center

- `AccessMap` tracks each protected area (Downloads, Desktop, Documents, Mail, Safari, Messages, other apps' containers, Trash, device backups, removable and network volumes) as granted, denied, unknown or absent. Probes open the area's folder, where `EPERM` means denied. Areas under Full Disk Access fail quietly, so they're probed whenever Raker becomes active. Files & Folders areas make macOS ask on first read, so they're probed only once macOS has asked (Raker remembers the answers) or when the person clicks Allow. Scans teach the map too: what a scan could read is granted, and what it couldn't is denied. Opening the folder that holds other apps' data shows nothing, so that area is known only from scans.
- Rules and features declare `AccessRequirement`s, and the rule engine derives them from rule paths. Locked findings say what they need ("Needs access to Mail data"), and Settings has one Access Center that lists every area, its state and what it unlocks.
- macOS 27.3 lets users scope Full Disk Access to specific folders and apps, and there's still no API to check or request it. The Access Center therefore shows which areas each feature needs, includes an illustrated guide for each macOS version, detects a new grant automatically and continues. Beta reports suggest 27.3 no longer opens that pane by URL, so deep links into System Settings are treated as best-effort.

### 9.4 Root operations: `sudo raker root …` instead of a helper

The helper first designed here, an `SMAppService` launch daemon with XPC, team-ID signing checks and Authorization Services, isn't built: Raker is signed with a local identity that has no team, so its peer checks can't be written, and for one owner on one Mac the same guarantees come from far less (issue #17, flag 1). The few root-only jobs run in Raker's own CLI instead, as root only for one command, when the person runs it with `sudo` or the app asks macOS for an administrator's password. There's no resident root service for anything to reach.

| Command | Does | Where it may act | Risk |
|---|---|---|---|
| `raker root measure` | sizes only, of folders a person can't read; changes and records nothing | folders in the system Library, /private/var and /private/tmp, other accounts' folders, Applications, /opt, /usr/local, /cores, the Data volume's .Spotlight-V100, .fseventsd and .DocumentRevisions-V100, and other disks; never a folder that holds what root operations never touch, such as /Library or /private/var whole | low |
| `raker root remove-caches` | moves items to the person's Trash | any item in /Library/Caches; files in /Library/Logs and /private/var/log, whose folders services write into and stay | low |
| `raker root remove-components` | moves items to the person's Trash; with `--bootout`, then stops the job launchd loaded from each property list that went | a `.plist` directly in /Library/LaunchDaemons or /Library/LaunchAgents, and an item directly in /Library/PrivilegedHelperTools; never Apple's (`com.apple.…`) | high |
| `raker root remove` | either of the two above | what the app runs for the Tray's items that need an administrator, always with `--bootout` | — |
| `raker root forget-receipt` | `pkgutil --forget` for each package, after recording the receipt's version, install location and time | installed packages' IDs, never Apple's | high |
| `raker root bootout` | `launchctl bootout system/<label>`, or `gui/<uid>/<label>` for an agent for every user in the person's own session | a daemon launchd loaded from /Library/LaunchDaemons, or an agent it loaded from /Library/LaunchAgents; with `--plist`, only the job loaded from that file; never Apple's | high |
| `raker root flush-dns` | `dscacheutil -flushcache`, then `killall -HUP mDNSResponder` | — | low |
| `raker root reindex-spotlight` | `mdutil -E` | the startup disk, or a local disk mounted in /Volumes that can be written to | medium |
| `raker root restore` | puts back what a root removal moved to the person's Trash | only into the folders removals take from, and only the item the journal recorded, from directly in the person's Trash | medium |
| `raker root history` | lists the root actions the journal holds | — | — |

- **Never touched:** /System, /usr (but /usr/local), /bin, /sbin, /private/var/db and /Library/Apple, by every root operation, measuring included, however the path is spelled: through /System/Volumes/Data, /var, in any case or Unicode form. A path with a `.` or `..` component is refused outright, since a symlink on the way would make the disk resolve it differently from the check. The checks compare canonical, case-folded paths, as the rest of the policy does, and act on the canonical spelling: /private/var/log, never /var/log, which is a symlink.
- **Checked twice:** when the plan is made, from the path (the allow-list) and with the safety policy and the person's own exclusions and locked originals, which the CLI reads from their journal itself (L4, and L7 for a job the app handed over); and on disk right before acting (L5). The way down from the allow-listed folder is opened folder by folder with `O_NOFOLLOW`; nothing System Integrity Protection keeps (the restricted flag, a data vault, the rootless attribute, or macOS refusing even root a look) and nothing locked (immutable, append-only, never to be unlinked, a firmlink), on the way, in the item or anywhere inside it; nothing on another volume; no library package an app manages; and still the item that was checked, by device and inode. The allow-listed folder and those above it are macOS's and stay, whatever their flags: /Library itself can't be unlinked. A launch daemon or a launch agent for every user goes only as a file, and neither it nor a helper tool as a link; a symlink that is an item in the caches goes as the link, never what it points to.
- **Stopping a job whose property list went (`--bootout`):** right before a launch daemon's or agent's property list moves, its label is read from the very file that moves, through a descriptor checked to be that item; once the move is recorded, the job is booted out only if `launchctl print` says launchd loaded it from that path (a daemon in the system domain, an agent for every user in the person's session), and the bootout is recorded as a root action of the same cleanup, a journal error stopping the rest. A property list without a label, or a job with its label loaded from another file, is left alone. The app also passes, per item, the label the person was shown (`--label`, `-` where none was): a property list that no longer gives it stays where it is as changed, and only a job shown with its label is ever stopped. Paths are compared exactly, case included, since two names that differ only in case are two files on a case-sensitive disk. `launchctl print` is read from the service's own block, and only `<key> = {` lines nest, so a socket's path or a job's argument never counts as the job's own; labels with braces, quotes or equals signs are refused. Looking a job up and booting it out are two calls by label, so a job replaced in between by the same person could be the one stopped; launchd offers no single call for both.
- **To the Trash, or recorded:** a removed item moves to the person's Trash (`~/.Trash`, which must be a real folder of theirs on the item's disk) with one `renameatx_np(RENAME_EXCL)` from its open folder, under a numbered name when its own is taken there, never replacing anything. It stays root-owned, so emptying it in Finder asks for a password, and `sudo raker root restore` puts it back where it was. What can't go to a Trash is recorded instead: a forgotten receipt's version, install location and time.
- **The journal:** the person's own `raker.sqlite`, which root never creates. Items moved to the Trash are a cleanup's items as always: the app's cleanup, when it handed them over, or the CLI's own, so receipts, History, emptying the Trash and `raker restore` know them. The other actions are rows of `rootAction` (§13), saved as interrupted before they run and finished afterwards. Without the journal nothing is acted on, and a journal error stops a removal before the next item.
- **Acting as the person:** started as root, the process takes the person's effective user and group IDs at once and becomes root only for each check and act (`ProcessPrivileges`), so the journal and anything else it writes stay theirs. The person is the one who ran sudo (`SUDO_UID`), or the `--user` the app passes; root alone is refused.
- **Dry runs:** `--dry-run` does every check and acts on nothing and records nothing; it reads the journal read-only, without even bringing its schema up to date, and works without sudo, from what the person can read. Without items, `remove-caches` and `remove-components` list what's in their folders and what each item would do; a real run takes only the items named, after a yes.
- **From the app:** an item in the Tray in a folder root removals act on that the person can't remove themselves (not theirs, or its folder doesn't let them) needs an administrator (`RootOperations.needsAdministrator`). The Tray says how many, and the review sheet lists them under "Needs an administrator’s password", with each that root operations will leave and the exact command. Cleaning removes the person's own items first, checks these as it checks any item, and hands those that pass to `raker root remove --cleanup <id> --user <uid> --bootout --identity <device>:<inode>… -- <items>`, which also stops the job of each launch daemon's or agent's property list that goes, in one job, through macOS's administrator prompt: `osascript` runs a fixed script that passes each argument through `quoted form of` to `do shell script … with administrator privileges`, so nothing in a path is ever read as part of the command (`AdministratorPrompt`). The CLI records each result in the app's cleanup, and the executor reads them back from the journal for the receipt. A cancelled prompt leaves the items where they are, recorded as failed for want of permission; a command that ran but didn't record an item leaves that outcome unknown, never retried. The CLI is the app's own, in `Contents/Helpers/raker`; a build without it, such as `Scripts/run-dev-app.sh`'s, says these items stay where they are. `AdministratorPrompt.runCommand` runs any root command the same way and returns what it printed.
- **Measuring and putting back, from the app:** System › System Data runs `raker root measure --json --user <uid> <folders>` for every folder it couldn't read in full, in one prompt, only when the person clicks Measure with Administrator's Password… (§10.1); and Put Back runs `raker root restore --yes --user <uid> <cleanup>` for what a root removal moved out of system folders (§8.6). Both go through `RootCommandRunning`, which `AdministratorPrompt` implements and tests replace with fakes that run `RootOperations` on a folder standing in for the disk.
- **Tools** run by absolute path with argument lists, never through a shell (`ProcessRunner`); the administrator prompt's own `do shell script` gets a command built only from quoted arguments.

## 10. Feature modules and the capability map

### 10.1 Storage exploration

- **Scope picker:** Downloads (the default), Home, a chosen folder, a whole volume, external and network volumes. The scope determines which permissions are requested. **Built so far:** Downloads, Home, the whole startup disk (Macintosh HD, §6.1) and a chosen folder; external and network volumes come with R3.5.
- **Largest items:** the size tree as a ranked, drillable list with proportional bars, kinds, last-opened dates and download sources. Filters for name, kind, size and age; hidden files on request; packages as single items. It stays useful when a folder holds thousands of small files.
- **Space Lens:** the same tree as a sunburst, with a treemap alternative, zoom, coloring by top-level folder, age or safety, drag-to-Tray, and a list beside it that hovers with it (§11.5).
- **System Data explainer:** attributes known contributors (local snapshots, swap and sleep image, caches, logs, device backups, simulator runtimes, VM and container disks, Mail downloads), measures root-only areas through `raker root measure` (§9.4), and shows unaccounted or inaccessible space as its own segment (`features.md`). **Built** (`ScanEngine/SystemDataExplainer.swift`, System › System Data, `raker system-data`):
  - **The total, as System Settings works it out.** System Settings › General › Storage adds up its other categories and shows the rest of the used space as System Data, leaving purgeable space out as available. Raker does the same sum: the used space (capacity less what's available with purgeable space), less what it measures of the categories shown apart: macOS (the sealed system volume, and the assets beside it in /System/Library/AssetsV2 and the like, such as Apple Intelligence's models), Applications, the home folder's own folders, iCloud Drive, Mail, Messages, Developer (`~/Library/Developer`), iOS Files (device backups and the updates downloaded for them, which System Settings counts there, not in System Data), Music Creation, the Trash and other accounts.
  - **The parts:** the sleep image, swap (the VM volume, or swap files in /private/var/vm), simulator runtimes, VM and container disks (Docker Desktop, OrbStack, UTM, Apple's container, Colima, Lima, Podman, Tart, Vagrant, Android emulators), Mail downloads, caches and temporary files (the home Library's, every app container's and group container's, /Library's, /System/Library's, /private/var/folders and the temporary folders), logs (macOS's unified log included), Spotlight's index, file events and document versions, the startup, recovery and update volumes, /private/var/db, /Library, /opt and /usr/local, hidden items in the home folder, and app data in the home Library. What no part takes is its own segment, "Not attributed", and the parts and it always add up to the total. When the parts measure more than the sum leaves, as when System Settings would count part of them as purgeable, the total is the parts.
  - **Counted once.** Places are attributed in a fixed order, the categories first, then the parts, the most specific first: a place inside one attributed before it adds nothing, and one holding such a place adds what's left around it, so container caches aren't app data too and a sleep image on the VM volume isn't swap. A volume other than the system volume holds what's below its mount point. Categories count every block, as System Settings does; parts count each place's own blocks (private size, §5.3), so a clone of an app, such as the copies a browser keeps to check its own signature, counts with the app rather than as a cache.
  - **Root-only folders.** Folders outside the home folder that the person couldn't read in full, and that root's measuring may read (`SafetyPolicy.rootTarget`), are listed with the exact command; the per-user folders in /private/var/folders aren't, since System Integrity Protection marks them and root's measuring leaves them unread. Only when the person asks does the app run `raker root measure --json` for all of them through the administrator prompt; the CLI prints the `sudo` command whose output `raker system-data --root-measurements -` takes in. A folder root read more of gets root's size, what root read beyond the person counting as its own; one it read less of keeps the person's; one it refused is named with why. Places in the home folder macOS privacy protection kept out are named with the way to Full Disk Access, never offered to root.
  - **Local snapshots** are counted and listed (System › Snapshots, §10.6); macOS doesn't report what each holds, which is in purgeable space or, where macOS doesn't count it that way, not attributed.
  - Measuring reads metadata only, as the person, and changes nothing; this Mac's took about seven seconds. Testing: `SystemDataExplainerTests` with canned sizes and on a folder laid out as a disk, a real clone included; `SystemDataModelTests` with a fake administrator.
- **What grew:** snapshot diffs and a usage timeline (§6.4), with optional "tell me if this grows again" alerts. **Built so far:** both, with the alerts checked by scheduled scans (§10.7).

### 10.2 Everyday clutter

- **Downloads and installers:** disk images, packages, `.xip` files and archives, flagged "app already installed" when that's true, plus known chat-app download folders. Personal archives are never preselected, because they may be the only copy (`features.md`).
- **Large and old files:** size and last-opened thresholds per kind (video, audio, archives, disk images, documents, VM images).
- **Screenshots and downloaded media:** screenshots grouped by month; TV, Music and Podcasts downloads shown with the owning app's own removal control. **Built** (Explore › Screenshots & Media, `raker screenshots`, `raker media`):
  - **Where:** the screenshot folder and the folders in it, three levels deep, and whatever Spotlight (`mdfind -0 -onlyin <home> 'kMDItemIsScreenCapture == 1'`, with a time limit) knows of elsewhere in the home folder, each confirmed by the attribute on disk. The Library, the Trash, hidden folders, the inside of packages and links aren't looked in.
  - **Asking at the point of need:** looking starts when the person asks, since reading the screenshot folder is what makes macOS ask about it; it's all done off the main thread, where macOS may hold a read up while it asks. A screenshot Spotlight knows of in Desktop, Documents or Downloads, and a folder inside a screenshot folder such as the home folder, is read only once macOS lets Raker in there (or Full Disk Access covers it), and Podcasts' group container only once Raker may read other apps' data; the screen says how many it left out, and why. A screenshot folder macOS keeps Raker out of stays the one chosen, and the screen says so, rather than look in the Desktop instead.
  - **Review only:** screenshots are listed by the month they were taken (the file's creation date), the newest month first, each to check one by one or a month at a time; a synced one is never checked, what the person excluded or locked isn't listed, and each goes to the Trash. The inspector shows when it was taken.
  - **Downloaded media is information:** what Music's and TV's media folders hold, by part (Apple Music, Movies, TV Shows…), and Podcasts' downloads, each with Open <App> and how to remove downloads there (Remove Download). Raker never removes these files: Music's and TV's libraries are data the apps manage.
- **Caches and logs:** rule packs per app and system area (§7), showing the owner and what rebuilds.
- **Trash across locations:** the user's Trash and each external volume's `.Trashes/<uid>` folder; Mail's trash appears as information only. **Built so far:** the engine (§8.6): every Trash with its size, emptying one item by item, and `raker trash`, which is registered with the Clean › Trash screen in wave 3.
- **Device backups and firmware:** iPhone and iPad backups with device name, model, OS version and date from each backup's `Info.plist`, plus downloaded `.ipsw` files, so a backup worth keeping is recognizable. **Built** (`ScanEngine/DeviceBackups.swift`, Clean › Device Backups, `raker device-backups`):
  - **What's read:** each folder in `~/Library/Application Support/MobileSync/Backup` (Full Disk Access), never through a link, with its device's name, model, system version and date from its `Info.plist`, and from its `Manifest.plist` whether it's encrypted and what `Info.plist` leaves out. Property lists are opened without following a symlink, regular files only, up to 64 MB. Serial numbers, phone numbers and the like are never read into Raker. Backups are grouped by device, the newest first; an archived copy (the date Finder adds after the device's identifier) and the only backup of a device are named as such. `.ipsw` files come from the three `~/Library/iTunes/… Software Updates` folders, with the models, version and build their names give.
  - **The same total as System Data:** those four folders, measured whole, are what System Settings › General › Storage counts as iOS Files, and System Data takes the same four (`DeviceBackupsTests` pins both the folders and the total), and its iOS Files row opens Clean › Device Backups. What they hold besides backups and firmware is named as other files.
  - **Never chosen, asked about, to the Trash (L2, L3, L5, L8):** nothing on the screen is ever staged for the person. A backup goes in the Tray only from its own button, after a question that names the device, the date, the model and system, its size, whether it's the device's only backup on this Mac or encrypted, and that cleaning moves it to the Trash; the screen has no inspector, so no key or menu item stages one, and a backup Finder is still writing (its `Status.plist`'s SnapshotState isn't finished) can't be staged at all. Each backup's finding records a witness of what Finder changes at every backup: the folder's own date, and its `Status.plist`'s and `Info.plist`'s size and date, read with `lstat` alone. Right after the yes, the backup must still match it, by the folder's device and inode too; otherwise nothing is staged and the list is read again. While a backup is in the Tray it's checked again after each listing, at launch and every ten seconds, and one Finder backed up into, or that went away, leaves the Tray, with a note on the screen. The executor's checks then apply as to any item (§8.1), the backup's witness among them, so one Finder backed up into after it was staged stays where it is even when the folder keeps its date, and a backup only ever goes to the Trash, where Put Back restores it whole: it's never rule-marked, so the setting that deletes rebuildable items permanently never reaches it. No rule may target the backups or the folders holding them (`SafetyPolicy`'s `deviceBackups`). An `.ipsw` file, which Finder downloads again, stages without the question, but is never chosen either, and Caches & Temporary Files never stages it a second time; its rule (`apple.deviceUpdates`) is for review, so it's never chosen there and always goes to the Trash, since Apple may no longer offer an older version to download again. Largest Items and Space Lens never stage a backup, the folders holding backups or anything inside one, which removing alone would break the backup: Finder's folder is told by its path, and a backup kept elsewhere, as behind a link to another disk, by its `Manifest.plist` and `Status.plist`.
- **Mail and Messages:** sizes per account and per conversation store. Actions appear only where the account type makes them safe, such as downloaded copies of IMAP attachments; otherwise Raker points to the app's own setting.
- **Document versions and account remnants:** shown for individual review only. Former users' home folders and the archives in `/Users/Deleted Users` need the helper.
- **Cloud storage:** the local footprint of iCloud Drive and File Provider folders, and "Remove Download" for iCloud Drive. Remote quotas and provider APIs are out of scope.

### 10.3 Duplicates and photos

- **Pipeline:** size groups from the walk → a hash of the first and last 16 KB → a full SHA-256 (CryptoKit) using large sequential reads and `F_NOCACHE`, so the user's file cache isn't evicted. Hard links collapse to one file, and APFS clones are labeled as already sharing space.
- **Which copy stays:** strategies (preferred folders ranked by the user, oldest, newest, shortest path, names without "copy" or "(1)") applied to all sets with a live preview. Locked originals and copies apps manage always stay, and a set whose copies are all app data isn't offered. **A set can never be fully selected**, and the model enforces it.
- **Re-verification:** before acting, each file's size and mtime are checked again; anything that changed is re-hashed or skipped.
- **Folders:** identical folder trees are found with Merkle hashes (a hash over sorted names and content hashes). Comparison ships in R3; merging comes later.
- **Similar and low-quality photos (R4):** Vision feature-print distance with a perceptual-hash prefilter, bursts grouped by capture time, and Vision's aesthetics and face-capture-quality scores to suggest the best shot and flag utility images such as photographed receipts. The user decides; nothing is preselected.
- **Photos library (later):** through PhotoKit only, so removals go to Recently Deleted for 30 days. Raker never touches the library package directly.

### 10.4 Applications

- **Inventory:** apps found through Launch Services, Spotlight and standard folders, with size, last opened, source (App Store receipt, Homebrew cask, Setapp, direct download), signing team and architecture. Intel-only apps are flagged, because macOS 27 is the last release with full Rosetta 2 support. **Built so far:** /Applications and ~/Applications with the folders inside them, up to five deep and never inside a bundle; macOS's own apps in /System/Applications and in CoreServices' Applications folder; links that lead to an app, such as /Applications/Safari.app, each app listed once; iPhone and iPad apps in their wrappers; and apps anywhere else from Spotlight (`mdfind`, with a time limit and a cap), leaving out helpers inside other bundles, anything in a Library folder, build output, the Trash, hidden folders, Time Machine backups, folders macOS or a package manager looks after, and read-only volumes such as a mounted disk image. Apps on the system volume or protected by System Integrity Protection are part of macOS: listed under their own filter so their data and caches can be looked at, and never removed or reset. The list shows every other app by default, wherever it is, with a note for one left outside the Applications folders and the volume of one on another drive. An app a Homebrew cask installed, as its Caskroom records, comes from Homebrew. Not yet: Launch Services as a source and the signing team.
- **Associated files:** identity tokens (bundle ID, team ID, app-group IDs from the app's entitlements, embedded helpers and login items, `SMPrivilegedExecutables`, package receipts) are matched across about 40 Library locations in the user and system domains, the per-user cache and temporary folders, and launchd plists. Every match gets a confidence score:

  | Evidence | Confidence | Preselected |
  |---|---|---|
  | Exact bundle ID, Homebrew `zap` path, or package-receipt file list | high | yes |
  | Team-prefixed app group or embedded helper ID | high | yes |
  | Bundle-ID prefix, or a vendor folder with no other installed app from that vendor | medium | no |
  | Name match only | low | no, and hidden unless requested |

  Anything that also matches another installed app is marked "shared" and never preselected. Apple's own items are excluded unless the app being removed is an Apple app.
- **Uninstall:** quit the app → unload its agents → remove files (the bundle and user files to the Trash, root-owned components through the helper) → forget package receipts → journal. When a rule knows a vendor uninstaller exists, Raker recommends it first. The app's own data, its sandbox or a listed library, is listed apart with its size and kept unless the person checks it ("Keep Trice's library"), which asks first. **Built so far, in the user domain:** Uninstall and Reset ask the app, and any app its Homebrew cask quits, to quit (`NSRunningApplication.terminate`), and force it only after asking again ("Anything not saved is lost"); Cancel quits and stages nothing, and an app still open has its items skipped, as the review says. For a cask app, what its `uninstall` and `zap` stanzas name in the home folder is the app's, read offline from the cask's install receipt: chosen for you only where the cask names the exact item, never where it matches with a wildcard, and checked by the safety policy like anything else; what it names outside the home folder that isn't one of the parts below is named, never staged. Once the cleanup has moved an app's launch agents to the Trash, each is booted out of the person's session (`launchctl bootout gui/<uid>/<label>`, its label read from the plist), only when launchd loaded it from where the file was. A cleanup that macOS kept from moving an app is explained (App Management, or an app installed for all users). The rule pack's `vendorUninstallers` say which apps ship their own uninstaller (Docker Desktop, Creative Cloud, Zoom), and Applications says what it removes that Raker doesn't and opens it when it's an app. **Built, for every user:** what the app installed outside the home folder (`AppFile.isForAllUsers`): launch daemons and launch agents for every user named after the app, its helpers or the privileged helpers its Info.plist declares (`SMPrivilegedExecutables`), privileged helper tools by those names, a property list there that names the app (`AssociatedBundleIdentifiers`) or runs its program or one of those helpers, with the helper it runs, and what its Homebrew cask deletes or unloads there; Apple's never. A part another installed app also declares, names or runs from is marked as possibly shared, and a helper tool is only as sure as the job that runs it. None of it is ever chosen for the person: they check it, the Tray lists it under "Needs an administrator’s password", and cleaning hands it to `raker root remove --bootout`, each property list's label and program checked again first (`LaunchItem.witness`). The app's package receipts (`PackageReceipts`: what `pkgutil --file-info` says installed the app, what its cask's `pkgutil` stanza names, and, as likely, IDs named after it; Apple's never) are listed unchecked; Forget Checked Receipts… asks a question that names them, then runs `raker root forget-receipt` for exactly those through the administrator prompt. `raker app` lists both.
- **Reset:** remove preferences, caches and saved state but keep the app. It stages only settings, caches, saved windows, website data, logs and temporary files, never the app, its data, its sandbox or what starts it (`AppStagingTests`).
- **Leftovers:** the inverse search, for Library items whose identifiers match no installed app, scored the same way and never preselected below high confidence. A removed app's sandbox and group containers, and any library the rule pack lists for it, are listed as "<App>'s data (app removed)" with their size, never chosen ("Your library and settings for <App>. Keep them if you might install it again."), and checking one asks first.
- **Trash watcher:** watches the Trash with FSEvents. When an app lands there, a notification offers to review its leftovers. **Built so far:** `FileSystemKit/TrashWatcher.swift` follows `~/.Trash` while Raker runs, in its window or only in the menu bar, and reports each app bundle that lands at its top once, with its name and bundle ID from its Info.plist (Full Disk Access) or its file name; apps already there when watching starts, deeper items and symlinks don't count, and when events were lost it looks at the Trash itself. An app Raker's own cleanup moved there, or one still installed elsewhere, gets no offer. The notification ("Slack moved to the Trash. Review its leftovers?") carries a `NotificationRoute`; clicking it opens Leftovers on what the app left, found from its bundle in the Trash as uninstalling it would, listed first and kept there while the app is in the Trash. Leftovers has the switch; notifications need the person's permission, which turning it on asks for.
- **Startup and background items:** launchd plists in the user and system domains, their loaded state from `launchctl`, the owning app, and signature and notarization status; items whose executable is missing are flagged. Disable or remove them through `launchctl` (system-domain items through the helper). Items that other apps registered with `SMAppService` are managed in System Settings, which Raker opens. **Built** (`AppCatalog/LaunchItems.swift`, Apps › Startup Items, `raker startup-items`):
  - **What's read:** the property lists in `~/Library/LaunchAgents`, `/Library/LaunchAgents` and `/Library/LaunchDaemons` (regular files of at most 1 MB, never through a link), `launchctl print gui/<uid>` and `launchctl print system` for what's loaded and switched off, `launchctl print <domain>/<label>` for where each loaded job came from, and each program's code signature, offline (`SecStaticCode`, the seal checked against the program without its app's resources: Apple, a developer's team, a certificate Apple didn't issue, ad hoc, unsigned or not matching). What apps registered with ServiceManagement (`managed_by = com.apple.xpc.ServiceManagement`), jobs whose property list is gone and jobs loaded from elsewhere are listed from what launchd has loaded; macOS's own (`com.apple.…`, anything from /System, /usr, /bin, /sbin, /Library/Apple, and the processes launchd keeps for running apps) are left out. Notarization isn't checked, since that needs the network.
  - **Each item says** whether it's running (with its process), loaded from that very file, a job with its label loaded from another file, not loaded or switched off; the app it belongs to (the one its property list names, the one its program is inside, which may be gone, the one that registered it, or, as likely, the one whose bundle ID its label starts with); whether its program is missing; and who signed it. A property list without a label is named as never loading.
  - **Never chosen, and stopped only after asking (L2, L3, L5, L7, L8):** nothing is staged for the person, and the screen has no inspector, so no key or menu item stages one. A property list that can't be read as one, or that isn't a regular file, can't be staged, since what it names couldn't be checked again. A checked item's property list goes in the Tray from Startup Items with its label and program as a witness, which cleaning checks right before it goes; it moves to the Trash, where Put Back restores the file. The person's own agent is then booted out of their session as them, only if launchd loaded it from where the file was; agents for every user and daemons go through `raker root remove --bootout` after an administrator's password, which stops each job the same way. Stop… asks first, naming when the job starts again, and stops only the job launchd loaded from the property list shown: the person's own with `launchctl bootout gui/<uid>/<label>`, the others with `raker root bootout --plist <file> <label>` through the administrator prompt. What apps registered opens System Settings › General › Login Items; Raker never changes it.
  - **Testing:** `LaunchItemsTests` with fixture property lists and canned `launchctl print` output from a fake that records every command (listing only ever prints); `StartupItemsModelTests` with a stand-in launchd and administrator; nothing boots out a real job.
- **Extensions and plug-ins:** app extensions through `pluginkit` (Safari, Finder, Share, Quick Look), legacy plug-in folders (preference panes, screen savers, Spotlight importers, audio plug-ins, input methods), and browser extensions per profile.
- **Updates (R4, opt-in):** compares installed versions with each app's Sparkle feed (`SUFeedURL`), the App Store lookup API for App Store apps, and Homebrew's cask API. Raker shows release notes in a script-free view, lets users skip versions, and hands installation to the app's own updater, the App Store or `brew upgrade --cask`. It's off until enabled, because each check tells those servers which apps are installed.

### 10.5 Developer storage (R4)

Findings are grouped by tool, so a developer can weigh the cost of rebuilding or downloading again (`features.md`).

| Tool | Examples | Default safety |
|---|---|---|
| Xcode | DerivedData, unavailable simulators (`simctl`), old device support, previews | regenerable |
| Xcode archives | `~/Library/Developer/Xcode/Archives` | review: archives hold the symbols for shipped builds |
| Package managers | Homebrew downloads (`brew cleanup`), npm, Yarn, pnpm, pip, Gradle, CocoaPods, SwiftPM, the Go build cache | regenerable |
| Go module cache | read-only files, removed the way `go clean -modcache` does it | regenerable |
| Containers and VMs | Docker build cache and dangling images (through the `docker` CLI when present), Android emulators, VM disks | review |
| AI tools | model weights (`~/.ollama/models`, the Hugging Face cache), kept separate from caches and logs | review: slow to download again |
| Projects | `node_modules`, `.build`, `target`, `.venv` in projects untouched for N days | review |

Handlers run as the user with absolute tool paths, argument arrays (no shell), timeouts and streamed output.

### 10.6 System and maintenance (R3–R4)

- **Maintenance tasks:** flush the DNS cache, rebuild a volume's Spotlight index, rebuild the Launch Services database, speed up Mail's index (with Mail quit), and verify the startup volume read-only. Each task states what it does, how long it takes and whether it needs administrator rights.
- **Snapshots and purgeable space:** listed and explained in R3. Deleting snapshots is a later expert action, because it gives up a local restore point that macOS already manages. **Built** (`ScanEngine/LocalSnapshots.swift`, System › Snapshots, `raker local-snapshots`): the startup disk's snapshots from `tmutil listlocalsnapshots /` (headings of every macOS version skipped), each with its date and who made it (Time Machine, a software update, another app), the purgeable space macOS reports, and what each means. Raker never deletes one. The receipt's note that local snapshots can delay the gain shows only when snapshots may hold space (some are listed, or they couldn't be), and its Why? opens System › Snapshots. Tested with canned `tmutil` output.
- **Finder and Dock tweaks (later):** reversible `defaults` changes with a reset button.

### 10.7 Monitoring and automation

- **Menu-bar storage monitor (R2):** available space, 7-day trend, Trash size, low-space alert threshold, quick actions. **Built so far:** available space read every 5 minutes, the change since the oldest of a week of hourly readings, low-space notifications at 5, 10, 20 or 50 GB, and opening the window, Downloads or Settings from the menu ([`storage-monitor.md`](storage-monitor.md)). Not yet: Trash size, a chart, launch at login.
- **System monitor:** the Monitor (under System in the sidebar) and `raker performance [--json]` show CPU use across all cores, memory and memory pressure with the processes using the most memory, Wi-Fi and Ethernet throughput, the startup disk (in the app) and battery charge. The app samples every two seconds only while the view is on screen: it keeps going while another app is frontmost, because SwiftUI keeps a visible macOS window's scene active, and stops when the view closes, its window is minimized or Raker is hidden. It keeps the last 60 readings in memory and saves nothing. Mach host statistics, `getifaddrs`, IOKit power sources and `sysctl` supply the readings; process footprints come from libproc and memory pressure from the `kern.memorystatus_vm_pressure_level` sysctl, neither of which Apple documents as public API, so a reading that fails shows as unavailable. The battery card also shows the cycle count, maximum capacity and condition as System Information shows them, read once per run from the battery's IOKit service (`AppleSmartBattery`) and the power source's health keys; a value macOS doesn't give shows as unavailable, and a Mac without a battery shows no battery card. The storage monitor's menu-bar panel has CPU, memory pressure, network and battery cards from the same model, sampled only while the panel is on screen (R4.6, `docs/storage-monitor.md`). Temperatures and fans come later as a best-effort module isolated from the rest, because they depend on undocumented sensors.
- **Scheduling:** reminders and scheduled scans notify the user and never remove anything on their own, unless the user creates an explicit rule limited to `regenerable` items. **Built so far** (`AppShell/Scheduler.swift`, What Grew's "Reminders and scheduled scans"):
  - **Reminders:** off, every week or every month. One comes a period after the last full scan, of any folder, or after the last reminder ("Time for a scan"), and clicking it scans the schedule's folder from the Overview.
  - **Scheduled scans:** off, every week or every month, of a folder: Home, Downloads, the whole disk or any folder with saved scans. One runs a period after the folder's last full scan.
    - It reads at utility priority (`ScanEngine(qualityOfService:)`), never beside a scan or cleanup the person started.
    - It waits in Low Power Mode or at a serious or critical thermal state; one under way stops when that starts and runs again once it may.
    - It saves the scan for What Grew, without changing the pair What Grew shows, and says what the folder did since its last saved scan ("Home grew by 2.3 GB since Dec 5"). The notification opens What Grew.
    - A scheduled scan counts as a scan, so no reminder follows it.
  - **Growth alerts** ("Tell me if this grows again", the bell on a folder in What Grew's lists): a limit 1, 5, 10 or 50 GB over the folder's size in the saved scan shown. Each scheduled scan checks it, scanning the folder it was set from too when the schedule's folder doesn't hold it. It notifies once when the folder is past its limit, and again only after a scan has found it back under. What Grew lists the alerts with what the last check found.
  - **Where they live:** settings, when each last ran and the alerts are preferences. They run while Raker is open, in its window or the menu bar, and one due while it was closed runs once when it opens.
  - **Testing:** `SchedulerTests` drives all of it with a clock the test moves, stand-in power and thermal states and recorded notifications.
- **Integrations (R4):** App Intents for Shortcuts and Spotlight ("Scan Downloads", "Free space", "Empty Trash"), Finder Services ("Uninstall with Raker", "Show in Space Lens"), the `raker` CLI with JSON output, and `raker://` deep links.

### 10.8 Capability map

Every capability in `features.md`, where it lives, and when it ships. Releases are defined in §19; "No" marks a deliberate non-goal.

| # | Capability (`features.md`) | Module | Release | Access beyond defaults |
|---|---|---|---|---|
| 1 | Guided scan | FeatureOverview, ScanEngine | R1, growing each release | — |
| 2 | Largest files and folders | FeatureExplore, SpaceIndex | R1 | — |
| 3 | Visual disk map | FeatureExplore (Space Lens), VisualizationKit | R2 (`features.md`: next expansion) | — |
| 4 | Scope and volume selection | ScanEngine, AppShell | R1 folders · R2 whole disk · R3 external and network · cloud accounts: No | removable and network volumes |
| 5 | Filters and hidden files | FeatureExplore | R1 | — |
| 6 | Explain "System Data" and gaps | SystemInsights, HelperService | R3 | Full Disk Access; helper for root-only sizes |
| 7 | Historical growth and alerts | SpaceIndex, Scheduler | R2 | notifications |
| 8 | Menu bar storage monitor | FeatureMenuBar | R2 | notifications |
| 9 | Caches, logs and temporary files | RuleEngine, FeatureClean | R1 | Full Disk Access for some areas; helper for system logs |
| 10 | Old downloads and installers | ScanEngine (DownloadsClassifier), FeatureExplore | R1 | Downloads folder |
| 11 | Large and old personal files | ScanEngine (LargestItems), FeatureExplore | R1 | — |
| 12 | Screenshots and downloaded media | ScanEngine, SystemInsights | R2 | — |
| 13 | Mail and Messages attachments | SystemInsights | R3, information first | Full Disk Access (Mail, Messages) |
| 14 | Old iPhone and iPad data | SystemInsights | R2 | Full Disk Access |
| 15 | Trash across locations | FeatureClean, CleanEngine | R2 | Full Disk Access or Finder automation (S1) |
| 16 | Document versions and account remnants | SystemInsights | R3, review only | helper |
| 17 | Cloud storage and local downloads | FileSystemKit, CleanEngine | R1 explain · R3 iCloud Remove Download · remote quotas: No | — |
| 18 | Email inbox cleanup | — | No | — |
| 19 | Exact duplicate files | DuplicateEngine, FeatureDuplicates | R1 | — |
| 20 | Choose which copy survives | DuplicateEngine, ReviewKit | R1 | — |
| 21 | Compare and merge folders | DuplicateEngine | R3 compare · later merge | — |
| 22 | Near-duplicate and poor-quality photos | MediaSimilarity | R4 | Photos, for the library only |
| 23 | Media-library support | MediaSimilarity | later: Apple Photos through PhotoKit · other catalogs: No for now | Photos |
| 24 | New duplicate alerts | DuplicateEngine, Scheduler | later | notifications |
| 25 | Folder rules and filing | RuleEngine (user rules), Scheduler | later | — |
| 26 | App inventory and uninstall | AppCatalog, FeatureApps | R2 | Full Disk Access, app bundle protection, helper |
| 27 | Leftovers and app reset | AppCatalog | R2 | Full Disk Access |
| 28 | Startup and background items | SystemInsights, HelperService | R3 | helper for system items |
| 29 | Extensions, plug-ins and services | SystemInsights | R3 | — |
| 30 | App updates | AppCatalog | R4, opt-in | network |
| 31 | Browser privacy cleanup | BrowserAdapters | R4 | Full Disk Access (Safari) |
| 32 | Other privacy traces and permissions | SystemInsights | R4 recent items · later a read-only permissions view | Full Disk Access |
| 33 | Browser organization | — | No | — |
| 34 | Xcode storage | RuleEngine, Maintenance | R1 build data · R4 archives, simulators, device support | — |
| 35 | Package managers and build tools | RuleEngine, Maintenance | R1 caches · R4 project artifacts and tool commands | — |
| 36 | Containers, emulators and VMs | RuleEngine, Maintenance | R4 | — |
| 37 | AI tool storage | RuleEngine | R1 models listed for review · R4 more tools | — |
| 38 | Package and app-bundle management | AppCatalog | R4 Homebrew list and export · bundle thinning: No | — |
| 39 | Advanced maintenance | Maintenance | R4 | helper |
| 40 | Purgeable space and snapshots | SystemInsights, HelperService | R3 explain · later expert deletion | helper |
| 41 | System and hardware monitoring | AppShell (Monitor), SystemKit, later FeatureMenuBar | M0, ahead of plan: the Monitor and `raker performance` · R4 battery health and menu-bar cards · sensors later · benchmarks: No | — |
| 42 | Memory management | AppShell (Monitor), SystemKit | M0, ahead of plan: pressure and top processes in the Monitor · RAM-cleaning button: No | — |
| 43 | Security and privacy bundles | — | No | — |
| 44 | File shredding | — | No | — |
| 45 | Physical screen cleaning | FeatureSystem | later: a full-screen window that ignores input, no extra permission | — |
| 46 | Preview and stage | ReviewKit (Tray) | R1 | — |
| 47 | Exclusions and protected originals | SafetyPolicy, Persistence | R1 | — |
| 48 | Recovery choices | CleanEngine | R1 | — |
| 49 | Cleanup history | FeatureHistory, Persistence | R1 · grow-back comparison R2 (built: each receipt in History) | — |
| 50 | Scheduling and integrations | Scheduler, AppShell, RakerCLI | R2 reminders · R4 Shortcuts, Finder, CLI | notifications |
| 51 | Local processing and permissions | SystemKit (AccessMap), FeatureSettings (Access Center) | R1 | — |

---

## 11. Experience architecture (UI/UX)

The interface is where people decide what to delete, so it has to earn trust and give pleasure at the same time. This section defines the design language, the signature experiences, and the technical architecture that keeps them fluid.

### 11.1 Principles

1. **Calm, never alarming.** Clutter isn't a threat: no red counters, no fake urgency. Raker says "6.1 GB of caches that apps rebuild automatically", not "6.1 GB of junk detected!"
2. **Show, explain, then act.** Visualize first, explain every item, act only after review.
3. **Recognition over recall.** Real thumbnails, app icons, download sources and last-opened dates help people recognize their files (`features.md`).
4. **Reversible by default.** Undo toasts, History and Trash-first removal; anything permanent says so before it runs.
5. **Fast feels faster.** Results stream in and numbers roll up as they're found. Nothing waits on a spinner without context.
6. **Delight with restraint.** A few signature moments, each under 1.2 s, interruptible, and silent unless sounds are on.
7. **Native to the core.** System controls, menus and shortcuts, Quick Look, drag and drop, Services, Shortcuts and Liquid Glass.

### 11.2 Visual language

- **Material.** On macOS 26 and later, Liquid Glass for navigation chrome and floating controls (the Tray, the scan button, the inspector header), through system components and `glassEffect` / `GlassEffectContainer`. On macOS 15 the same shapes use vibrancy materials. Glass is for controls and never sits behind content: lists and text stay opaque and crisp.
- **Color.** A neutral canvas, one brand accent, and a palette of eight category hues (Apps, Documents, Media, Developer, Installers & archives, Caches, System, Cloud) defined as asset-catalog colors with light, dark and increased-contrast variants and checked for color-blind separation. Safety chips pair color with an icon and a label: *Rebuilds automatically* (green, `arrow.clockwise`), *Review* (blue, `eye`), *Expert* (orange, `exclamationmark.triangle`).
- **Typography.** SF Pro throughout. Hero numbers use SF Pro Rounded semibold with `monospacedDigit()` and `contentTransition(.numericText())`, so totals roll smoothly as results stream in.
- **Iconography.** SF Symbols with hierarchical and palette rendering, and symbol effects (a pulse while scanning, a replace transition on state changes). Files and apps show real Quick Look thumbnails and icons.
- **Space and shape.** An 8-point grid, generous whitespace, continuous corner radii, and shadows only on floating layers.
- **Illustration.** Empty and success states are built from SF Symbols and gradients with subtle motion, so they're light, localizable and themeable.
- **App icon.** A layered icon made in Icon Composer for Liquid Glass on macOS 26+, with a classic rendition for macOS 15.

Design tokens live in `DesignSystem` as Swift (the source of truth) and are mirrored in `Design/tokens.json` for designers.

| Token group | Examples |
|---|---|
| Spacing | `xxs` 2, `xs` 4, `s` 8, `m` 12, `l` 16, `xl` 24, `xxl` 32, `hero` 48 |
| Radius | `control` 6, `card` 12, `panel` 18, `capsule` |
| Type | `hero` (Rounded 44 semibold), `metric` (Rounded 22), `title`, `body`, `caption`, `mono` |
| Color | `canvas`, `surface`, `accent`, `category.*`, `safety.*`, `chart.*` |
| Motion | `snappy` (selection), `smooth` (navigation), `bouncy` (celebration), `reveal` 0.22 s, `cap` 1.2 s |

### 11.3 Information architecture

The sidebar grows as releases add sections; R1 shows only Overview, Explore and History. Each area declares its own sections in its file (§4.5).

- **Overview**
- **Explore:** Space Lens · Largest Items · Downloads & Installers · Large & Old · Screenshots & Media · Duplicates · Similar Photos
- **Clean:** Caches & Logs · Developer · Browsers & Privacy · Trash · Device Backups · Mail & Messages
- **Apps:** Applications · Leftovers · Updates · Startup Items · Extensions
- **System:** System Data · Snapshots · Maintenance · Monitor
- **History**

The window is a `NavigationSplitView` (sidebar, content, inspector) with a unified toolbar that holds the scope picker, search and the Tray button. It supports full screen, has a minimum size of 960 × 640, and can open extra windows for other volumes through `WindowGroup(for:)`. Settings has its own window, which includes the Access Center.

Navigation is a typed `Route` enum, so notifications, the menu bar, Shortcuts, Finder Services and the CLI can all deep-link (`raker://explore?path=…`, `raker://apps/uninstall?bundle=…`, `raker://history/<plan>`). A **command palette** (⌘K) jumps to any section, runs actions ("Scan Downloads", "Empty Trash"), and searches the last scan's items and apps.

### 11.4 Overview: the live disk ring

```text
┌──────────────────────────────────────────────────────────────────────────────────┐
│  o o o   Overview          [ Downloads v ]      Search     ( Tray 0 B )          │
├─────────────────────┬────────────────────────────────────────────────────────────┤
│                     │                                                            │
│ Overview            │         ╭────────────────╮       Macintosh HD              │
│                     │       ╭─╯ Installers 62% ╰─╮     582 GB available          │
│ EXPLORE             │       │                    │     +6.2 GB since Nov 15      │
│   Largest items     │       │      23.4 GB       │                               │
│   Downloads         │       │    in Downloads    │     ( Scan again )            │
│   Large & old       │       ╰─╮ Archives  Media╭─╯                               │
│   Duplicates        │         ╰────────────────╯                                 │
│                     │                                                            │
│ HISTORY             │  ┌ Installers ───────┐ ┌ Duplicates ───────┐ ┌ Old ─────┐  │
│   Receipts          │  │ 14.6 GB, 41 files │ │ 3.1 GB, 214 sets  │ │ 6.0 GB   │  │
│                     │  │ app is installed  │ │ keep one per set  │ │ > 1 year │  │
│                     │  └───────────────────┘ └───────────────────┘ └──────────┘  │
│ Later releases add  │                                                            │
│ CLEAN, APPS, SYSTEM │                ╭──────────────────────────╮                │
│                     │                │ Tray: 0 items     Review │                │
│                     │                ╰──────────────────────────╯                │
└─────────────────────┴────────────────────────────────────────────────────────────┘
```

- **Ring.** Segments are the categories in the current scope, sized by allocated bytes. They grow with springs as findings stream in. Inaccessible areas are hatched and purgeable space is translucent. Kinds count as Largest Items lists them (`StorageKindClassifier.summary`): a file by its name, and an app, a developer folder or another package (a Photos library, a sparse bundle, a virtual machine) as one item; hidden items count too. While a scan runs, the scan counts each kind's bytes as it reads folders (`ScanEngine.scan(_:tallyingKinds:)`), so the segments fill in; scanning a folder again fills toward its last total. Locations the scan couldn't read are a hatched sliver, since their size is unknown; clicking it lists them with the way to allow each.
- **Hover and click.** Hovering shows a glass card with the top three contributors; clicking opens Explore filtered to that category. The card gives the kind's size, its share and its three largest items, the first three rows Largest Items then lists for that kind with hidden items shown. Legend rows open the same list, and hovering one brings its segment forward.
- **Center.** Available space and the change since the last scan, with rolling digits. Raker keeps the free space at the end of the last scan of each volume; the header compares the space now with the previous scan of that volume.
- **Scan button.** On macOS 26+, glass morphing in a `GlassEffectContainer` turns "Scan" into a progress capsule and then into "Review 19 GB".
- **Reclaim moment.** After a cleanup, the freed segments dissolve into the available arc through a Metal shader effect lasting about a second. With Reduce Motion on, it's a crossfade.
- **How it's built.** `RingLayout` (pure Swift, unit-tested) computes geometry off the main thread, a SwiftUI `Canvas` draws it, and SwiftUI's Metal shader modifiers (`colorEffect`, `layerEffect`) add the sheen and the dissolve.

### 11.5 Explore: largest items and Space Lens

- **Two synchronized views of one tree.** The ranked list is the default because it stays useful when a folder holds thousands of small files (`features.md`). Space Lens is one keystroke away and keeps the same selection.
- **List.** A `Table` with inline proportional bars, thumbnails, kind, last opened and download source, plus a breadcrumb path bar. ⌘↑ and ⌘↓ move up and down the tree, Space opens Quick Look, and Delete stages the item in the Tray. Columns sort; the rows are always the folder's 500 largest items. Filters for name, kind, size and age (`SpaceIndex/TreeFilter.swift`) list matches from every folder below the one shown, with each match's folder under its name; opening a folder from the matches shows that folder. Kinds are the Overview's, counted the same way: an app, a developer folder or another package (a Photos library, a sparse bundle, a virtual machine) is one item, never looked inside unless package contents are asked for. Hidden items (names starting with a dot, and folders Finder hides, such as Library) are listed and searched only on request, and the list says how many it leaves out and how much they take. Space Lens always maps everything.
- **Space Lens.** A sunburst that shows up to five rings; slivers under half a degree merge into "smaller items". The alternative layout (⌥⌘L) is a squarified treemap three levels deep: each folder's items sit inside its tile below a strip with its name, and items under 100 square points merge into one "smaller items" tile. Clicking zooms, the rings with an arc-morphing animation (interpolated angles and radii, about 350 ms) and the tiles sliding to their new places. Beside the lens, or under it in a narrow window, is a list of the folder's items, largest first, each with the lens's color: hovering a segment or tile lights up the row it belongs to and scrolls to it, and hovering a row lights up its item and everything inside it, as hovering a segment does. Segments can be colored by top-level folder, by age (the *Age lens* paints long-untouched data in cool tones) or by safety, five bands that always show with a symbol and a name: *Rebuilds automatically*, *Review first*, *Managed by an app*, *Synced* and *Protected*. Data apps manage, and a folder holding some, is never colored as rebuilding itself. A segment, tile or row drags to the Tray when the safety policy lets the person choose it and it isn't synced, a symlink, or a folder holding something they excluded or locked; the Tray checks it again and asks first for data an app manages, as Add to Tray does. Largest Items shows the Tray even while it's empty, as a place to drop on.
- **Safety colors** (`ScanEngine/ItemSafety.swift`). `ItemSafetyClassifier` reads, for each item, the safety policy with the person's rules, its cloud status, the library packages the scan holds (one pass over the tree finds the folders holding a Photos library or another package an app manages, which only the tree can tell), and the rule pack. Only the rule target nearest the item counts, as the rule would find it: names a target leaves out, a minimum age and the owner all apply, a tie goes to the more careful rule, and a folder never counts when a more careful rule finds something inside it. It reads metadata from disk, so the lens works it out off the main thread for the items on screen, and an item is neither colored nor dragged until then.
- **How it's built.** `SunburstLayout` and `TreemapLayout` are pure and tested. They lay out from the scan's tree on the main thread: once per folder for the rings, and once per folder and size for the treemap, with each folder's items sorted once per scan (`SpaceLensModel`). Segments and tiles are SwiftUI shapes: a scan of this Mac's home folder (434,838 items) drew 342 segments and, at 900 × 620 points, 164 tiles, so a `Canvas` or Metal renderer (spike S7) would only matter at thousands. One hover tracker per layout finds the item under the pointer: by polar coordinates on the rings, and the innermost tile on the treemap. For VoiceOver, segments and tiles are accessibility elements ("Movies, 128 GB, 31 percent, Review first"), and the list is the primary accessible representation.

### 11.6 Review: one surface for every decision

```text
┌──────────────────────────────────────────────────────────────────────────────────────────────┐
│  Review · Downloads              3 of 57 selected · 13.5 GB      ( Clean... )                │
├──────────────────────┬─────────────────────────────────────────────┬─────────────────────────┤
│ Installers   14.6 GB │ [x] Xcode_26.4.xip        11.2 GB ▇▇▇▇▇▇▇▇  │ ┌──────────────────────┐│
│  > App installed 13.5│     App installed · apple.com · 7 mo        │ │   thumbnail / icon   ││
│    Not installed  1.1│ [x] Docker.dmg             1.9 GB ▇▇        │ └──────────────────────┘│
│ Archives      4.2 GB │     App installed · docker.com · 1 yr       │ Docker.dmg              │
│ Media         3.9 GB │ [x] Figma-125.0.dmg      412.0 MB ▍         │ ~/Downloads/Docker.dmg  │
│ Documents     0.7 GB │     App installed · figma.com · 9 mo        │ 1.9 GB on disk          │
│                      │ [ ] Blender-4.2.dmg        1.1 GB ▇         │ Added Nov 2025          │
│                      │     App not installed · not preselected     │ From docker.com         │
│ QUICK SELECT         │                                             │                         │
│  Installers of apps  │ Quick select picks installers whose app     │ Why it's here           │
│  already installed   │ is already installed. Personal files are    │  Disk image of an app   │
│  Older than 1 year   │ never preselected.                          │  you already installed  │
│                      │                                             │ If removed              │
│                      │                                             │  Download it again      │
│                      │                                             │  from docker.com        │
│                      │                                             │ Goes to: Trash          │
│                      │                                             │                         │
│                      │                                             │ (Reveal) (Quick Look)   │
│                      │                                             │ (Exclude)  (Lock)       │
├──────────────────────┴─────────────────────────────────────────────┴─────────────────────────┤
│  Space Quick Look   Delete Mark   Cmd-Delete Clean   E Exclude      ╭ Tray 3 · 13.5 GB ╮     │
└──────────────────────────────────────────────────────────────────────────────────────────────┘
```

- **Shared by every feature.** Downloads, large files, duplicates, caches and app leftovers all use `ReviewKit`.
- **Three columns.** Groups (by category, rule or app) · items (checkbox, icon, name, size bar, safety and reason chips) · inspector (thumbnail, full path, logical, allocated and reclaimable size, dates, *Why it's here*, *If removed*, destination, evidence such as the rule ID or download source, and Reveal, Quick Look, Exclude and Lock).
- **Visible selection rules.** The header says what was preselected and why. Personal files never are.
- **Bulk tools.** Select by rule, age or kind, or invert the selection. For duplicates, a which-copy-stays picker previews its effect on every set, with ★ marking the copy that stays. Downloads and Large & Old group their rows by kind (Downloads by the Overview's kinds, Large & Old by the kinds it narrows to), each group with a checkbox; Select › a kind › an age (such as Archives › Not Opened for a Year) adds to what's checked, and Invert Selection flips it. Bulk choices (`AppShell/BulkSelection.swift`) never take a synced item, data an app manages or the copy of a duplicate that stays; those keep their state and are checked one by one.
- **Keyboard.** ↑ and ↓ move, Space opens Quick Look, Delete stages, ⌘Delete cleans, E excludes and L locks.

### 11.7 The Tray

- A floating glass capsule at the bottom of the window collects items from anywhere: list rows, Space Lens segments, duplicate sets. Items fly into it with a matched-geometry animation. Rows of Downloads, Large & Old and Caches drag onto it and stage as checking them would; a synced item is refused, and data an app manages asks first.
- It shows the item count, selected size and reclaimable size, persists across sections and relaunches, and re-validates staged items when the app reopens.
- It is the one selection behind every list: checking an item anywhere stages it, and each section's checkboxes show what's staged from it. Staged duplicates always name their set's current kept copy, and the kept copy is never staged. Excluding or locking an item takes it out, and so does excluding or locking something inside a staged folder. No list puts in what the safety policy refuses, such as a folder holding something the person keeps (`AppModel.mayStage`), and the inspector says why ("It holds “.env”, which you excluded"). The Tray is stored in the database, and on launch the executor's pre-flight checks drop items that changed, disappeared or were excluded while Raker was closed.
- Clicking it opens the review sheet, and Clean starts the confirmation. With permanent deletion on, the capsule and the review sheet say how many staged items it deletes. On Force Touch trackpads, dropping an item into it gives a haptic tick (`NSHapticFeedbackManager`).

### 11.8 Confirmation and receipt

```text
┌──────────────────────────────────────────────────────────────────────┐
│                                                                      │
│  Cleanup receipt                          Nov 22, 2026  14:05        │
│                                                                      │
│  Selected                       18.6 GB    61 items                  │
│  Moved to the Trash             12.1 GB    48 items   ( Put Back )   │
│  Deleted permanently             6.1 GB    11 items   can't restore  │
│  Skipped                         0.4 GB     2 items   Slack is open  │
│  Failed                             0 B     0 items                  │
│  ────────────────────────────────────────────────────────────────    │
│  Free space        561.2 GB  ->  566.9 GB     observed +5.7 GB       │
│  Up to 12.1 GB more after the Trash is emptied ( Empty Trash )       │
│  Local snapshots can delay part of the gain.  ( Why? )               │
│                                                                      │
│  ( Export receipt )                                    ( Done )      │
└──────────────────────────────────────────────────────────────────────┘
```

- **Confirmation sheet,** grouped by destination: moved to the Trash, deleted permanently (only items a rule marks as rebuilding themselves, and only with Settings › Cleanup on; shown with their count and the space they free at once, and confirmed once more in a dialog that names the count and also offers to move everything to the Trash instead), moved to a folder, needs administrator approval. It also lists apps that must quit and any warnings.
- **Progress** per group, with a live freed-space counter.
- **Receipt** (`features.md`): moved to the Trash (can be put back), deleted permanently (can't be restored), skipped and failed, each expandable with reasons; free space before and after, labeled as observed; "Empty Trash" when that would free more, which asks first and says it's permanent (§8.6), then shows the free space right after emptying as the second reading, labeled observed; footnotes about snapshots or clones only when they apply (the snapshot note when local snapshots may hold space, with Why? opening System › Snapshots); Restore all, which asks for another name or folder for an item whose place is taken; Export as text or PDF.

### 11.9 What grew

- A Swift Charts timeline of used space, annotated with cleanups and sudden growth.
- A "since last scan" list of the folders that grew most, each with a sparkline, that opens Explore at that folder. "Tell me if this grows again" creates an alert. **Built so far:** the bell beside a folder sets one 1, 5, 10 or 50 GB over its size, and What Grew lists the alerts and the schedule that checks them (§10.7).
- **Grow-back in History:** each receipt says how much of what it removed for good has come back (moved to the Trash or deleted, and not put back). It's the size the newest saved scan since the cleanup, of a folder holding each item, recorded where the item was (`SavedScansModel.growBack`), "as of" that scan. Saved scans keep items of their threshold and up, so an item under it counts as not there, and an item no later saved scan holds is named as such.

### 11.10 Uninstaller

```text
┌────────────────────────────────────────────────────────────────────────┐
│                                                                        │
│  [icon]  Slack 4.46   Direct download   Universal                      │
│          Last opened 3 months ago   App 512 MB + data 1.3 GB           │
│                                                                        │
│  [x] Application   /Applications/Slack.app           512 MB  High      │
│  [x] App data      ~/Library/Application Support/S…  1.1 GB  High      │
│  [x] Caches        ~/Library/Caches/com.tinyspeck…   164 MB  High      │
│  [x] Preferences   ~/Library/Preferences/com.tiny…     4 KB  High      │
│  [x] Containers    ~/Library/Group Containers/…       38 MB  High      │
│  [ ] Shared folder ~/Library/Application Support/…    12 MB  Low       │
│                                                                        │
│  Evidence: bundle ID, team ID, app group, Homebrew zap list            │
│  Low-confidence matches are never preselected.                         │
│                                                                        │
│  ( Reset instead )             ( Cancel )   ( Uninstall 1.8 GB )       │
└────────────────────────────────────────────────────────────────────────┘
```

- An app gallery (grid or list) with size, last opened, source and architecture badges ("Intel only: needs Rosetta").
- Dropping an app on the window or the Dock icon opens a focused sheet: the app in the center, its files grouped by location with confidence chips. Actions: Uninstall, Reset, or Remove leftovers only. **Built so far:** an app dropped on Applications opens there, selected with its files, wherever it is; the Dock icon is still to come.
- The Trash watcher's notification ("Slack moved to Trash. Review 1.3 GB of leftovers?") opens the same sheet. **Built so far:** it opens Leftovers on that app's files.
- Notifications carry where their click leads as a value (`SystemKit`'s `NotificationRoute`), which the app opens with `AppModel.follow(_:)`, so a new alert adds a route and its handling, never a change to the app delegate.

### 11.11 Menu-bar companion

```text
┌───────────────────────────────────────┐
│ Macintosh HD                          │
│ ( ring )  582 GB available            │
│           ▁▂▂▃▃▅▆  +6.2 GB in 7 days  │
│                                       │
│ Trash            4.3 GB   ( Empty )   │
│ Downloads       23.4 GB   ( Review )  │
│ Alert below     [ 50 GB v ]           │
│ ───────────────────────────────────── │
│ ( Open Raker )           ( Scan now ) │
└───────────────────────────────────────┘
```

A compact glass panel with a mini ring, available space, a 7-day sparkline, Trash size, quick actions and the alert threshold. R4 adds CPU, memory pressure, network and battery cards, sampled only while the panel is open. The Trash row is read when the panel opens and its Empty asks first in the panel itself, naming the count and the size and saying it's permanent; closing the panel answers no (`docs/storage-monitor.md`).

### 11.12 First run and the Access Center

- **At most three screens:** Welcome (free for personal use, no telemetry, nothing removed without your review) → choose what to scan first (Downloads is selected) → the live scan. Other permissions wait until a feature needs them.
- **Access Center:** one card per protected area with its state, what it unlocks, and a guide for the user's macOS version (for scoped Full Disk Access on 27.3, which folders and apps to choose for which features). A new grant is detected automatically and confirmed with a small animation.
- **Contextual tips** through TipKit ("Press Space to preview"), each shown once.

### 11.13 Motion and feedback

- **Springs:** SwiftUI's `snappy` for selection, `smooth` for navigation, and `bouncy` only for celebration.
- **Choreography:** views enter with a fade and a 0.98 → 1 scale over 220 ms; list rows stagger (at most 12); items travel into the Tray with matched geometry; Space Lens morphs arcs; counters use numeric transitions; status uses symbol effects.
- **Rules:** no animation longer than 1.2 s, every animation interruptible, and none blocks input.
- **Accessibility settings:** Reduce Motion swaps movement for opacity and turns off the dissolve; Reduce Transparency makes glass surfaces solid; Increase Contrast strengthens borders and colors.
- **Haptics** on Force Touch trackpads for snapping and dropping. **Sound** is off by default, with optional subtle cues when a scan or cleanup finishes.

### 11.14 Writing style

Plain language and concrete numbers, without fear. Every finding has a short title, a one-sentence explanation and an *If removed* line. Sizes use decimal units, as Finder does. Strings live in String Catalogs, and rule-pack strings are extracted into catalogs so translators work in one place.

### 11.15 Accessibility and localization

- VoiceOver labels everywhere. Custom visualizations expose accessibility elements, and charts provide audio-graph descriptors.
- Complete keyboard control with visible focus, and every command available in the menu bar with its shortcut.
- System text styles, so text follows the user's text-size settings; layouts are checked with large text.
- Text contrast meets WCAG AA, and color is never the only signal.
- Right-to-left layouts and pseudo-localization are covered by snapshot tests.

### 11.16 UI technical architecture

- **Feature models.** Each screen has a `@MainActor @Observable` model that owns view state and async tasks and exposes intents (`scan()`, `apply(strategy:)`, `stage(_:)`). Views stay declarative and thin. Data flows one way: view → intent → model → engine → model state → view. Today the first screens share `AppModel`, with each area's part in its own file, and later screens get models of their own (§4.5).
- **Dependencies** are injected through the SwiftUI environment as one `Dependencies` value with live, preview and test variants. App-wide state (scope, Tray, access map, router) lives in an `AppModel`.
- **No architecture framework.** Plain SwiftUI and Observation keep the number of concepts low for contributors.
- **Streaming.** Engines emit `AsyncStream` events. Models coalesce them to at most 15 updates a second and animate only discrete changes.
- **Visualization pipeline.** Immutable snapshot → layout off the main thread (cached) → drawing on the main thread. The main thread draws; it never computes layouts.
- **Large lists.** SwiftUI `Table` for up to tens of thousands of rows, and an `NSTableView` or `NSOutlineView` wrapper where benchmarks call for it (spike S8). Rows are light structs with preformatted strings.
- **Thumbnails and icons.** `QLThumbnailGenerator` requests are cancelled when rows scroll away. Icons are cached by bundle ID and content type, and the caches shrink under memory pressure.
- **Previews and gallery.** Every component has previews with fake data, and a debug-only Design Gallery window shows every component in every state: light, dark, glass and fallback, right-to-left, large text.
- **Visual regression.** Snapshot tests of components and key screens in light and dark, in macOS 15 and macOS 26 styles.

### 11.17 Definition of done for a screen

- Correct in light, dark, Increase Contrast, Reduce Transparency, Reduce Motion and a right-to-left pseudo-locale.
- Fully keyboard-operable with VoiceOver labels, and no truncation at 960 × 640.
- Progress always says what's happening and can be cancelled.
- Every destructive action is previewed and confirmed, and is either reversible or labeled permanent.
- 120 Hz scrolling and animation on ProMotion displays, with no main-thread stall over 8 ms in the screen's main flow.
- Copy reviewed for plain language; every finding explains itself.
- High-fidelity mockups for R1 screens are agreed before implementation, in `Design/` or as SwiftUI previews.

---

## 12. Concurrency and performance

- **Swift 6 language mode** with complete concurrency checking from the first commit.
- **Isolation.** UI models are `@MainActor`. Engines are `Sendable`, and those with mutable state are actors (`ScanSession`, `Journal`). Filesystem workers are plain threads that use `Mutex` and `Atomic`.
- **Cancellation** is structured: cancelling a task stops traversal or hashing within one batch.
- **Backpressure.** Bounded buffers sit between the walker and its consumers, and the UI receives aggregated snapshots, never individual entries.
- **Quality of service.** User-initiated for foreground scans, utility for scheduled ones, background for index upkeep and update checks. Scheduled work pauses in Low Power Mode or when the thermal state reaches `serious`. **Built so far:** scheduled scans read with utility threads, and wait or stop as that says (§10.7).
- **I/O hygiene.** Hashing uses large sequential reads, `F_NOCACHE`, bounded parallelism per device, and disabled dataless materialization.
- **Memory.** The tree is stored as struct-of-arrays with a name arena and 32-bit indices, targeting 64 bytes or less per node plus name bytes. In menu-bar mode, scan detail is saved and dropped.
- **Instrumentation.** `OSSignposter` intervals around scan phases, hashing, layout and rendering; benchmarks fail on regressions.

---

## 13. Persistence and data

| Data | Store | Location |
|---|---|---|
| Preferences, including the storage monitor's settings | `UserDefaults` | the app's domain |
| History, journal, receipts, exclusions, locked originals, the Tray, snapshot index, storage monitor readings, app metadata, update cache | SQLite through GRDB (WAL, migrations) | `~/Library/Application Support/<bundle-id>/raker.sqlite` |
| Disk-tree snapshots | versioned binary files, LZFSE-compressed | `~/Library/Application Support/<bundle-id>/Snapshots/<volume-uuid or unknown>/<snapshot-uuid>.rks` |
| Rule packs | signed JSON | `~/Library/Application Support/<bundle-id>/Rules/`, plus the bundled baseline |
| Thumbnails and icons | disposable | `~/Library/Caches/<bundle-id>/` |
| Logs | unified logging | subsystem `<bundle-id>` |
| Data shared with widgets (later) | app group container | `<team-id>.<bundle-id>` |

- Exclusions apply at scan time (folders aren't walked) and when building findings. `SafetyPolicy` enforces locked originals.
- Migrations use GRDB's `DatabaseMigrator`, and snapshot files carry a versioned header.
- Each snapshot format version has frozen file types (version 1: `SnapshotFileV1`), separate from the app's model, and a version 1 file in the tests must always read back. The snapshot index is a STRICT table of scalar columns with CHECK constraints (migration v6). It decides which snapshots exist: a file is written under a temporary name, flushed with `F_FULLFSYNC` and renamed into place before its row is inserted, it's removed again if the row fails, and files without a row are removed when the store opens. A row that can't be read is listed as unreadable and can still be removed.
- The storage monitor's readings are a STRICT table of scalar columns with CHECK constraints too (migration v7): the first reading of each hour per volume, kept for 7 days. Its settings, and what it remembers of the last notification, are preferences.
- Emptying a Trash and restoring elsewhere add three STRICT tables of scalar columns with CHECK constraints and foreign keys (migration v9), and change no table from before: `trashEmptying`, one row per emptying, saved before anything is deleted, with the free space before and after, each reading whole or absent; `emptiedTrashItem`, the cleanup items whose entries expired with it; and `restoredElsewhere`, where an item was put back when that wasn't its original path.
- Root operations add one STRICT table of scalar columns with CHECK constraints (migration v10) and change no table from before: `rootAction`, one row per action that isn't a cleanup's item (forgetting a receipt, booting out a daemon, flushing DNS, reindexing Spotlight), saved as interrupted before it runs, with the cleanup it was part of, if any. Items root operations move to the Trash are a cleanup's items. Commands that change nothing open the database read-only, without migrating it (`AppDatabase.openReadOnly`).
- Settings → Privacy offers "Delete all Raker data". Raker can also uninstall itself completely: unregister the helper and login item, remove its data, and move itself to the Trash.

---

## 14. Security and privacy

### 14.1 Threat model

| Threat | Example | Mitigations |
|---|---|---|
| A bug or bad rule removes user data | an overly broad pattern | the layers in §8.1, Trash first, fixtures, canary suite, beta channel for rules, kill switch |
| A tampered rule pack | a modified file on the download host | Ed25519 signatures with pinned keys; rules can't run commands; root confinement; `SafetyPolicy` in both app and helper |
| Privilege escalation through root operations | a crafted path or command line reaching root | no resident root service: root only through `sudo` or macOS's administrator prompt, for one command, and only around each operation; fixed allow-lists checked twice, `.` and `..` refused, the way opened without following symlinks, SIP-protected and locked items refused; argument lists, never a shell; the journal stays the person's (§9.4) |
| Symlink and race attacks | a cache folder swapped for a link to a system folder | `O_NOFOLLOW`, `openat`/`unlinkat`, identity re-checks, no mount crossing |
| A tampered update | a modified appcast | Sparkle EdDSA signatures, Apple notarization, code-signature validation, HTTPS |
| Code injection | `DYLD` environment injection | hardened runtime with library validation, and no exception entitlements |
| Dependency supply chain | a malicious package release | few runtime dependencies, each kept in `Packages/Vendor/` at a fixed release and moved to a new one only by hand, after review (§17) |
| Privacy leaks | telemetry, or file paths in logs | no telemetry; paths logged with `privacy: .private`; diagnostic reports reviewed by the user before sharing |
| Revealing installed apps | update checks | third-party update checks are opt-in and disclosed |

### 14.2 Network endpoints (complete list)

| Endpoint | Purpose | Default | Sends |
|---|---|---|---|
| GitHub Releases and Pages (appcast) | Raker updates through Sparkle | on; can be turned off | app and macOS version (Sparkle's optional system profiling stays off) |
| GitHub Pages (rule packs) | rule updates | on; can be turned off | nothing beyond the HTTPS request |
| Each app's Sparkle feed | third-party update checks | off until enabled | one request per app |
| `itunes.apple.com/lookup` | App Store versions | off until enabled | bundle IDs |
| `formulae.brew.sh` | Homebrew cask versions | off until enabled | nothing beyond the HTTPS request |

An **Offline** switch disables all of them.

### 14.3 Entitlements and security process

- The app runs with the hardened runtime, without the App Sandbox, and with no exception entitlements. The Apple Events entitlement is added only if spike S1 makes Finder automation necessary. Widgets (later) are sandboxed and use an app group.
- `SECURITY.md` describes private vulnerability reporting through GitHub Security Advisories. Releases are signed and notarized, and each comes with an SPDX software bill of materials exported from GitHub's dependency graph.

---

## 15. Dependencies

Adding a runtime dependency requires an ADR.

| Package | Purpose | License | Ships in the app |
|---|---|---|---|
| Sparkle 2 | app updates | MIT | yes |
| GRDB.swift | SQLite | MIT | yes |
| swift-collections | deques, heaps, ordered collections | Apache-2.0 | yes |
| swift-async-algorithms | throttling, channels | Apache-2.0 | yes |
| swift-argument-parser | the CLI | Apache-2.0 | yes, in the CLI |
| Yams | YAML parsing in the rule compiler | MIT | no |
| swift-snapshot-testing | visual regression tests | MIT | no |
| package-benchmark | performance tests | Apache-2.0 | no |

Everything else comes from Apple: CryptoKit (Ed25519, SHA-256), Vision, Quick Look Thumbnailing, Swift Charts, ServiceManagement, Security, Compression, OSLog, App Intents, WidgetKit, UserNotifications and TipKit.

Of the packages above, GRDB.swift and swift-argument-parser are in use today. Both are kept in the repository under `Packages/Vendor/` (§17), so nothing is fetched to build Raker.

---

## 16. Testing

Engines take an injected `Environment` (home folder, per-user cache and temp folders, user ID), so no test touches the real home folder.

| Level | Tools | Focus |
|---|---|---|
| Unit | Swift Testing | domain types, rule matching, size accounting, which-copy-stays strategies, layouts, snapshot diffs |
| Filesystem integration | Swift Testing with temporary folders | the walker on fixture trees: symlinks, hard links, clones (`clonefile`), sparse files, read-only folders, immutable flags, NFC and NFD names, deep nesting, a synthetic 1-million-entry tree |
| Safety | property-based tests, canary suite | path canonicalization fuzzing, and a fake home with canary files (Documents, Keychains, Photos library) that must survive every rule pack and every plan generator |
| Rules | `raker-rules test` | positive and negative fixtures for every rule |
| Root operations | Swift Testing on a folder that stands in for the disk | the allow-lists and their refusals in every spelling; symlinks on the way, SIP-protected and locked items, the journal and privileges; the app's hand-off through a fake administrator |
| UI | snapshot tests, XCUITest smoke tests | components in every appearance, and R1 flows end to end in a temporary home |
| Performance | package-benchmark, XCTest metrics | walker throughput, hashing MB/s, layout time, memory per node, with thresholds |
| Compatibility | a manual matrix | macOS 15, 26 and 27 (including 27.3), on Apple silicon and Intel (macOS 15 and 26) |

A dry-run mode (a developer setting in the app, and `raker clean --dry-run`) builds and validates a plan without executing it. Both the app and the rules have beta channels.

Emptying the Trash and putting items back are tested only on temporary folders that play a home folder's `.Trash` and a volume's `.Trashes/<uid>`: an item swapped for another or changed since the listing, a symlink pointing outside, an item trashed after the listing, a cleanup running, a Trash folder replaced or turned into a symlink, a restore holding the Trash, a locked file, a journal that fails, and a name already taken where an item goes back. The app's side is tested the same way, with the app model's Trash pointed at those folders (`TrashModelTests`): asking before emptying, Cancel and a closed panel answering no, a yes that counts once and only for what was counted, the receipt's second reading, Put Back's questions, and both export formats, read back with PDFKit. Mail's Trash is measured in a fixture home (`MailTrashTests`). No test reads or changes the real Trash or the real Mail data, and `raker trash` is run only with `--help`.

A scan of the whole startup disk is tested on a folder laid out like one (`WholeDiskTests`, `StartupDiskTests`): its System/Volumes/Data plays the Data volume, and links at its root stand in for firmlinks, since both make one folder reachable from two places. The tests check that each folder is counted once, where the root shows it; that nothing of the root's own System and usr, standing for the sealed volume, is read; that macOS and the other volumes, given as macOS would report them, are one item each at paths that exist; that a volume mounted where the walk goes is sized there; and that each gap is named where the tree shows it. The only test of the real disk asks its volumes what they use, and opens nothing on them.

Uninstalling is tested the same way: Homebrew's Caskroom, the apps and the home folder are fixtures, apps quit through a fake, launchctl is a fake that records its arguments, and the Trash watcher gets a fake event stream, plus one run on FSEvents in a folder that plays the Trash. No test quits a real app, unloads a real agent or watches the real Trash. The parts an app installed for every user and its package receipts are found in folders standing in for /Library's (`ForAllUsersTests`) with canned pkgutil output; forgetting receipts runs through a stand-in administrator, which checks it gets exactly the IDs asked about. Witnesses are tested on their own (`WitnessTests`): a folder whose witness no longer holds, or that carries one no check knows, stays where it is; a backup Finder wrote into after it was staged, its folder's date put back, and a launch job's property list rewritten at the same size and date, each stay when the Tray is cleaned.

Root operations are tested without root (`RootAllowListTests`, `RootOperationsTests`, `RootActionsTests`, `AdministratorTests`, `RootActionJournalTests`). The allow-lists are pure, so every refusal is checked from the path alone: /System, /usr, /bin, /sbin, /private/var/db and /Library/Apple through /System/Volumes/Data, /var, case, Unicode and repeated separators, `.` and `..`, the allow-listed folders themselves, and Apple's daemons and helpers. Removing, restoring and measuring run on a folder that stands in for the disk (`RootFileSystem(standingInAt:)`), with its Library/Caches playing /Library/Caches and its Users/alex/.Trash the person's Trash, and with privileges that only say when root was asked for, so the tests check that items are checked and moved as root and the journal is written only as the person. System Integrity Protection can't be set by a test, so a stand-in marks items as protected; locks are real immutable flags. pkgutil and launchctl answer from canned output through a fake runner that records every command. The app's hand-off runs through a fake administrator that does what `raker root remove` does on the stand-in disk, and the prompt's script is run once for real without administrator privileges, with printf in place of raker, to check that every argument reaches the command exactly. The real disk can't be acted on unless the process really is root, which no test is. No test runs sudo, asks for a password, or touches a real system folder or the real Trash. Putting a cleanup back into system folders from the app runs the same way (`PutBackThroughAdministratorTests`): a fake administrator does what `raker root restore` does on a stand-in disk, and the person is given a user ID that owns nothing there, so the stand-in's items count as root's.

System Data is explained from measurements a test puts together by hand, checking that the parts and what's not attributed add up to the total, that a place counts once wherever places nest, volumes included, that a clone counts with what it's a clone of, and how root's measurements are taken in (`SystemDataExplainerTests`); and on a folder laid out as a disk, with an unreadable folder and a real APFS clone. The screen's measuring as root runs through a fake administrator with canned `raker root measure --json` output (`SystemDataModelTests`). Local snapshots are parsed from canned `tmutil` output, every macOS version's heading included (`LocalSnapshotsTests`).

Today `make test` runs RakerKit's Swift Testing suites, on the Mac that builds Raker; there's no CI.

---

## 17. Build and install

Raker is a personal app: it's built from source on the Mac that runs it, and nothing is released or published. There's no CI. Building, testing and installing all happen on that Mac, with nothing fetched.

- **Toolchain.** The Command Line Tools with Swift 6.4 and the newest macOS SDK they have (27.2 in December 2026); Xcode isn't needed. All the code is one Swift package, `Packages/RakerKit`, built with SwiftPM.
- **Dependencies.** GRDB.swift 7.12.0 and swift-argument-parser 1.8.2 are kept in `Packages/Vendor/`, and `Package.swift` names them by path, so a clone builds and tests with the network off and there's no `Package.resolved`. `Packages/Vendor/README.md` says what each keeps and how to move one to a new release.
- **Signing.** Every build is signed with the same local identity: the self-signed "Raker Development" certificate that `Scripts/setup-dev-signing.sh` creates once, in a keychain of its own in `~/Library/Developer/Raker`. Privacy grants such as Full Disk Access are tied to the code signature, and an ad-hoc signature is new on every build, so without the stable identity macOS would ask again after each rebuild. Nothing is notarized, and signing contacts no timestamp server.
- **Identity.** The bundle ID is `app.raker.dev` and the version 0.0.1, for every build.

| Command | What it does |
|---|---|
| `make app` | Builds `build/Raker.app` for this Mac: the app and its embedded CLI, optimized and signed (`Scripts/package-app.sh`) |
| `make install` | Builds the app, quits Raker if it's open, replaces `/Applications/Raker.app` and opens it (`Scripts/install.sh`) |
| `make test` | Runs every RakerKit test suite (`Scripts/test.sh`) |
| `make check` | Checks that the scripts parse |

### 17.1 Packaging

`Scripts/package-app.sh` builds the app and its embedded CLI with SwiftPM for this Mac's architecture, copies the rule engine's and GRDB's resource bundles and no other bundle from the build folder, signs the CLI before the app, validates the bundle, runs the CLI's help as a smoke check, and fails if a test target's bundle, such as PersistenceTests' fixtures, is in the app. It replaces the previous `build/Raker.app` only after those checks pass. The Xcode project isn't needed for this bundle; the helper and widget targets are later work.

The app and the CLI are linked with the newest macOS SDK the Command Line Tools have (`Scripts/common.sh`; `RAKER_SDK=<path>` picks another), and the build fails unless each records that SDK's version (`vtool -show-build`). A binary records the SDK it was linked with, and macOS gives it the behaviour of its frameworks for that SDK. SwiftPM's default build system links without telling clang the SDK, so until December 2026 both recorded macOS 15.0, their deployment target, and macOS kept the older behaviour for them, such as the compact controls of macOS 15 in place of macOS 26's design. `Scripts/benchmark.py` builds the CLI with the same flags, so the two share one release build.

```sh
# A debug build of the app, opened; setup-dev-signing.sh provides the stable local identity.
Scripts/run-dev-app.sh

# Warm-scan and tree-storage budgets on disposable trees. The machine's file cache is never purged.
Scripts/benchmark.py --files 10000 1000000 --enforce --output build/benchmarks.json
```

---

## 18. Observability and support

- Unified logging with one subsystem and a category per module (`scan`, `rules`, `clean`, `helper`, `ui`); paths are logged as private.
- Signposts for Instruments.
- **Create Diagnostic Report…** gathers app, macOS and rule versions, permission states, helper status, recent logs from `OSLogStore`, and scan statistics (counts and timings, with no file names unless the user opts in) into an archive the user reviews before sharing.
- **Report a rule problem** opens a prefilled GitHub issue with the rule ID and versions, and no paths.
- There's no crash-reporting SDK. Users can attach macOS crash reports through the diagnostic report.

---

## 19. Roadmap

Releases follow `features.md`, with changes driven by the owner's goals. Caches, temporary files, logs and developer caches move up to R1, because they're what people expect a cleaner to handle first, and the rule engine that explains them also answers "what is this?" for any location. App removal moves up to R2 for the same reason. Space Lens moves up to R2, because it's the signature visual and R1 already builds the tree it draws. R4 ships **all** of the audience-specific expansions rather than picking one, because advanced features are free.

| Milestone | Theme | Contents | Exit criteria |
|---|---|---|---|
| M0 | Foundations | repository and package skeleton; BulkWalker; SafetyPolicy; Persistence; DesignSystem tokens and Gallery; CLI as a developer harness; a build, test and install on the Mac with nothing fetched; spikes S1–S8 | the walker meets its budgets on the 1-million-entry fixture; `make install` builds, signs and installs the app from a clone with the network off; every spike has a written answer |
| R1 | Find and free (`features.md` first release) | Overview ring for folder scopes; largest items; Downloads and installers; large and old files; exact duplicates with which-copy-stays strategies; caches, temporary files, logs and developer caches through the rule engine and baseline pack; "what is this?" explanations for any location, including dot folders; ReviewKit and the Tray; Quick Look and Reveal; exclusions and locked originals; Trash, receipt, History and restore; synced-file detection; first run; Access Center basics | every point in `features.md`'s "ready to ship" checklist passes, rule fixtures are green, and every R1 screen meets the definition of done (§11.17) |
| R2 | Apps and growth (`features.md` first follow-up, plus app removal) | uninstaller with Homebrew data; leftovers; reset; Trash watcher; saved scans and What grew; menu-bar storage monitor and low-space alerts; screenshots and media; device backups; Trash across volumes; whole-disk scope with named gaps; Space Lens | uninstall accuracy measured on the 200 most-installed Homebrew casks; no data-loss reports during the beta |
| R3 | System (`features.md` next expansion) | startup items; extensions; privileged helper; System Data explainer; external and network volumes; folder comparison; iCloud Remove Download; snapshot insights; Mail and Messages insights; document versions and account remnants | helper security tests pass |
| R4 | Advanced, all free (`features.md` audience expansions) | developer storage; app updates; maintenance; browser privacy and recent items; similar and low-quality photos; system monitor cards; Homebrew list and export; Shortcuts; Finder Services; CLI 1.0 | every module meets its fixtures and the definition of done |
| Later | needs its own design | Photos library through PhotoKit; new duplicate alerts; folder rules; folder merging; expert snapshot deletion; a read-only permissions view; sensors; widgets; screen-cleaning mode | — |

<a id="readiness-audit"></a>

### M0/R1 readiness audit

The roadmap is the backlog; the open GitHub issues aren't a completeness checklist. "Implemented" below means working code. Raker is a personal app that's never released, so nothing here is a release gate: the last column is what hasn't been checked yet.

| Area | Implemented and checked | Not checked yet |
|---|---|---|
| Foundation package | Layered Swift modules, bulk walker, safety policy, SQLite stores, CLI, design tokens, a debug Design Gallery (Help menu), and `make` to build, test and install on the Mac with nothing fetched | Profiling, and more canary tests as findings warrant |
| Scan budgets | Disposable, metadata-only fixtures checked against the §6.5 budgets by `Scripts/benchmark.py`. On an Apple M5 with macOS 27.2.1, 10,000 files scan in about 0.01–0.02 s warm and 1,000,000 files (1,001,001 entries) in about 3.4 s warm. The budget checks the size tree's estimated column storage, 114,818,784 bytes for the million-file tree on every run; the whole `raker du` process peaked at about 165 MB resident, which the 150 MB budget doesn't cover | External and encrypted APFS volumes; cold-cache scans; whether the memory budget is for the tree or the whole process |
| Packaging | App, CLI, icon and resource bundles for this Mac, signed with the local identity and checked; `make install` replaces the installed app and opens it | — |
| Folder review | Overview, Largest Items, Downloads & Installers, Large & Old, Quick Look, Reveal in Finder, inspector and Tray | The screen checks below |
| Scan control | Overview, duplicate, cache, Downloads and large-file scans can be stopped, and the stop reaches their worker threads; a stopped scan never replaces complete results. Downloads names the locations it couldn't read | Privacy-denied and external-volume interruptions on real installations |
| Rules | Bundled JSON baseline pack, policy validation, explanations, app-running constraints and fixture tests; a list of data apps manage, with fixtures, that no rule may reach | YAML tooling isn't implemented; the pack built into the app is the only one |
| Duplicate safety | Local content hashing, kept-copy strategies, changed-item checks; a duplicate stays when its kept copy is inside another staged folder, however the path is spelled; a copy an app manages always stays | Adversarial and APFS clone validation on the supported volume matrix |
| Cloud safety | Known cloud folders, including the default folders of older Dropbox, OneDrive and Google Drive clients, Box and Creative Cloud; sync folders elsewhere, from Dropbox's, Syncthing's, Google Drive's and Box Sync's own records and from marker files; placeholder flags; live iCloud metadata when findings are made and again before removal. A status that can't be read counts as synced | Real iCloud Desktop & Documents and File Provider tests, including turning sync on after a scan; a moved sync folder refused on this Mac |
| Cleanup and recovery | Everything to the Trash by default; permanent deletion only for rule-marked rebuildable items, with Settings › Cleanup on (or `raker clean --permanently-delete-rebuildable`) and the count confirmed. Reviewed plans; intent saved before removal and each result committed; a journal error stops the cleanup; an item's identity is checked last and again when acting on it; interrupted results stay unknown. Restore never overwrites, never puts back a different file that took the item's name in the Trash, offers nothing while a cleanup is running, and tells missing Trash items from denied access; it can go under another name or into a chosen folder. Emptying a Trash deletes only the items listed, matched by device and inode, through the Trash folder held open, refuses while a cleanup runs, and expires the journal entries of what went | Emptying and restoring on the real Trash with Full Disk Access, from the screens wave 3A adds (G.10); killing the process between a Trash move and its record, on a signed app |
| First run and access | Welcome, Downloads or folder choice, and the Access Center | S2 and S3 across macOS versions and app-management permission states |
| Owner decisions | The bundle ID is `app.raker.dev`, for every build | None for building and using Raker; §21's license, release bundle ID and Developer Program questions matter only for a public release, which isn't planned |

The screen checks: a pass or a concrete defect for each R1 screen in light and dark appearance, Increase Contrast, Reduce Transparency, Reduce Motion, right-to-left layout, keyboard-only use and VoiceOver, at 960 × 640. The current tests and screenshots don't establish 120 Hz scrolling or the 8 ms main-thread budget; those need Instruments.

Spikes S1–S8 are still validation tasks, not proven assumptions. S4 and S5 concern the later helper and menu-bar features; S6–S8 need the volume, hardware and large-table experiments in §20.1. R2–R4 remain roadmap work.

---

## 20. Risks and validation spikes

### 20.1 Spikes (M0)

| ID | Question | Why it matters | Fallback |
|---|---|---|---|
| S1 | Without Full Disk Access, can Raker list, restore and permanently remove items it moved to the Trash? | restore in R1 | Finder automation, or asking for Trash access in context |
| S2 | How does macOS 27.3's scoped Full Disk Access behave for a cleaner: which areas can be chosen, how probes respond, what the prompt looks like? | the Access Center | conservative per-path probing and written guides |
| S3 | What does removing other developers' and root-owned app bundles require on macOS 15, 26 and 27.3 (app bundle protection, System & App Protection Override)? | the uninstaller | Finder-mediated removal, the helper for root-owned bundles, a guided permission step |
| S4 | How do privacy checks attribute an `SMAppService` daemon, and does re-registration after a Sparkle update work reliably? | helper reliability | keep the helper out of protected areas entirely |
| S5 | Can the app start directly in menu-bar mode when launched at login through `SMAppService.mainApp`? | the menu-bar experience | a launch agent that starts the app with a `--background` argument |
| S6 | What are `getattrlistbulk` throughput and private-size and clone-count support on internal, external and encrypted APFS volumes? | budgets and honest accounting | allocated size without clone awareness |
| S7 | Can `Canvas` draw a 5,000-segment sunburst at 120 Hz on an M1 and on Intel? | Space Lens | a Metal renderer |
| S8 | How does SwiftUI `Table` behave with 50,000+ rows? | large lists | an `NSTableView` wrapper |

### 20.2 Risks

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| A data-loss incident | low | severe | the §8 layers, Trash first, staged rule rollout, kill switch |
| Apple tightens privacy further (the 27.3 trend) | high | medium | per-location degradation, minimal permissions, the Access Center, testing every summer beta |
| False positives among app leftovers | medium | medium | confidence scores, Homebrew data, low confidence never preselected, in-app reporting |
| Very large disks (10 million+ files) | medium | medium | the compact tree, aggregation of tiny files, incremental rescans |
| Maintainer bandwidth | high | medium | rules as data, documentation, CI-enforced quality, few dependencies |
| Apple Developer Program cost and process | certain | low | budget USD 99 a year and build the notarization pipeline in M0 |
| Rebranded copies of the open-source app | medium | low | register the name and icon as trademarks; ship signed official builds |

---

## 21. Decisions needed from the owner

| ID | Decision | Recommendation |
|---|---|---|
| O1 | License | **Apache-2.0 with DCO sign-off.** It keeps every future option open, including an App Store or commercial edition, without a contributor license agreement. GPL-3.0 would block closed-source forks, but it's widely considered incompatible with App Store terms and would need a contributor license agreement before contributions could ever be relicensed. |
| O2 | Name and bundle ID | Keep "Raker" after a trademark search. The bundle ID needs a domain you control, for example `com.<your-domain>.raker`. |
| O3 | Apple Developer Program | Enroll before M0 ends; Developer ID, notarization and the helper all require it. |
| O4 | Minimum macOS | 15.0 (§2.5). The alternative, 14.0, adds the 2018–2019 MacBook Air, but Apple no longer patches macOS 14. |
| O5 | Space Lens in R2 | Yes (§19). |
| O6 | Third-party update checks | Opt-in (§10.4). |
| O7 | Brand | A designer sets the accent color, icon direction and illustration style before the R1 interface freeze. |
| O8 | Localization at launch | English first, with community translation (Weblate or Crowdin) open from R1. |

### Next steps after approval

1. Record the decisions above as ADRs in `docs/adr/`.
2. Install Xcode 27, enroll in the Apple Developer Program, and reserve the bundle ID.
3. Start M0: the package skeleton, BulkWalker with benchmarks, SafetyPolicy with canary tests, CI, the signing and notarization pipeline, and spikes S1–S8.

---

## Appendix A. Glossary

| Term | Meaning |
|---|---|
| APFS clone | A copy that shares data blocks with the original until one of them changes. |
| Dataless file | A cloud file whose content isn't on the Mac; reading it triggers a download. |
| Finding | A candidate item with size, evidence, explanation and safety level. |
| Firmlink | A link that joins the sealed system volume and the Data volume into one folder hierarchy. |
| Full Disk Access | The privacy permission for protected user data; scopable to specific areas on macOS 27.3+. |
| Notarization | Apple's automated malware check, required for smooth installation outside the App Store. |
| Plan | A validated, immutable set of findings with destinations, ready to execute. |
| Private size | The bytes of a file that aren't shared with clones or snapshots, and so are freed immediately on deletion. |
| Receipt | The record of what a plan did, including the observed change in free space. |
| Rule pack | A signed bundle of declarative cleanup rules. |
| `SMAppService` | The ServiceManagement API that registers login items, agents and daemons from inside an app bundle. |
| SIP | System Integrity Protection, which keeps even root from modifying system locations. |
| TCC | Transparency, Consent and Control: the macOS privacy-permission system. |
| Tray | Raker's staging area for items collected across features before cleaning. |

## Appendix B. Info.plist and entitlements

| Key | Value or purpose |
|---|---|
| `LSMinimumSystemVersion` | `15.0` |
| `LSApplicationCategoryType` | `public.app-category.utilities` |
| `NSDownloadsFolderUsageDescription` | "Raker looks for large and old files in Downloads." |
| `NSDesktopFolderUsageDescription`, `NSDocumentsFolderUsageDescription` | the same pattern for those folders |
| `NSRemovableVolumesUsageDescription`, `NSNetworkVolumesUsageDescription` | for scanning external drives and shares |
| `NSAppleEventsUsageDescription` | only if spike S1 requires Finder automation |
| `NSPhotoLibraryUsageDescription` | later, for duplicates in the Photos library |
| `NSServices` | Finder Services: Uninstall with Raker, Show in Space Lens (R4) |
| `CFBundleURLTypes` | `raker://` deep links |
| `SUFeedURL`, `SUPublicEDKey` | Sparkle's appcast URL and EdDSA public key |
| Entitlements | hardened runtime, no App Sandbox, no exceptions; an app group is added with widgets |

The activation policy switches at runtime between regular (window open) and accessory (menu bar only), so `LSUIElement` isn't set.

Daemon plist, `Contents/Library/LaunchDaemons/app.raker.helper.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>app.raker.helper</string>
    <key>BundleProgram</key>
    <string>Contents/MacOS/RakerHelper</string>
    <key>MachServices</key>
    <dict>
        <key>app.raker.helper</key>
        <true/>
    </dict>
    <key>AssociatedBundleIdentifiers</key>
    <array>
        <string>app.raker</string>
    </array>
</dict>
</plist>
```

## Appendix C. Helper XPC interface

```swift
/// Payloads are versioned Codable values encoded as Data. That keeps the
/// Objective-C-visible surface tiny and lets messages evolve without breaking it.
@objc public protocol RakerHelperXPC {
    /// HelperHello → HelperInfo (protocol version, build, capabilities)
    func hello(_ request: Data, reply: @escaping (Data) -> Void)

    /// MeasureRequest → MeasureResult (sizes only, for root-only folders)
    func measure(_ request: Data, reply: @escaping (Data) -> Void)

    /// RemovalBatch → RemovalReport
    func remove(_ request: Data, authorization: Data?, reply: @escaping (Data) -> Void)

    /// MaintenanceRequest → MaintenanceResult
    func perform(_ request: Data, authorization: Data?, reply: @escaping (Data) -> Void)
}

public struct RemovalBatch: Codable, Sendable {
    public let protocolVersion: Int
    public let operation: HelperOperation        // .removeSystemCaches, .removeAppComponents, …
    public let items: [FileRef]                  // re-validated against SafetyPolicy and the operation's allow-list
    public let destination: HelperDestination    // .delete or .holdingArea(days:)
}
```
