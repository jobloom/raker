import Foundation
import RakerFoundation
import Synchronization

/// Names that end in one of a few extensions, such as `photoslibrary`, matched on a name's UTF-8
/// bytes without regard to ASCII case, so a walk can look for them without making a string of
/// every name. A name that is only the extension, such as `.photoslibrary`, doesn't match.
public struct ExtensionMatcher: Sendable, Hashable {
    private let extensions: [[UInt8]]

    /// - Parameter extensions: With or without their leading dot; empty ones are left out.
    public init(_ extensions: some Sequence<String>) {
        var found: [[UInt8]] = []
        for value in extensions {
            let bytes = (value.hasPrefix(".") ? value.dropFirst() : Substring(value)).utf8.map(Self.lowercased)
            if !bytes.isEmpty, !found.contains(bytes) { found.append(bytes) }
        }
        self.extensions = found
    }

    public var isEmpty: Bool { extensions.isEmpty }

    /// Whether the name ends in one of the extensions.
    public func matches(_ name: ArraySlice<UInt8>) -> Bool {
        guard !extensions.isEmpty, let dot = name.lastIndex(of: UInt8(ascii: ".")),
              dot > name.startIndex, dot < name.endIndex - 1
        else { return false }
        let found = name[(dot + 1)...]
        return extensions.contains { known in
            known.count == found.count && zip(known, found).allSatisfy { $0 == Self.lowercased($1) }
        }
    }

    public func matches(_ name: String) -> Bool {
        matches(Array(name.utf8)[...])
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
    }
}

extension BulkWalker {
    /// The first item found inside `folder`, at any depth, whose name `names` matches, such as a
    /// library package an app manages that removing the folder would take along. The walk reads
    /// metadata only, never follows a symlink or enters another volume, and stops at the first
    /// match. Nil when nothing inside matches, when `folder` isn't a folder (a symlink to one
    /// included), or when `names` is empty; folders it can't read are passed over. Blocks: call it
    /// off the main thread.
    public static func firstItem(inside folder: String, named names: ExtensionMatcher, workerCount: Int = 2) -> String? {
        guard !names.isEmpty else { return nil }
        let sink = FirstMatch(names: names)
        BulkWalker(options: .init(workerCount: workerCount)).walk(rootPath: folder, sink: sink, cancellation: sink.cancellation)
        return sink.match
    }
}

/// Keeps the first entry whose name matches, and stops the walk there.
private final class FirstMatch: WalkSink {
    let names: ExtensionMatcher
    let cancellation = CancellationFlag()
    private let found = Mutex<String?>(nil)

    init(names: ExtensionMatcher) {
        self.names = names
    }

    var match: String? { found.withLock { $0 } }

    func begin(rootPath: String) -> UInt32 { 0 }

    func directoryRead(token: UInt32, path: String, batch: EntryBatch, descend: [Int]) -> [UInt32] {
        for index in 0 ..< batch.count where names.matches(batch.nameUTF8(at: index)) {
            let match = Paths.join(path, batch.name(at: index))
            found.withLock { if $0 == nil { $0 = match } }
            cancellation.cancel()
            break
        }
        return descend.map { _ in 0 }
    }

    func directoryFailed(token: UInt32, path: String, error: Int32) {}
}
