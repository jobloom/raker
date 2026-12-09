import Darwin
import Foundation
import RakerFoundation
import RakerModel

/// Moves items to the Trash. Tests use a fake that moves items into a folder. Items come back
/// out through `PutBack`, which works the same for every Trash.
public protocol TrashService: Sendable {
    /// Moves an item to the Trash and returns its new path there.
    func moveToTrash(_ path: String) throws -> String
}

/// The user's Trash, through FileManager.
public struct SystemTrash: TrashService {
    public init() {}

    public func moveToTrash(_ path: String) throws -> String {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &resulting)
        return resulting?.path ?? path
    }
}

/// Moves an item out of a Trash folder and back into place: through open folders, never
/// through a symlink, and never over anything.
public enum PutBack {
    public enum Failure: Error, Equatable, Sendable {
        /// The item isn't in the Trash: gone, or another item took its name there.
        case notInTrash
        /// The Trash couldn't be read, for example without Full Disk Access, or isn't a real
        /// folder any more.
        case trashUnreadable
        /// Raker is emptying that Trash right now.
        case trashBusy
        /// Something already has that name in the folder. Nothing is ever replaced.
        case destinationTaken
        /// The folder isn't there, or the way to it goes through a symlink or a file.
        case destinationUnavailable
        /// The folder is on another volume than the Trash: items are moved back, never copied.
        case otherVolume
        /// Not a name a file can have.
        case invalidName
        case ioError(Int32)
    }

    /// Moves the item at `trashPath` into `folder` as `name`, and returns its new path.
    ///
    /// The item is looked up in its Trash folder, held open and locked, so it's never moved while
    /// Raker empties that Trash, and the move is a single rename that fails rather than replace
    /// anything already there, even a symlink. The folder is opened without following symlinks.
    /// - Parameters:
    ///   - identity: The item's device and inode in the Trash, when known: anything else that
    ///     took its name there stays.
    ///   - creatingFolder: Creates `folder` and any missing folders above it on the item's
    ///     volume, as putting an item back where it was needs.
    ///   - keepingBoth: When `name` is taken, uses the first free name of the form "name 2.ext".
    public static func move(
        _ trashPath: String,
        expecting identity: ItemIdentity?,
        toFolder folder: String,
        name: String,
        creatingFolder: Bool,
        keepingBoth: Bool = false
    ) -> Result<String, Failure> {
        guard isValidName(name) else { return .failure(.invalidName) }
        let trashName = Paths.lastComponent(trashPath)
        let trashFolder = (trashPath as NSString).deletingLastPathComponent
        guard trashPath.hasPrefix("/"), isValidName(trashName) else { return .failure(.notInTrash) }
        // Putting an item back into the Trash, or into a folder in it, isn't putting it back.
        if folder == trashFolder || folder.hasPrefix(trashFolder + "/") { return .failure(.destinationUnavailable) }
        let trash: OpenTrashFolder
        switch OpenTrashFolder.open(trashFolder, mode: .search, expecting: nil) {
        case .success(let opened): trash = opened
        case .failure(.busy): return .failure(.trashBusy)
        case .failure(.missing): return .failure(.notInTrash)
        case .failure(.accessDenied), .failure(.notAFolder), .failure(.changed): return .failure(.trashUnreadable)
        case .failure(.ioError(let code)): return .failure(.ioError(code))
        }
        // The open folder owns its descriptor and lock: keep it until the move is over.
        return withExtendedLifetime(trash) {
            move(trashName, in: trash.descriptor, expecting: identity, toFolder: folder, name: name,
                 creatingFolder: creatingFolder, keepingBoth: keepingBoth)
        }
    }

    /// The rest of `move`, with the Trash folder open and locked.
    private static func move(
        _ trashName: String,
        in trash: Int32,
        expecting identity: ItemIdentity?,
        toFolder folder: String,
        name: String,
        creatingFolder: Bool,
        keepingBoth: Bool
    ) -> Result<String, Failure> {
        var item = stat()
        guard fstatat(trash, trashName, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
            switch errno {
            case ENOENT: return .failure(.notInTrash)
            case EACCES, EPERM: return .failure(.trashUnreadable)
            case let code: return .failure(.ioError(code))
            }
        }
        if let identity, item.st_dev != identity.device || item.st_ino != identity.inode { return .failure(.notInTrash) }

        let destination: Int32
        switch FolderPath.open(folder, mode: .search, creatingMissingOn: creatingFolder ? item.st_dev : nil) {
        case .success(let opened): destination = opened
        case .failure(.ioError(let code)): return .failure(.ioError(code))
        case .failure(.missing), .failure(.notAFolder), .failure(.accessDenied): return .failure(.destinationUnavailable)
        }
        defer { close(destination) }
        var folderInfo = stat()
        var trashInfo = stat()
        guard fstat(destination, &folderInfo) == 0, fstat(trash, &trashInfo) == 0 else { return .failure(.ioError(errno)) }
        guard folderInfo.st_dev == item.st_dev else { return .failure(.otherVolume) }
        // The Trash folder itself, however its path was spelled.
        guard folderInfo.st_ino != trashInfo.st_ino || folderInfo.st_dev != trashInfo.st_dev else {
            return .failure(.destinationUnavailable)
        }

        for number in 1 ... (keepingBoth ? maximumNumber : 1) {
            let candidate = numbered(name, number)
            guard isValidName(candidate) else { break }
            if renameatx_np(trash, trashName, destination, candidate, UInt32(RENAME_EXCL)) == 0 {
                return .success(Paths.join(folder, candidate))
            }
            switch errno {
            case EEXIST: continue
            case ENOENT: return .failure(.notInTrash)
            case EXDEV: return .failure(.otherVolume)
            case EACCES, EPERM: return .failure(.destinationUnavailable)
            case let code: return .failure(.ioError(code))
            }
        }
        return .failure(.destinationTaken)
    }

    /// The first name `move(… keepingBoth: true)` would use in `folder` now: `name` when it's
    /// free, else "name 2.ext" and so on. Only a suggestion, for a question such as "Put back
    /// as…": the move itself checks again and never replaces anything. Nil when the folder
    /// can't be read or every name up to the limit is taken.
    public static func freeName(for name: String, in folder: String) -> String? {
        guard isValidName(name), case .success(let opened) = FolderPath.open(folder, mode: .search) else { return nil }
        defer { close(opened) }
        for number in 1 ... maximumNumber {
            let candidate = numbered(name, number)
            guard isValidName(candidate) else { return nil }
            var info = stat()
            if fstatat(opened, candidate, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return candidate }
        }
        return nil
    }

    /// How far "name 2.ext", "name 3.ext"… go before giving up.
    static let maximumNumber = 999

    /// "report.pdf" for 1, "report 2.pdf" for 2; a name that starts with a dot or has none
    /// gets the number at its end.
    static func numbered(_ name: String, _ number: Int) -> String {
        guard number > 1 else { return name }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\(name) \(number)" }
        return "\(name[..<dot]) \(number)\(name[dot...])"
    }

    /// A name a file can have: not empty, not "." or "..", without a slash or a NUL, and at
    /// most 255 bytes.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
            && name.utf8.count <= Int(NAME_MAX)
    }
}
