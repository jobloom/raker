import AppKit
import CoreText
import DesignSystem
import FileSystemKit
import RakerFoundation
import RakerModel
import SwiftUI
import UniformTypeIdentifiers

/// The receipt shown right after a cleanup: what went where, the free space before and after,
/// emptying the Trash with the free space after that as the second reading, putting items back,
/// and saving the receipt as text or PDF.
struct ReceiptView: View {
    @Bindable var model: AppModel
    let receipt: CleanupReceipt

    var body: some View {
        let trash = model.trash
        let origin = TrashModel.Origin.receipt(receipt.id)
        VStack(alignment: .leading, spacing: Spacing.l) {
            PanelHeading(title: "Cleanup receipt", symbol: "checkmark.seal.fill",
                         detail: receipt.startedAt.formatted(date: .abbreviated, time: .shortened), tint: Palette.moss)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    ReceiptSummary(receipt: receipt, appName: model.appName(for:))
                        .padding(Spacing.l)
                        .surfaceCard()
                    ReceiptTrashSection(model: model, receipt: receipt)
                }
            }
            .frame(minHeight: 160, idealHeight: 300, maxHeight: 400)
            ReceiptFootnote(model: model, receipt: receipt)
            HStack {
                let restorable = receipt.items.filter { $0.isRestorable && !model.missingTrashItems.contains($0.id) }.count
                if restorable > 0, receipt.state != .running {
                    let throughAdministrator = model.putBack.administratorItems[receipt.id] ?? 0
                    Button("Put Back \(restorable.formatted()) Item\(restorable == 1 ? "" : "s")\(throughAdministrator > 0 ? "…" : "")") {
                        model.restore(receipt)
                    }
                    .disabled(model.isRestoring || trash.isEmptying)
                    .help(throughAdministrator > 0
                        ? "Puts everything back where it was. \(throughAdministrator.formatted()) item\(throughAdministrator == 1 ? " goes" : "s go") back into system folders, which asks for an administrator’s password once."
                        : "Puts everything back where it was, asking for another name or folder when a place is taken")
                }
                ReceiptExportMenu(receipt: receipt, appName: model.appName(for:), missing: model.missingTrashItems)
                Spacer()
                Button("Done") { model.isShowingReceipt = false }
                    .prominentActionStyle()
                    .keyboardShortcut(.defaultAction)
                    .disabled(trash.isEmptying && trash.emptyingOrigin == origin)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 560)
        .frame(maxHeight: 640)
        .background(Palette.canvas)
        // Emptying the Trash can't be undone: it's asked here, naming what goes for good.
        .confirmationDialog(
            trash.request?.title ?? "", isPresented: trash.isAsking(from: origin), titleVisibility: .visible,
            presenting: trash.request
        ) { request in
            Button(request.confirmTitle, role: .destructive) { model.emptyTrash(request) }
            Button("Cancel", role: .cancel) { trash.cancel() }
        } message: { request in
            Text(request.message)
        }
        .sheet(isPresented: model.putBack.isAsking) {
            PutBackQuestionView(model: model.putBack)
        }
    }
}

/// What the receipt's free space means: as observed, and, when local snapshots may hold part of
/// what went, why the gain can come later, with the way to System › Snapshots. Also says when
/// putting items back takes an administrator's password, because they go back into system folders.
private struct ReceiptFootnote: View {
    @Bindable var model: AppModel
    let receipt: CleanupReceipt

    var body: some View {
        let snapshots = model.localSnapshots
        let throughAdministrator = model.putBack.administratorItems[receipt.id] ?? 0
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Text(snapshots.mayHoldSpace
                    ? "Free space is as observed on the disk: other activity on the Mac counts too, and local snapshots can delay part of the gain."
                    : "Free space is as observed on the disk: other activity on the Mac counts too.")
                    .fixedSize(horizontal: false, vertical: true)
                if snapshots.mayHoldSpace {
                    Button("Why?") {
                        model.isShowingReceipt = false
                        model.selection = .snapshots
                        model.showMainWindow()
                    }
                    .buttonStyle(.link)
                    .help("System › Snapshots: the local snapshots on this Mac, and why they delay the space a cleanup frees")
                }
            }
            if throughAdministrator > 0, receipt.state != .running {
                Text("\(throughAdministrator.formatted()) of these item\(throughAdministrator == 1 ? " goes" : "s go") back into system folders, "
                    + "so putting \(throughAdministrator == 1 ? "it" : "them") back asks for an administrator’s password.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .task { await snapshots.refreshIfStale() }
        .task(id: restorableIDs) { await model.putBack.countItemsForAdministrator(in: receipt) }
    }

    /// The items still to put back, so the count is worked out again as they go.
    private var restorableIDs: [UUID] {
        receipt.items.filter(\.isRestorable).map(\.id)
    }
}

/// The receipt's part about the Trash: how much more emptying it would free, Empty Trash, and
/// what emptying did.
private struct ReceiptTrashSection: View {
    @Bindable var model: AppModel
    let receipt: CleanupReceipt

