import Compression
import CryptoKit
import Foundation
import RakerModel

/// Versioned binary plist + LZFSE, with a bounded decoder and a SHA-256 payload check.
public enum SnapshotCodec {
    public static let maximumBytes = 64 * 1_024 * 1_024
    private static let magic = Data("RAKERSNP".utf8)
    private static let headerSize = 8 + 2 + 8 + 8 + 32
    public static let maximumEncodedBytes = maximumBytes + headerSize

    public static func encode(_ snapshot: ScanSnapshot) throws -> Data {
        try snapshot.validate()
        let pathBytes =
            snapshot.entries.reduce(0) { $0 + $1.relativePath.utf8.count + 160 }
            + snapshot.summary.skipped.reduce(0) { $0 + $1.path.utf8.count + 128 }
            + snapshot.summary.unmeasuredPaths.reduce(0) { $0 + $1.utf8.count + 64 }
        guard pathBytes <= maximumBytes / 2 else { throw SnapshotError.tooLarge }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(snapshot)
        guard payload.count <= maximumBytes else { throw SnapshotError.tooLarge }
        let compressed = try (payload as NSData).compressed(using: .lzfse) as Data
        guard compressed.count <= maximumBytes else { throw SnapshotError.tooLarge }
        var encoded = magic
        encoded.append(contentsOf: [1, 0])
        var length = UInt64(payload.count).littleEndian
        withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
        var compressedLength = UInt64(compressed.count).littleEndian
        withUnsafeBytes(of: &compressedLength) { encoded.append(contentsOf: $0) }
        encoded.append(contentsOf: SHA256.hash(data: payload))
        encoded.append(compressed)
        return encoded
    }

    public static func decode(_ encoded: Data) throws -> ScanSnapshot {
        guard encoded.count > headerSize, encoded.count <= maximumBytes + headerSize,
            encoded.prefix(8) == magic
        else { throw SnapshotError.invalidData }
        let start = encoded.startIndex
        guard encoded[start + 8] == 1, encoded[start + 9] == 0 else {
            throw SnapshotError.unsupportedVersion
        }
        let length = encoded[(start + 10)..<(start + 18)].enumerated().reduce(UInt64(0)) {
            $0 | (UInt64($1.element) << ($1.offset * 8))
        }
        guard length > 0, length <= maximumBytes else { throw SnapshotError.tooLarge }
        let compressedLength = encoded[(start + 18)..<(start + 26)].enumerated().reduce(UInt64(0)) {
            $0 | (UInt64($1.element) << ($1.offset * 8))
        }
        guard compressedLength == UInt64(encoded.count - headerSize) else { throw SnapshotError.invalidData }
        // One extra byte distinguishes an oversized stream from the expected exact length.
        var payload = Data(count: Int(length) + 1)
        let written = payload.withUnsafeMutableBytes { output in
            encoded.withUnsafeBytes { input in
                compression_decode_buffer(
                    output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                    input.baseAddress!.advanced(by: headerSize).assumingMemoryBound(to: UInt8.self),
                    encoded.count - headerSize, nil, COMPRESSION_LZFSE)
            }
        }
        guard written == Int(length) else { throw SnapshotError.invalidData }
        payload.removeLast()
        guard
            Data(SHA256.hash(data: payload)) == encoded.subdata(in: (start + 26)..<(start + headerSize))
        else { throw SnapshotError.invalidData }
        let snapshot: ScanSnapshot
        do { snapshot = try PropertyListDecoder().decode(ScanSnapshot.self, from: payload) } catch {
            throw SnapshotError.invalidData
        }
        try snapshot.validate()
        return snapshot
    }
}
