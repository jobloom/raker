import Darwin
import Foundation
import RakerModel

/// Writes files so that a crash never leaves a partial file under the final name.
enum DurableFile {
    /// Writes `data` to a new file at `url`: first to `temporaryName` in the same folder,
    /// flushed to the disk itself, then renamed into place without replacing anything, and the
    /// folder flushed so the rename lasts. Throws `SnapshotError.alreadyExists` when `url` exists.
    static func write(_ data: Data, to url: URL, temporaryName: String) throws {
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(temporaryName).path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lastError() }
        var renamed = false
        defer { if !renamed { unlink(temporary) } }
        do {
            try writeAll(data, to: descriptor)
            try flush(descriptor)
        } catch {
            close(descriptor)
            throw error
        }
        guard close(descriptor) == 0 else { throw lastError() }
        guard renamex_np(temporary, url.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw SnapshotError.alreadyExists }
            throw lastError()
        }
        renamed = true
        let folderDescriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folderDescriptor >= 0 {
            try? flush(folderDescriptor)
            close(folderDescriptor)
        }
    }

    /// Asks the drive to store everything written so far: fsync alone can leave it in the
    /// drive's cache. Falls back to fsync where F_FULLFSYNC isn't supported, as on some
    /// network volumes.
    static func flush(_ descriptor: Int32) throws {
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw lastError() }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw lastError()
                }
                offset += written
            }
        }
    }

    static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
