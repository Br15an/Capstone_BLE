import CryptoKit
import Foundation

/// One decoded sample packet as the Local Buffer stores it: which patch it came from, plus the
/// header fields and the values (frame-major, `channels` values per frame). Values are `Int32`,
/// which holds every stream's range (24-bit EEG, 32-bit TEMP, unsigned 16-bit spectral).
public struct StoredPacket: Equatable, Sendable {
    public var patchID: String
    public var stream: UInt8
    public var seq: UInt16
    public var tUs: UInt32
    public var periodUs: UInt32
    public var frames: UInt16
    public var channels: UInt8
    public var values: [Int32]

    public init(patchID: String, stream: UInt8, seq: UInt16, tUs: UInt32, periodUs: UInt32,
                frames: UInt16, channels: UInt8, values: [Int32]) {
        self.patchID = patchID
        self.stream = stream
        self.seq = seq
        self.tUs = tUs
        self.periodUs = periodUs
        self.frames = frames
        self.channels = channels
        self.values = values
    }

    public init(patchID: String, packet: Argusis.Packet) {
        self.init(patchID: patchID, stream: packet.stream, seq: packet.seq, tUs: packet.tUs,
                  periodUs: packet.periodUs, frames: UInt16(truncatingIfNeeded: packet.frames),
                  channels: UInt8(truncatingIfNeeded: packet.channels),
                  // Every stream's values fit in 32 bits, so this conversion never truncates.
                  values: packet.values.map { Int32(truncatingIfNeeded: $0) })
    }
}

/// Protects the bytes of a segment file. The header is passed as associated data, so changing
/// it makes an encrypted segment fail to open.
public protocol SegmentCipher: Sendable {
    var format: StorageFormat { get }
    func seal(_ payload: Data, header: Data) throws -> Data
    func open(_ sealed: Data, header: Data) throws -> Data
}

/// Which protection a segment file uses. Stored in the file header, so a file is always read
/// the way it was written.
public enum StorageFormat: UInt8, Sendable {
    case plain = 0
    case encrypted = 1
}

/// Test mode: stores the payload as it is, with no encryption.
public struct PlainCipher: SegmentCipher {
    public let format = StorageFormat.plain

    public init() {}

    public func seal(_ payload: Data, header: Data) throws -> Data { payload }
    public func open(_ sealed: Data, header: Data) throws -> Data { sealed }
}

/// AES-256-GCM. Each seal uses a fresh random nonce, and `combined` holds nonce, ciphertext and tag.
public struct AESGCMCipher: SegmentCipher {
    public let format = StorageFormat.encrypted
    private let key: SymmetricKey

    public init(key: SymmetricKey) {
        self.key = key
    }

    public func seal(_ payload: Data, header: Data) throws -> Data {
        try AES.GCM.seal(payload, using: key, authenticating: header).combined!
    }

    public func open(_ sealed: Data, header: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: sealed)
        return try AES.GCM.open(box, using: key, authenticating: header)
    }
}

public enum SegmentError: Error, Equatable {
    case badMagic
    case unsupportedVersion(UInt8)
    case unknownFormat(UInt8)
    case truncated
    /// An encrypted segment was read without a key.
    case missingKey
}

/// Segment files: a short header, then the packets, either as they are (plain) or sealed
/// (encrypted). Each segment is sealed on its own, so a damaged file loses only its own packets.
///
/// Layout: `ARGS` (4 bytes), version (1), format (1), reserved (2), then the payload. Integers
/// are little-endian. Each packet is: patch ID length (1) and UTF-8 patch ID, stream (1), seq (2),
/// t_us (4), period_us (4), frames (2), channels (1), value count (4), then each value (4).
public enum SegmentCodec {
    public static let version: UInt8 = 1
    static let magic = Data("ARGS".utf8)
    static let headerSize = 8

