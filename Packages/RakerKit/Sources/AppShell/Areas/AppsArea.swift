import AppCatalog
import AppKit
import Darwin
import DesignSystem
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import RuleEngine
import SafetyPolicy
import ScanEngine
import SwiftUI
import SystemKit

extension AppModel.Section {
    /// The apps on the Mac, to uninstall or reset.
    public static let applications = Self(rawValue: "applications")
    /// What removed apps left behind.
    public static let leftovers = Self(rawValue: "leftovers")
    /// What launchd starts at login, at startup or when asked: launch agents, daemons and what
    /// apps registered.
    public static let startupItems = Self(rawValue: "startupItems")
}

extension TrayItem.Source {
    /// Launch agents' and daemons' property lists, from Startup Items.
    static let startupItems = Self("startupItems")
}

extension SidebarArea {
    /// Apps: the apps on the Mac, what removed ones left behind, and what launchd starts.
    static let apps = SidebarArea(
        heading: "Apps",
        screens: [
            SectionScreen(
                section: .applications, title: "Applications", symbol: "square.grid.2x2", tint: Palette.iris,
                stagesItems: true,
                content: { AnyView(AppsView(model: $0)) }),
            SectionScreen(
                section: .leftovers, title: "Leftovers", symbol: "app.dashed", tint: Palette.ochre,
                stagesItems: true,
                content: { AnyView(LeftoversView(model: $0)) }),
            // No inspector and no item in focus: a startup item goes in the Tray only from its own
            // checkbox, never by a key or the Item menu.
            SectionScreen(
                section: .startupItems, title: "Startup Items", symbol: "power", tint: Palette.iris,
                stagesItems: true,
                content: { AnyView(StartupItemsView(app: $0, model: $0.startupItems)) }),
        ],
        traySources: [.apps: "Applications", .leftovers: "Leftovers", .startupItems: "Startup Items"],
        evidenceLines: [AppFile.homebrewEvidenceKind: { values in values.first.map { ("Homebrew", "Listed by the \($0) cask") } }],
        // A launch job's property list goes only while it still names the label and program shown.
        witnesses: [LaunchItem.witness],
        launched: { app in app.appsLaunched() },
        cleaned: { app, cleaned in app.appsCleaned(cleaned) },
        userRulesChanged: { app in app.appsRulesChanged() })
}

// MARK: - Apps' feature models

extension AppModel {
    public enum AppSort: String, CaseIterable, Hashable {
        case size
        case name
        case lastOpened
    }

    public var selectedApp: AppBundleInfo? {
        installedApps.first { $0.path == selectedAppPath }
    }

    /// The apps the filter shows, in the chosen order, filtered by the search text.
    public var visibleApps: [AppBundleInfo] {
        let shown = installedApps.filter(appFilter.includes)
        let filtered = appSearch.isEmpty ? shown : shown.filter {
            $0.name.localizedCaseInsensitiveContains(appSearch) || $0.bundleID.localizedCaseInsensitiveContains(appSearch)
        }
        switch appSort {
        case .name: return filtered
        case .size: return filtered.sorted { (appSizes[$0.path] ?? 0) > (appSizes[$1.path] ?? 0) }
        case .lastOpened:
            return filtered.sorted { (appLastOpened[$0.path] ?? .distantPast) < (appLastOpened[$1.path] ?? .distantPast) }
        }
    }

    /// How many apps a filter shows, before any search.
    public func appCount(_ filter: AppFilter) -> Int {
        installedApps.reduce(0) { $0 + (filter.includes($1) ? 1 : 0) }
    }

    /// The list's headline: how many apps can be removed.
    public var appsHeadline: String {
        let count = appCount(.removable)
        return count == 1 ? "1 app you can remove" : "\(count.formatted()) apps you can remove"
    }

