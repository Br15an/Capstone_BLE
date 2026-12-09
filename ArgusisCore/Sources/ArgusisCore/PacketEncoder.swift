import Foundation

extension Argusis {
    /// The range of raw values a stream can carry on the wire.
    public static func valueRange(_ stream: Stream) -> ClosedRange<Int> {
        let bits = stream.valueBytes * 8
        return stream.isUnsigned
            ? 0...((1 << bits) - 1)
            : -(1 << (bits - 1))...((1 << (bits - 1)) - 1)
    }

    /// Builds one Data notification, the inverse of `decodePacket`. Used by the simulated patch.
    ///
    /// Header `<BBHIIH` (stream, flags, seq, t_us, period_us, frames), then `values` frame-major
    /// in the stream's width, little-endian. `values` must fill whole frames and fit the stream's range.
    public static func encodePacket(stream: Stream, flags: UInt8 = 0, seq: UInt16, tUs: UInt32,
                                    periodUs: UInt32, frames: Int, values: [Int]) -> Data {
        precondition(frames > 0 && frames <= Int(UInt16.max), "frame count out of range")
        precondition(values.count % frames == 0, "values must fill whole frames")
        let width = stream.valueBytes
        let range = valueRange(stream)
        var data = Data(capacity: packetHeaderSize + values.count * width)
        data.append(stream.rawValue)
        data.append(flags)
        data.appendLE(seq)
        data.appendLE(tUs)
        data.appendLE(periodUs)
        data.appendLE(UInt16(frames))
        for value in values {
            precondition(range.contains(value), "value \(value) out of range for \(stream.name)")
            for byte in 0..<width {
                data.append(UInt8(truncatingIfNeeded: value >> (8 * byte)))
            }
        }
        return data
    }
}
