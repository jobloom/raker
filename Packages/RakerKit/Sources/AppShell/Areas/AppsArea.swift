import AppCatalog
import DesignSystem
import Foundation
import RakerModel
import ScanEngine
import SwiftUI
import SystemKit

extension AppModel.Section {
    /// The apps on the Mac, to uninstall or reset.
    public static let applications = Self(rawValue: "applications")
    /// What removed apps left behind.
    public static let leftovers = Self(rawValue: "leftovers")
}

extension SidebarArea {
    /// Apps: the apps on the Mac and what removed ones left behind.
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
        ],
        traySources: [.apps: "Applications", .leftovers: "Leftovers"],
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

    /// Finds the apps, then their last-opened dates, then their sizes, a few at a time so the
    /// list fills in: the ones that can be removed first.
    /// - Parameter inventory: Where to look; tests pass one that looks in their own folders.
    public func loadApps(using inventory: AppInventory = AppInventory()) {
        appsPhase = .scanning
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
        let others = installedApps
        let rules = (try? rulePack.get().rules) ?? []
        let managed = managedData
        let (exclusions, locked) = (userRules.exclusions, userRules.lockedOriginals)
        appFilesTask = Task {
            let files = await Task.detached(priority: .userInitiated) {
                AssociatedFileFinder(otherApps: others, rules: rules, managedData: managed, exclusions: exclusions,
                                     lockedOriginals: locked).files(for: app, identity: AppIdentity.of(app))
            }.value
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFiles = files
            appFilesPhase = .finished
            let measured = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFileMeasurements = measured
        }
    }

    /// Finding IDs of the selected app's files that are staged.
    public var appsSelection: Set<String> {
        get { tray.ids(from: .apps) }
        set { stage(newValue, from: .apps, among: appFindings()) }
    }

    /// The selected app's files as findings to stage. An app that's part of macOS has none:
    /// its files are listed to look at, and nothing of it can go in the Tray from here.
    private func appFindings() -> [Finding] {
        guard let app = selectedApp, app.isRemovable else { return [] }
        return appFiles.compactMap { $0.finding(for: app, size: appFileMeasurements[$0.path]?.size) }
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
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                if let finder { return finder.leftovers() }
                let installed = AppInventory().apps().map(AppIdentity.of)
                // A fresh directory, so an app installed since the last look counts.
                return LeftoverFinder(apps: LaunchServicesAppDirectory(), installed: installed, managedData: managed,
                                      exclusions: exclusions, lockedOriginals: locked).leftovers()
            }.value
            leftovers = found
            leftoversPhase = .finished
            let files = found.flatMap(\.files)
            leftoverMeasurements = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            leftovers.sort { size(of: $0) > size(of: $1) }
            restage(from: .leftovers, keepingOnly: leftoverFindings())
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
        leftovers = leftovers.map { Leftovers(bundleID: $0.bundleID, files: $0.files.map(marking)) }
    }

    /// After a cleanup: the app's files and the apps it removed leave the lists, and a removed
    /// app is no longer the one shown.
    fileprivate func appsCleaned(_ cleaned: CleanedItems) {
        appFiles.removeAll { cleaned.paths.contains($0.path) }
        if let selected = selectedAppPath, cleaned.paths.contains(selected) {
            selectedAppPath = nil
        }
        installedApps.removeAll { cleaned.paths.contains($0.path) }
    }
}