    /// Where Raker looked, and how many of the apps are outside the Applications folders or
    /// part of macOS.
    public var appsDetail: String {
        var sentences: [String] = []
        let outside = appCount(.outsideApplications)
        if outside > 0 {
            sentences.append(outside == 1 ? "1 is outside the Applications folders." : "\(outside.formatted()) are outside the Applications folders.")
        }
        let system = appCount(.partOfMacOS)
        if system > 0 {
            sentences.append(system == 1 ? "1 more is part of macOS." : "\(system.formatted()) more are part of macOS.")
        }
        let home = NSHomeDirectory()
        let folders = (appsReport?.folders ?? AppInventory.standardFolders()).map {
            $0.hasPrefix(home + "/") ? "~" + $0.dropFirst(home.count) : $0
        }
        let looked = "Raker looked in \(folders.formatted(.list(type: .and))) and the folders inside them, and at macOS's own apps"
        switch appsReport?.spotlight {
        case .noAnswer:
            sentences.append(looked + ". Spotlight didn't answer, so apps elsewhere, such as in Downloads, may be missing.")
        case .notAsked:
            sentences.append(looked + ".")
        case .answered, nil:
            sentences.append(looked + ", and asked Spotlight for apps anywhere else, such as in Downloads or on another drive.")
        }
        return sentences.joined(separator: " ")
    }

    public func isRunning(_ app: AppBundleInfo) -> Bool {
        apps.isRunning(bundleID: app.bundleID)
    }

    /// Homebrew's casks, quitting apps before they go, why macOS refused removing one, and the
    /// Trash watcher.
    public var appRemoval: AppRemovalModel { featureModel { AppRemovalModel() } }

    /// What launchd starts, for Apps › Startup Items.
    public var startupItems: StartupItemsModel { featureModel { StartupItemsModel() } }

    /// Lists the startup items again, telling each app by the apps already found, if any.
    public func refreshStartupItems() async {
        await startupItems.refresh(apps: installedApps.isEmpty ? nil : installedApps)
        keepStagedStartupItems(listedNow: startupItems.findings)
    }