    public static func encode(_ packets: [StoredPacket], cipher: SegmentCipher) throws -> Data {
        var header = magic
        header.append(version)
        header.append(cipher.format.rawValue)
        header.append(contentsOf: [0, 0])
        let payload = try serialize(packets)
        return header + (try cipher.seal(payload, header: header))
    }

    /// Reads a segment. An encrypted segment needs `key`; a plain one ignores it.
    public static func decode(_ file: Data, key: SymmetricKey?) throws -> [StoredPacket] {
        let bytes = [UInt8](file)
        guard bytes.count >= headerSize else { throw SegmentError.truncated }
        let header = Data(bytes[0..<headerSize])
        guard header.prefix(4) == magic else { throw SegmentError.badMagic }
        guard bytes[4] == version else { throw SegmentError.unsupportedVersion(bytes[4]) }
        guard let format = StorageFormat(rawValue: bytes[5]) else { throw SegmentError.unknownFormat(bytes[5]) }
        let body = Data(bytes[headerSize...])

        let payload: Data
        switch format {
        case .plain:
            payload = body
        case .encrypted:
            guard let key else { throw SegmentError.missingKey }
            payload = try AESGCMCipher(key: key).open(body, header: header)
        }
        return try parse(payload)
    }

    /// The protection a segment was written with, from its header alone (no key needed).
    public static func format(of file: Data) -> StorageFormat? {
        let bytes = [UInt8](file.prefix(headerSize))
        guard bytes.count == headerSize, Data(bytes.prefix(4)) == magic else { return nil }
        return StorageFormat(rawValue: bytes[5])
    }

    /// SHA-256 of the bytes, as lower-case hex: the checksum the upload step compares.
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Records

    private static func serialize(_ packets: [StoredPacket]) throws -> Data {
        var out = Data()
        for packet in packets {
            let id = Data(packet.patchID.utf8)
            guard id.count <= 255 else { throw SegmentError.truncated }
            out.append(UInt8(id.count))
            out.append(id)
            out.append(packet.stream)
            out.appendLE(packet.seq)
            out.appendLE(packet.tUs)
            out.appendLE(packet.periodUs)
            out.appendLE(packet.frames)
            out.append(packet.channels)
            out.appendLE(UInt32(packet.values.count))
            for value in packet.values {
                out.appendLE(value)
            }
        }
        return out
    }

    private static func parse(_ payload: Data) throws -> [StoredPacket] {
        var reader = SegmentReader(bytes: [UInt8](payload))
        var packets: [StoredPacket] = []
        while !reader.isAtEnd {
            let idLength = Int(try reader.read(UInt8.self))
            let patchID = String(decoding: try reader.take(idLength), as: UTF8.self)
            let stream = try reader.read(UInt8.self)
            let seq = try reader.read(UInt16.self)
            let tUs = try reader.read(UInt32.self)
            let periodUs = try reader.read(UInt32.self)
            let frames = try reader.read(UInt16.self)
            let channels = try reader.read(UInt8.self)
            let count = Int(try reader.read(UInt32.self))
            var values: [Int32] = []
            values.reserveCapacity(count)
            for _ in 0..<count {
                values.append(try reader.read(Int32.self))
            }
            packets.append(StoredPacket(patchID: patchID, stream: stream, seq: seq, tUs: tUs,
                                        periodUs: periodUs, frames: frames, channels: channels, values: values))
        }
        return packets
    }
}

/// Little-endian reader over a segment payload. Every read is bounds-checked.
private struct SegmentReader {
    let bytes: [UInt8]
    private(set) var offset = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { offset == bytes.count }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= bytes.count - offset else { throw SegmentError.truncated }
        let slice = Array(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    /// Reads in place, without copying the bytes out: this runs for every stored value.
    mutating func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard size <= bytes.count - offset else { throw SegmentError.truncated }
        var raw: UInt64 = 0
        for i in 0..<size {
            raw |= UInt64(bytes[offset + i]) << (8 * i)
        }
        offset += size
        return T(truncatingIfNeeded: raw)
    }
}
