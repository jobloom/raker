import Compression
import CryptoKit
import Foundation
import RakerModel

/// A saved scan's file: "RAKERSNP", the format version (UInt16), the payload's length and the
/// compressed length (UInt64), all little-endian, the payload's SHA-256, then the payload
/// compressed with LZFSE. The payload is a binary property list of the version's file types;
/// version 1 is `SnapshotFileV1`.
enum SnapshotCodec {
    static let currentVersion = 1
    static let magic = Data("RAKERSNP".utf8)
    static let headerSize = 8 + 2 + 8 + 8 + 32
    /// Room for LZFSE's worst case on data that doesn't compress.
    static let maximumFileBytes = headerSize + ScanSnapshot.maximumPayloadBytes + ScanSnapshot.maximumPayloadBytes / 16

    struct Encoded {
        let data: Data
        /// The uncompressed payload's size, which `ScanSnapshot.maximumPayloadBytes` limits.
        let payloadBytes: Int
    }

    /// Encodes a saved scan as a version 1 file. Doesn't check the size limit; callers do.
    static func encode(_ snapshot: ScanSnapshot) throws -> Encoded {
        try encode(SnapshotFileV1(snapshot))
    }

    static func encode(_ file: SnapshotFileV1) throws -> Encoded {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload: Data
        let compressed: Data
        do {
            payload = try encoder.encode(file)
            compressed = try (payload as NSData).compressed(using: .lzfse) as Data
        } catch {
            throw SnapshotError.captureFailed("its contents couldn't be encoded")
        }
        guard headerSize + compressed.count <= maximumFileBytes else {
            throw SnapshotError.captureFailed("its contents don't compress")
        }
        var data = Data(capacity: headerSize + compressed.count)
        data.append(magic)
        data.appendLittleEndian(UInt16(currentVersion))
        data.appendLittleEndian(UInt64(payload.count))
        data.appendLittleEndian(UInt64(compressed.count))
        data.append(contentsOf: SHA256.hash(data: payload))
        data.append(compressed)
        return Encoded(data: data, payloadBytes: payload.count)
    }

    /// Decodes a file, checking its framing, length, checksum and contents before returning
    /// anything. Throws `unsupportedVersion` for another format version and `damaged` for
    /// everything else that's wrong.
    static func decode(_ data: Data) throws -> ScanSnapshot {
        guard data.count >= headerSize, data.count <= maximumFileBytes, data.prefix(magic.count) == magic else {
            throw SnapshotError.damaged
        }
        let start = data.startIndex
        let version = Int(data.littleEndian(UInt16.self, at: start + 8))
        guard version != 0 else { throw SnapshotError.damaged }
        guard version == currentVersion else { throw SnapshotError.unsupportedVersion(version) }
        let length = data.littleEndian(UInt64.self, at: start + 10)
        let compressedLength = data.littleEndian(UInt64.self, at: start + 18)
        guard length > 0, length <= UInt64(ScanSnapshot.maximumPayloadBytes),
            compressedLength == UInt64(data.count - headerSize)
        else { throw SnapshotError.damaged }
        // One extra byte tells a stream longer than declared from one of exactly that length.
        var payload = Data(count: Int(length) + 1)
        let written = payload.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                compression_decode_buffer(
                    output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                    input.baseAddress!.advanced(by: headerSize).assumingMemoryBound(to: UInt8.self),
                    input.count - headerSize, nil, COMPRESSION_LZFSE)
            }
        }
        guard written == Int(length) else { throw SnapshotError.damaged }
        payload.removeLast()
        guard Data(SHA256.hash(data: payload)) == data[(start + 26)..<(start + headerSize)] else {
            throw SnapshotError.damaged
        }
        let file: SnapshotFileV1
        do { file = try PropertyListDecoder().decode(SnapshotFileV1.self, from: payload) } catch {
            throw SnapshotError.damaged
        }
        let snapshot = try file.snapshot()
        guard snapshot.invariantViolation() == nil else { throw SnapshotError.damaged }
        return snapshot
    }
}

extension Data {
    fileprivate func littleEndian<Value: FixedWidthInteger>(_: Value.Type, at offset: Index) -> Value {
        self[offset..<offset + MemoryLayout<Value>.size].reversed().reduce(Value(0)) { $0 << 8 | Value($1) }
    }

    fileprivate mutating func appendLittleEndian<Value: FixedWidthInteger>(_ value: Value) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