    /// Lets a staged launchd property list from `source` go when the list made now shows it changed:
    /// another file, or naming another label or program than when it was staged. What goes is always
    /// what the person checked; an item no longer listed is the list's own to let go.
    func unstageChangedLaunchJobs(from source: TrayItem.Source, listedNow findings: [Finding]) {
        let listed = Dictionary(findings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        updateTray { tray in
            tray.unstage { item in
                guard item.source == source, let staged = item.finding.witnessValues(ItemWitness.launchJob),
                      let now = listed[item.id]
                else { return false }
                return now.subject != item.finding.subject || now.witnessValues(ItemWitness.launchJob) != staged
            }
        }
    }

    /// Keeps in the Tray only the startup items still listed exactly as they were staged: the same
    /// file, naming the same label and program. One that changed, or isn't listed any more, leaves
    /// the Tray rather than being updated, so what goes is always what the person checked.
    func keepStagedStartupItems(listedNow findings: [Finding]) {
        let listed = Dictionary(findings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        updateTray { tray in
            tray.unstage { item in
                guard item.source == .startupItems else { return false }
                guard let now = listed[item.id] else { return true }
                return now.subject != item.finding.subject
                    || now.witnessValues(LaunchItem.witnessEvidence) != item.finding.witnessValues(LaunchItem.witnessEvidence)
            }
        }
    }

    /// Finding IDs of the startup items whose property lists are staged. Checking one stages it;
    /// nothing is ever staged for the person.
    public var startupItemsSelection: Set<String> {
        get { tray.ids(from: .startupItems) }
        set { stage(newValue, from: .startupItems, among: startupItems.findings) }
    }

    /// Finds the apps, then their last-opened dates, then their sizes, a few at a time so the
    /// list fills in: the ones that can be removed first. Homebrew's Caskroom is read again, so
    /// an app a cask installed says so.
    /// - Parameter inventory: Where to look; tests pass one that looks in their own folders.
    public func loadApps(using inventory: AppInventory? = nil) {
        appsPhase = .scanning
        appRemoval.reloadCasks()
        let inventory = inventory ?? AppInventory(casks: appRemoval.casks)
        let metadata = metadata
        Task {
            let report = await Task.detached(priority: .userInitiated) { inventory.find() }.value
            appsReport = report
            installedApps = report.apps
            appsPhase = .finished
            let found = report.apps.filter(\.isRemovable) + report.apps.filter(\.isPartOfMacOS)
            appLastOpened = await Task.detached(priority: .utility) {
                var dates: [String: Date] = [:]
                for app in found { dates[app.path] = metadata.lastOpened(app.path) }
                return dates
            }.value
            for start in stride(from: 0, to: found.count, by: 6) {
                let bundles = found[start ..< min(start + 6, found.count)].map {
                    AppFile(path: $0.path, kind: .application, confidence: .high, isShared: false, reason: .bundle)
                }
                let measured = await Task.detached(priority: .utility) { AppFile.measure(bundles) }.value
                for (path, measurement) in measured {
                    appSizes[path] = measurement.size.allocated
                }
            }
        }
    }

    /// Finds and measures the selected app's files.
    func loadAppFiles() {
        appFilesTask?.cancel()
        appFiles = []
        appFileMeasurements = [:]
        guard let app = selectedApp else {
            appFilesPhase = .idle
            return
        }
        appFilesPhase = .scanning
        appRemoval.outsideHome = []
        appRemoval.receipts = []
        appRemoval.chosenReceipts = []
        appRemoval.receiptNotice = nil
        let finder = appFileFinder()
        let cask = appRemoval.casks.cask(forAppAt: app.path, bundleID: app.bundleID)
        let environment = appRemoval.environment
        let receiptFinder = PackageReceipts(runner: appRemoval.receiptRunner)
        appFilesTask = Task {
            let (files, outside, identity) = await Task.detached(priority: .userInitiated) {
                let identity = AppIdentity.of(app)
                let files = finder.files(for: app, identity: identity)
                // What the cask names outside the home folder that isn't listed as the app's files.
                let listed = Set(files.map(\.path))
                return (files, (cask?.outsideHome(in: environment) ?? []).filter { !listed.contains($0) }, identity)
            }.value
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFiles = files
            appRemoval.outsideHome = outside
            appFilesPhase = .finished
            async let measuring = Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            async let receipts = Task.detached(priority: .userInitiated) {
                app.isRemovable ? receiptFinder.receipts(for: app, identity: identity, cask: cask) : []
            }.value
            let (measured, found) = await (measuring, receipts)
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFileMeasurements = measured
            appRemoval.receipts = found
        }
    }

    /// Forgets the receipts the person checked and confirmed, then reads the selected app's
    /// receipts again.
    public func forgetReceipts(_ question: AppRemovalModel.ReceiptQuestion) {
        Task {
            guard await appRemoval.forgetReceipts(question), let app = selectedApp else { return }
            let finder = PackageReceipts(runner: appRemoval.receiptRunner)
            let cask = cask(of: app)
            let found = await Task.detached(priority: .userInitiated) {
                finder.receipts(for: app, identity: AppIdentity.of(app), cask: cask)
            }.value
            guard selectedAppPath == app.path else { return }
            appRemoval.receipts = found
        }
    }

    /// Finding IDs of the selected app's files that are staged.
    public var appsSelection: Set<String> {
        get { tray.ids(from: .apps) }
        set { stage(newValue, from: .apps, among: appFindings()) }
    }

    /// The selected app's files as findings to stage. An app that's part of macOS has none:
    /// its files are listed to look at, and nothing of it can go in the Tray from here. Each is
    /// skipped while the app, or an app its Homebrew cask quits, is running.
    private func appFindings() -> [Finding] {
        guard let app = selectedApp, app.isRemovable else { return [] }
        let quitting = appsToQuit(for: app)
        return appFiles.compactMap { $0.finding(for: app, size: appFileMeasurements[$0.path]?.size, alsoQuitting: quitting) }
    }

    /// Finds an app's files with what Raker knows: the person's rules, the data apps manage, the
    /// rule pack's rules and Homebrew's casks.
    private func appFileFinder() -> AssociatedFileFinder {
        AssociatedFileFinder(environment: appRemoval.environment, otherApps: installedApps,
                             rules: (try? rulePack.get().rules) ?? [], managedData: managedData,
                             exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals,
                             casks: appRemoval.casks, systemFolders: appRemoval.systemFolders)
    }

    /// The Homebrew cask that installed the app, if one did.
    public func cask(of app: AppBundleInfo) -> HomebrewCask? {
        appRemoval.casks.cask(forAppAt: app.path, bundleID: app.bundleID)
    }

    /// The apps to quit before the app's files go: the app, and any its Homebrew cask quits.
    func appsToQuit(for app: AppBundleInfo) -> [String] {
        var bundleIDs = [app.bundleID]
        for bundleID in cask(of: app)?.appsToQuit ?? []
            where !bundleIDs.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
            bundleIDs.append(bundleID)
        }
        return bundleIDs
    }

    /// The uninstaller the app's vendor ships, when the rule pack knows one: it also removes what
    /// the app installed for all users that Raker doesn't list, such as drivers and virtual machines.
    public func vendorUninstaller(for app: AppBundleInfo) -> VendorUninstaller? {
        (try? rulePack.get())?.vendorUninstaller(forBundleID: app.bundleID)
    }

    /// Whether the vendor's uninstaller app is on this Mac, so it can be opened.
    public func canOpen(_ uninstaller: VendorUninstaller) -> Bool {
        uninstaller.path.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    /// Opens the vendor's uninstaller app. Raker never runs one itself.
    public func open(_ uninstaller: VendorUninstaller) {
        guard let path = uninstaller.path, canOpen(uninstaller) else { return }
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Uninstall and reset, after quitting the app

    /// Uninstalls the selected app: quits it first, asking, then stages the app and every file
    /// that's certainly its own and opens the review.
    public func uninstallSelectedApp() {
        beginRemoval(.uninstall)
    }

    /// Resets the selected app: quits it first, asking, then stages its settings, caches, saved
    /// windows and logs and opens the review.
    public func resetSelectedApp() {
        beginRemoval(.reset)
    }

    /// Asks to quit the app, and the apps its cask quits, when any is running; otherwise stages.
    private func beginRemoval(_ action: AppRemovalModel.Action) {
        guard let app = selectedApp, app.isRemovable, appFilesPhase == .finished else { return }
        let running = appsToQuit(for: app).filter(appRemoval.runningApps.isRunning(bundleID:))
        guard running.isEmpty else {
            appRemoval.quitQuestion = .init(appName: app.name, appPath: app.path, bundleIDs: running, action: action, isForcing: false)
            return
        }
        finishRemoval(action, of: app.path)
    }

    /// The person said Quit, or Force Quit: the apps are asked to quit, or forced to, and once
    /// they have, the files are staged. An app that doesn't quit when asked gets the question
    /// to force it; one still open after that has its items skipped, as the review says.
    public func confirmQuit() {
        guard let question = appRemoval.quitQuestion else { return }
        appRemoval.quitQuestion = nil
        appRemoval.isQuitting = true
        let running = appRemoval.runningApps
        for bundleID in question.bundleIDs {
            _ = question.isForcing ? running.forceQuit(bundleID: bundleID) : running.askToQuit(bundleID: bundleID)
        }
        let timeout = question.isForcing ? appRemoval.forceQuitTimeout : appRemoval.quitTimeout
        Task {
            let stillRunning = await appsStillRunning(question.bundleIDs, within: timeout)
            appRemoval.isQuitting = false
            if stillRunning.isEmpty || question.isForcing {
                finishRemoval(question.action, of: question.appPath)
            } else {
                appRemoval.quitQuestion = .init(appName: question.appName, appPath: question.appPath, bundleIDs: stillRunning,
                                                action: question.action, isForcing: true)
            }
        }
    }

    /// The person said Cancel: nothing is quit or staged.
    public func cancelQuit() {
        appRemoval.quitQuestion = nil
    }

    /// The apps among `bundleIDs` still running once they've quit or `timeout` is up.
    private func appsStillRunning(_ bundleIDs: [String], within timeout: Duration) async -> [String] {
        let deadline = ContinuousClock.now + timeout
        while true {
            let running = bundleIDs.filter(appRemoval.runningApps.isRunning(bundleID:))
            if running.isEmpty || ContinuousClock.now >= deadline { return running }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Stages what the action removes, if the app is still the one shown.
    private func finishRemoval(_ action: AppRemovalModel.Action, of path: String) {
        guard selectedAppPath == path else { return }
        switch action {
        case .uninstall: stageUninstall()
        case .reset: stageReset()
        }
    }

    // MARK: Dropping an app

    /// Opens an app dropped on Applications: shown and selected with its files, found where it
    /// is, even outside the folders Raker looks in.
    /// - Returns: Whether one of the items was an app Raker could read.
    @discardableResult
    public func openDroppedApps(_ urls: [URL]) -> Bool {
        for url in urls where url.pathExtension.lowercased() == "app" {
            let path = (try? FileStatus.resolvedPath(url.path)) ?? url.path
            guard let app = installedApps.first(where: { $0.path == path || $0.path == url.path }) ?? AppInventory.info(at: path)
            else { continue }
            if !installedApps.contains(where: { $0.path == app.path }) {
                installedApps.append(app)
                measureDroppedApp(app)
            }
            if !appFilter.includes(app) { appFilter = app.isPartOfMacOS ? .partOfMacOS : .removable }
            appSearch = ""
            selection = .applications
            selectedAppPath = app.path
            return true
        }
        return false
    }

    private func measureDroppedApp(_ app: AppBundleInfo) {
        let bundle = AppFile(path: app.path, kind: .application, confidence: .high, isShared: false, reason: .bundle)
        Task {
            let measured = await Task.detached(priority: .utility) { AppFile.measure([bundle]) }.value
            if let size = measured[app.path]?.size.allocated { appSizes[app.path] = size }
        }
    }

    /// Kinds of files a reset removes: the app and its data stay.
    public static let resettableKinds: Set<AppFile.Kind> = [.preferences, .caches, .savedState, .webData, .logs, .temporary]

    /// Stages the app and every file that's certainly its own, then opens the review.
    public func stageUninstall() {
        guard selectedApp?.isRemovable == true else { return }
        appsSelection.formUnion(appFiles.filter(\.isPreselected).map { "apps:\($0.path)" })
        isReviewingTray = true
    }

    /// Stages the app's settings, caches, saved windows and logs, keeping the app and its data.
    /// Not for an app that's part of macOS.
    public func stageReset() {
        guard selectedApp?.isRemovable == true else { return }
        appsSelection.formUnion(appFiles.filter { $0.isPreselected && Self.resettableKinds.contains($0.kind) }.map { "apps:\($0.path)" })
        isReviewingTray = true
    }

    /// Looks for leftovers, then measures them. Staged leftovers that are gone, or whose app
    /// is installed again, leave the Tray.
    /// - Parameter finder: Where to look; tests pass one that looks in their own home folder.
    public func loadLeftovers(using finder: LeftoverFinder? = nil) {
        leftoversPhase = .scanning
        let managed = managedData
        let (exclusions, locked) = (userRules.exclusions, userRules.lockedOriginals)
        // Apps moved to the Trash whose leftovers the person opened stay listed while they're there.
        let trashed = Array(appRemoval.trashedApps.values)
        let appFinder = appFileFinder()
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                var groups: [Leftovers]
                if let finder {
                    groups = finder.leftovers()
                } else {
                    let installed = AppInventory().apps().map(AppIdentity.of)
                    // A fresh directory, so an app installed since the last look counts.
                    groups = LeftoverFinder(apps: LaunchServicesAppDirectory(), installed: installed, managedData: managed,
                                            exclusions: exclusions, lockedOriginals: locked).leftovers()
                }
                for app in trashed {
                    guard let group = AppModel.leftovers(ofTrashedApp: app, finder: appFinder) else { continue }
                    groups.removeAll { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame }
                    groups.insert(group, at: 0)
                }
                return groups
            }.value
            leftovers = found
            leftoversPhase = .finished
            let files = found.flatMap(\.files)
            leftoverMeasurements = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            leftovers.sort { size(of: $0) > size(of: $1) }
            let findings = leftoverFindings()
            // A staged launchd property list that now names something else leaves the Tray rather
            // than following the change.
            unstageChangedLaunchJobs(from: .leftovers, listedNow: findings)
            restage(from: .leftovers, keepingOnly: findings)
        }
    }

    /// A removed app's measured files, together.
    public func size(of leftovers: Leftovers) -> UInt64 {
        leftovers.files.reduce(UInt64(0)) { $0 &+ (leftoverMeasurements[$1.path]?.size.allocated ?? 0) }
    }

    /// Finding IDs of the leftovers that are staged.
    public var leftoversSelection: Set<String> {
        get { tray.ids(from: .leftovers) }
        set { stage(newValue, from: .leftovers, among: leftoverFindings()) }
    }

    private func leftoverFindings() -> [Finding] {
        leftovers.flatMap { group in
            group.files.compactMap { $0.finding(leftBy: group.bundleID, size: leftoverMeasurements[$0.path]?.size) }
        }
    }

    /// Stages the leftovers Raker is certain of, then opens the review.
    public func stageCertainLeftovers() {
        leftoversSelection.formUnion(leftovers.flatMap(\.files).filter(\.isPreselected).map { "leftovers:\($0.path)" })
        isReviewingTray = true
    }

    /// Opens Leftovers on what an app just moved to the Trash left behind, found as uninstalling
    /// it would find its files, from its bundle in the Trash: its bundle ID, helpers and groups,
    /// and its Homebrew cask. Without access to the Trash, the bundle ID the notification carried
    /// is enough for the files named after it.
    func reviewLeftovers(ofTrashedAppAt path: String, bundleID: String?, name: String) {
        selection = .leftovers
        let app = AppInventory.info(at: path, location: .elsewhere) ?? bundleID.map {
            AppBundleInfo(path: path, bundleID: $0, name: name, version: nil, source: .direct, architecture: .unknown,
                          names: [name], location: .elsewhere)
        }
        guard let app else {
            if leftoversPhase == .idle { loadLeftovers() }
            return
        }
        appRemoval.trashedApps[app.bundleID.lowercased()] = app
        let finder = appFileFinder()
        Task {
            let group = await Task.detached(priority: .userInitiated) { AppModel.leftovers(ofTrashedApp: app, finder: finder) }.value
            leftovers.removeAll { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame }
            if let group { leftovers.insert(group, at: 0) }
            if leftoversPhase != .scanning { leftoversPhase = .finished }
            let files = group?.files ?? []
            let measured = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            leftoverMeasurements.merge(measured) { _, new in new }
        }
    }

    /// What an app in the Trash left behind: its files, without the app itself or anything else
    /// in a Trash. Nil when it left nothing, or isn't in the Trash any more.
    nonisolated static func leftovers(ofTrashedApp app: AppBundleInfo, finder: AssociatedFileFinder) -> Leftovers? {
        guard FileManager.default.fileExists(atPath: app.path) else { return nil }
        let files = finder.files(for: app, identity: AppIdentity.of(app)).filter { file in
            file.kind != .application && !file.path.contains("/.Trash/") && !file.path.contains("/.Trashes/")
        }
        return files.isEmpty ? nil : Leftovers(bundleID: app.bundleID, files: files, appName: app.name)
    }

    /// Leftovers of an app that's installed again since they were staged are its data again.
    func unstageReinstalledLeftovers() {
        let back = LeftoverFinder.reinstalled(tray.items(from: .leftovers).map(\.finding), apps: LaunchServicesAppDirectory())
        guard !back.isEmpty else { return }
        updateTray { $0.unstage { back.contains($0.id) } }
    }
}

// MARK: - Apps' part in what happens across the app

extension AppModel {
    /// The person's rules changed: an app's files and leftovers they now keep, or that hold some
    /// of what they keep, are never chosen. The Tray already let them go.
    fileprivate func appsRulesChanged() {
        let policy = userRulePolicy
        func marking(_ file: AppFile) -> AppFile {
            var marked = file
            marked.kept = policy.keptItem(affecting: file.path)
            return marked
        }
        appFiles = appFiles.map(marking)
        leftovers = leftovers.map { Leftovers(bundleID: $0.bundleID, files: $0.files.map(marking), appName: $0.appName) }
    }

    /// At launch: the Trash watcher starts, if it's on, so an app moved to the Trash while
    /// Raker runs, with or without a window, offers to review its leftovers.
    fileprivate func appsLaunched() {
        appRemoval.onTrashedApp = { [weak self] app in self?.appTrashed(app) }
        appRemoval.startWatching()
    }

    /// An app landed in the Trash. One that a cleanup is moving there is decided once the
    /// cleanup finishes, since Raker's own uninstall needs no offer.
    func appTrashed(_ app: TrashWatcher.TrashedApp) {
        guard appRemoval.watchesTrash else { return }
        if isCleaning {
            appRemoval.pendingTrashed.append(app)
            return
        }
        offerLeftovers(of: app)
    }

    /// Offers to review what the app left behind, unless Raker's last cleanup moved it to the
    /// Trash or another copy of it is still installed.
    private func offerLeftovers(of app: TrashWatcher.TrashedApp) {
        if let receipt = lastReceipt, Self.trashPaths(in: receipt).contains(PathCanonicalizer.comparisonKey(for: app.path) ?? "") {
            return
        }
        if let bundleID = app.bundleID, LeftoverFinder.isInstalled(bundleID, apps: appRemoval.appDirectory()) { return }
        let route = NotificationRoute.leftovers(appName: app.name, bundleID: app.bundleID, trashedPath: app.path)
        appRemoval.offered.append(route)
        let notifier = appRemoval.notifier
        Task { try? await notifier.showAppMovedToTrash(appName: app.name, route: route) }
    }

    /// Where a cleanup moved its items in the Trash, as comparison keys.
    private static func trashPaths(in receipt: CleanupReceipt) -> Set<String> {
        Set(receipt.items.compactMap { item in
            guard case .movedToTrash(let path) = item.outcome else { return nil }
            return PathCanonicalizer.comparisonKey(for: path)
        })
    }

    /// After a cleanup: the app's files and the apps it removed leave the lists, and a removed
    /// app is no longer the one shown. The launch agents it moved to the Trash are unloaded, an
    /// app macOS kept it from removing is explained, and apps that landed in the Trash meanwhile
    /// are offered for review unless the cleanup moved them.
    fileprivate func appsCleaned(_ cleaned: CleanedItems) {
        appFiles.removeAll { cleaned.paths.contains($0.path) }
        if let selected = selectedAppPath, cleaned.paths.contains(selected) {
            selectedAppPath = nil
        }
        installedApps.removeAll { cleaned.paths.contains($0.path) }
        if let receipt = lastReceipt {
            unloadAgents(removedBy: receipt)
            noteRefusals(in: receipt)
            // Startup Items stops what it removed of the person's own and lists again.
            if cleaned.sources.contains(.startupItems) || receipt.items.contains(where: { $0.findingID.hasPrefix(LaunchItem.findingID("")) }) {
                let model = startupItems
                Task {
                    await model.cleaned(receipt)
                    keepStagedStartupItems(listedNow: model.findings)
                }
            }
        }
        let pending = appRemoval.pendingTrashed
        appRemoval.pendingTrashed = []
        for app in pending { offerLeftovers(of: app) }
    }

    /// Unloads the person's launch agents whose plists the cleanup moved to the Trash from Apps or
    /// Leftovers, so what they started stops now rather than at the next login.
    private func unloadAgents(removedBy receipt: CleanupReceipt) {
        let folder = Paths.join(appRemoval.environment.home, "Library/LaunchAgents") + "/"
        let moved = receipt.items.compactMap { item -> (original: String, trashed: String)? in
            guard item.findingID.hasPrefix("apps:") || item.findingID.hasPrefix("leftovers:"),
                  item.path.hasPrefix(folder), item.path.lowercased().hasSuffix(".plist"),
                  case .movedToTrash(let trashed) = item.outcome
            else { return nil }
            return (item.path, trashed)
        }
        guard !moved.isEmpty else { return }
        let agents = appRemoval.launchAgents
        Task {
            let unloaded = await Task.detached(priority: .userInitiated) {
                moved.compactMap { plist -> String? in
                    // The plist in the Trash names the label; without access to it, agents are named after theirs.
                    let label = LaunchAgents.label(ofAgentAt: plist.trashed) ?? String(Paths.lastComponent(plist.original).dropLast(6))
                    // Only the job launchd loaded from where the file was: one with the same label
                    // from another property list isn't this one's.
                    return agents.unload(label, loadedFrom: plist.original) == .unloaded ? label : nil
                }
            }.value
            appRemoval.unloadedAgents = unloaded
        }
    }

    /// Explains an app the cleanup couldn't move to the Trash because macOS refused: App
    /// Management, unless the app needs an administrator to move.
    private func noteRefusals(in receipt: CleanupReceipt) {
        let refused = receipt.items.filter { item in
            (item.findingID.hasPrefix("apps:") || item.findingID.hasPrefix("leftovers:"))
                && item.path.lowercased().hasSuffix(".app") && item.outcome == .failed(.permissionDenied)
        }
        guard !refused.isEmpty else { return }
        let names = refused.map { String(Paths.lastComponent($0.path).dropLast(4)) }
        let needsAdministrator = refused.contains { Self.needsAdministrator(toMove: $0.path) }
        appRemoval.refusal = AppRemovalModel.Refusal(kind: needsAdministrator ? .needsAdministrator : .appManagement, appNames: names)
    }

    /// Whether moving the app needs more than the person's own permissions: it, or the folder
    /// it's in, isn't theirs to change, as with an app installed for all users. Otherwise a
    /// refusal is macOS's App Management.
    nonisolated static func needsAdministrator(toMove path: String) -> Bool {
        Darwin.access((path as NSString).deletingLastPathComponent, W_OK) != 0 || Darwin.access(path, W_OK) != 0
    }
}