    var body: some View {
        let trash = model.trash
        let origin = TrashModel.Origin.receipt(receipt.id)
        let waiting = receipt.items.filter { $0.isRestorable && !model.missingTrashItems.contains($0.id) }
        VStack(alignment: .leading, spacing: Spacing.s) {
            if trash.isEmptying, trash.emptyingOrigin == origin {
                EmptyingProgressView(progress: trash.progress)
            } else if !waiting.isEmpty, receipt.state != .running {
                HStack(alignment: .firstTextBaseline) {
                    Label {
                        Text("Up to \(ByteCount(waiting.reduce(0) { $0 &+ $1.size.allocated }).formatted) more free space once the Trash is emptied.")
                    } icon: {
                        Image(systemName: "trash")
                    }
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Empty Trash…") { Task { await model.askToEmptyTrash(holding: receipt) } }
                        .disabled(model.isCleaning || model.isRestoring || trash.isEmptying)
                        .help("Deletes everything in the Trash that holds this cleanup's items permanently, after asking")
                }
                .font(.callout)
            }
            if let notice = trash.notice, notice.origin == origin {
                Label(notice.text, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let outcome = trash.lastOutcome, outcome.origin == origin {
                EmptyingOutcomeView(outcome: outcome, showsFreeSpace: receipt.spaceAfterEmptyingTrash == nil)
            }
        }
        .padding(.horizontal, Spacing.l)
    }
}

/// Totals, reasons and the observed change in free space for one cleanup, with the second
/// reading once the Trash that held its items was emptied.
struct ReceiptSummary: View {
    let receipt: CleanupReceipt
    let appName: (String) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            row(CleanupReceipt.movedToTrashTitle, symbol: "trash", tint: Palette.review, total: receipt.movedToTrash)
            if putBack.count > 0 {
                row("Put back from the Trash since", symbol: "arrow.uturn.backward", tint: .secondary, total: putBack)
                    .padding(.leading, Spacing.l)
            }
            if receipt.emptiedFromTrash.count > 0 {
                row(CleanupReceipt.emptiedFromTrashTitle, symbol: "trash.slash", tint: .secondary, total: receipt.emptiedFromTrash)
                    .padding(.leading, Spacing.l)
            }
            // Only with permanent deletion turned on; otherwise nothing is.
            if receipt.deletedPermanently.count > 0 {
                row(CleanupReceipt.deletedPermanentlyTitle, symbol: "trash.slash", tint: Palette.expert,
                    total: receipt.deletedPermanently)
            }
            row("Skipped", symbol: "forward", tint: .secondary, total: receipt.skipped)
            if receipt.interrupted.count > 0 {
                row("Outcome unknown", symbol: "exclamationmark.triangle", tint: Palette.ochre, total: receipt.interrupted)
                Text("Raker stopped before saving these results. Check their original locations and the Trash before trying again.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            row("Failed", symbol: "exclamationmark.triangle", tint: Palette.expert, total: receipt.failed)
            ForEach(reasons, id: \.text) { reason in
                Text("\(reason.count.formatted()) item\(reason.count == 1 ? "" : "s"): \(reason.text)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 28)
            }
            if let before = receipt.spaceBefore, let after = receipt.spaceAfter, let change = receipt.observedChange {
                Divider()
                spaceRow("Free space", symbol: "internaldrive", from: before.free, to: after.free,
                         note: "\(Self.signed(change)) observed")
                if let emptied = receipt.spaceAfterEmptyingTrash, let total = receipt.observedChangeAfterEmptyingTrash {
                    spaceRow("After emptying the Trash", symbol: "trash.slash", from: nil, to: emptied.free,
                             note: "\(Self.signed(total)) observed since before the cleanup")
                    if let emptiedAt = receipt.trashEmptiedAt {
                        Text("Read right after Raker emptied the Trash, \(emptiedAt.formatted(date: .abbreviated, time: .shortened)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 28)
                    }
                }
            }
        }
    }

    /// Items put back from the Trash since the cleanup.
    private var putBack: CleanupReceipt.Total {
        var total = CleanupReceipt.Total()
        for item in receipt.items where item.restoredAt != nil {
            total.count += 1
            total.bytes &+= item.size.allocated
        }
        return total
    }

    static func signed(_ bytes: Int64) -> String {
        (bytes >= 0 ? "+" : "−") + ByteCount(bytes.magnitude).formatted
    }

    private func spaceRow(_ title: String, symbol: String, from: UInt64?, to: UInt64, note: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if let from {
                SizeText(from)
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("to")
            }
            SizeText(to)
            Text("(\(note))")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func row(_ title: String, symbol: String, tint: some ShapeStyle, total: CleanupReceipt.Total) -> some View {
        HStack {
            Label(title, systemImage: symbol)
                .foregroundStyle(tint)
            Spacer()
            Text("\(total.count.formatted()) item\(total.count == 1 ? "" : "s")")
                .foregroundStyle(.secondary)
            SizeText(total.bytes)
                .frame(minWidth: 80, alignment: .trailing)
        }
        .opacity(total.count == 0 ? 0.5 : 1)
    }

    /// Why items were skipped or failed, most common first.
    private var reasons: [(text: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in receipt.items {
            switch item.outcome {
            case .skipped(let reason): counts[describe(reason), default: 0] += 1
            case .failed(let reason): counts[describe(reason), default: 0] += 1
            case .movedToTrash, .deleted, .interrupted: continue
            }
        }
        return counts.map { (text: $0.key, count: $0.value) }.sorted { $0.count > $1.count }
    }

    private func describe(_ reason: SkipReason) -> String {
        switch reason {
        case .changedSinceScan: "changed since the scan"
        case .missing: "already gone"
        case .protected: "protected by the safety policy"
        case .appRunning(let bundleID): "skipped while \(appName(bundleID)) is open"
        case .synced: "synced with iCloud or another provider, so removing it here would remove it everywhere"
        case .lastCopy: "kept, because the copy you chose to keep was missing or had changed"
        case .unsupported: "not supported yet"
        case .managedByApp(let name): "kept, because \(name) manages it and you didn't confirm removing it here"
        case .excluded: "kept, because you excluded it"
        case .lockedOriginal: "kept, because you locked it as an original"
        case .holdsExcluded(let path): "kept, because it holds “\(SkipReason.name(of: path))”, which you excluded"
        case .holdsLockedOriginal(let path): "kept, because it holds “\(SkipReason.name(of: path))”, a locked original"
        }
    }

    private func describe(_ reason: FailureReason) -> String {
        switch reason {
        case .journalUnavailable: "history could not be saved; no further items were removed"
        case .permissionDenied: "no permission"
        case .locked: "locked"
        case .crossesVolume: "part of it is on another volume"
        case .trashUnavailable: "couldn't be moved to the Trash"
        case .ioError(let code): "disk error \(code)"
        }
    }
}

/// Emptying a Trash under way: which one, and how far.
struct EmptyingProgressView: View {
    let progress: TrashModel.Progress?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let progress, progress.total > 0 {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
                Text("Emptying the Trash on \(progress.volumeName)… \(progress.completed.formatted()) of \(progress.total.formatted())")
                    .font(.callout)
                    .monospacedDigit()
            } else {
                ProgressView().controlSize(.small)
                Text("Emptying the Trash…").font(.callout)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What emptying did, per Trash: what was deleted for good, what stayed and why, and the free
/// space on the Trash's disk before and after, labeled observed.
struct EmptyingOutcomeView: View {
    let outcome: TrashModel.Outcome
    /// Whether to show each Trash's free space; the receipt shows its own second reading instead
    /// once it has one.
    var showsFreeSpace = true

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(Array(outcome.reports.enumerated()), id: \.offset) { _, report in
                Label(TrashText.summary(of: report), systemImage: report.refusal == nil ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(report.refusal == nil ? Palette.moss : Palette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(TrashText.leftovers(of: report), id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
                }
                if report.expiredEntryCount > 0 {
                    Text("\(TrashText.items(report.expiredEntryCount)) from Raker's cleanups went with it and can't be put back any more.")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
                }
                if showsFreeSpace, let observed = TrashText.observed(report) {
                    Text(observed).font(.caption).foregroundStyle(.secondary).monospacedDigit().padding(.leading, 28)
                }
            }
        }
        .font(.callout)
    }
}

/// Where an item goes back when its place is taken: another name there, or another folder.
struct PutBackQuestionView: View {
    @Bindable var model: PutBackModel

    var body: some View {
        if let question = model.question {
            VStack(alignment: .leading, spacing: Spacing.l) {
                PanelHeading(title: "Put back “\(question.originalName)”", symbol: "arrow.uturn.backward",
                             detail: detail(question), tint: Palette.review)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
                    GridRow {
                        Text("Name").gridColumnAlignment(.trailing)
                        TextField("Name", text: $model.name)
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .onSubmit { Task { await model.putBack() } }
                    }
                    GridRow {
                        Text("Folder")
                        HStack {
                            Text(Self.abbreviated(question.folder))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(question.folder)
                            Spacer()
                            Button("Choose Folder…") { chooseFolder(from: question.folder) }
                        }
                    }
                }
                if let problem = question.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Palette.ochre)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if question.remaining > 0 {
                    Text("\(question.remaining.formatted()) more item\(question.remaining == 1 ? "'s" : "s'") place\(question.remaining == 1 ? " is" : "s are") taken too; Raker asks about each in turn.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    if question.remaining > 0 {
                        Button("Leave All in the Trash") { model.leaveAll() }
                    }
                    Spacer()
                    Button("Leave in the Trash") { Task { await model.leave() } }
                        .keyboardShortcut(.cancelAction)
                    Button("Put Back") { Task { await model.putBack() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .disabled(model.isWorking)
            }
            .padding(Spacing.xl)
            .frame(width: 500)
        }
    }

    private func detail(_ question: PutBackModel.Question) -> String {
        if question.isOriginalFolder {
            return "Something else is where it was now, so it can't go back there: Raker never replaces anything. "
                + "Put it back in the same folder under another name, or choose another folder on the same disk."
        }
        return "It goes in this folder, under its own name or another one. Raker never replaces anything there."
    }

    private func chooseFolder(from folder: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where to put the item back. It must be on the same disk as the Trash holding it."
        panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.choose(folder: url.path) }
    }

    static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension TrashModel {
    /// Whether the question to empty a Trash shows where `origin` says, as a binding for a
    /// dialog.
    func isAsking(from origin: Origin) -> Binding<Bool> {
        // Closing only hides it: the dialog's own buttons answer, and its yes may still be on its way.
        Binding(get: { self.request?.origin == origin }, set: { if !$0 { self.hideQuestion(from: origin) } })
    }
}

extension PutBackModel {
    /// Whether a question shows, as a binding for a sheet: dismissing it leaves the item in the Trash.
    var isAsking: Binding<Bool> {
        Binding(get: { self.question != nil }, set: { if !$0, self.question != nil { Task { await self.leave() } } })
    }
}

// MARK: - Export

/// Export… on a receipt: saves it as plain text, or as a PDF of the same text.
struct ReceiptExportMenu: View {
    let receipt: CleanupReceipt
    let appName: (String) -> String
    let missing: Set<UUID>

    var body: some View {
        Menu("Export") {
            Button("Save as Text…") { save(.text) }
            Button("Save as PDF…") { save(.pdf) }
        }
        .fixedSize()
        .help("Save this receipt as a text file or a PDF")
    }

    private func save(_ format: ReceiptExport.Format) {
        let text = receipt.exportedText(appName: appName, missingFromTrash: missing)
        let panel = NSSavePanel()
        panel.title = "Export Receipt"
        panel.nameFieldStringValue = ReceiptExport.fileName(for: receipt, format: format)
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ReceiptExport.data(text, format: format, title: "Raker cleanup receipt").write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// A receipt as a file: the text `CleanupReceipt.exportedText` makes, or a PDF of it.
enum ReceiptExport {
    enum Format {
        case text
        case pdf

        var contentType: UTType { self == .text ? .plainText : .pdf }
        var fileExtension: String { self == .text ? "txt" : "pdf" }
    }

    /// "Raker receipt 2026-12-12 14.05.txt": when the cleanup started, in this Mac's time zone.
    static func fileName(for receipt: CleanupReceipt, format: Format, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Raker receipt \(formatter.string(from: receipt.startedAt)).\(format.fileExtension)"
    }

    static func data(_ text: String, format: Format, title: String) -> Data {
        switch format {
        case .text: Data(text.utf8)
        case .pdf: pdf(text, title: title)
        }
    }

    /// The text set in a fixed-width font on as many A4 pages as it takes, with the receipt's
    /// title in the document's information.
    static func pdf(_ text: String, title: String, pageSize: CGSize = CGSize(width: 595.28, height: 841.89), margin: CGFloat = 50) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        let info = [kCGPDFContextTitle: title, kCGPDFContextCreator: "Raker"] as CFDictionary
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, info)
        else { return Data() }
        let font = CTFontCreateUIFontForLanguage(.userFixedPitch, 9, nil) ?? CTFontCreateWithName("Menlo" as CFString, 9, nil)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let frameRect = mediaBox.insetBy(dx: margin, dy: margin)
        var location = 0
        repeat {
            context.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0),
                                                 CGPath(rect: frameRect, transform: nil), nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
            let shown = CTFrameGetVisibleStringRange(frame).length
            guard shown > 0 else { break }
            location += shown
        } while location < attributed.length
        context.closePDF()
        return data as Data
    }
}
