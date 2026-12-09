import Foundation

/// Raw capture files (check 7): every Data notification exactly as it reached the receive handler,
/// before validation, so an independent decoder can be run on the same bytes.
///
/// Layout: `ARGR` (4 bytes), version (1), reserved (3), then one record per notification:
/// length (u16, little-endian) and the notification's bytes.
public enum RawCaptureFormat {
    public static let version: UInt8 = 1
    static let magic = Data("ARGR".utf8)

    /// The 8-byte header a capture file starts with.
    public static var header: Data {
        magic + Data([version, 0, 0, 0])
    }

    /// One notification as a record.
    public static func record(_ notification: Data) -> Data {
        precondition(notification.count <= Int(UInt16.max), "notification too long to capture")
        var out = Data(capacity: 2 + notification.count)
        out.appendLE(UInt16(notification.count))
        out.append(notification)
        return out
    }

    /// All notifications in a capture file, in the order they arrived.
    public static func parse(_ file: Data) throws -> [Data] {
        let bytes = [UInt8](file)
        guard bytes.count >= 8 else { throw SegmentError.truncated }
        guard Data(bytes[0..<4]) == magic else { throw SegmentError.badMagic }
        guard bytes[4] == version else { throw SegmentError.unsupportedVersion(bytes[4]) }
        var notifications: [Data] = []
        var offset = 8
        while offset < bytes.count {
            guard offset + 2 <= bytes.count else { throw SegmentError.truncated }
            let length = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
            offset += 2
            guard offset + length <= bytes.count else { throw SegmentError.truncated }
            notifications.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        return notifications
    }
}
