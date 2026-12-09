import Foundation

/// Puts one stream's packets back in sequence order before they are stored (APP-2).
///
/// - **Start of stream:** nothing is released until the window has filled, so the stream
///   starts at its earliest sequence number even if the first packets arrive out of order.
///   A session therefore begins after up to `maxHeld` packets (about one second of EEG).
/// - **Early packets:** a packet that arrives ahead of the next expected number waits until the
///   numbers before it arrive, for at most `maxHeld` packets.
/// - **Discards:** a packet that arrives again, or after its place has been released, is dropped.
/// - **Gaps:** if the window fills while a number is still missing, that number is given up on
///   and counted as skipped. A packet that turns up after that is discarded.
///
/// Packets the reorderer never receives (lost over the air) are never delivered, so they are not
/// app loss. Discarded packets were delivered to the app, so they are.
///
/// Sequence numbers are 16-bit and wrap around. Each stream needs its own reorderer, because
/// `seq` counts per stream.
public struct PacketReorderer: Sendable {
    public struct Stats: Equatable, Sendable {
        /// Packets that arrived ahead of the next expected number and waited for the gap before them.
        public var early = 0
        /// Packets dropped as duplicates, or because they arrived after their place was released.
        public var discarded = 0
        /// Sequence numbers given up on because the window filled or the stream was flushed.
        public var skipped = 0
    }

    public private(set) var stats = Stats()
    /// Most packets held at once. Four packets are about 1.2 s at 250 Hz with 72-frame packets, so the
    /// start-up wait stays inside the 3 s first-sample limit (APP-6).
    public let maxHeld: Int

    /// The sequence number to release next; nil until the stream has started.
    private var next: UInt16?
    /// The first sequence number that arrived, used to pick the start of the stream.
    private var firstArrival: UInt16?
    private var held: [UInt16: Argusis.Packet] = [:]

    public init(maxHeld: Int = 4) {
        precondition(maxHeld >= 1, "the window must hold at least one packet")
        self.maxHeld = maxHeld
    }

    /// Takes one arriving packet and returns the packets that can now be stored, in order.
    public mutating func accept(_ packet: Argusis.Packet) -> [Argusis.Packet] {
        guard let expected = next else {
            if firstArrival == nil { firstArrival = packet.seq }
            guard held[packet.seq] == nil else {
                stats.discarded += 1
                return []
            }
            held[packet.seq] = packet
            guard held.count > maxHeld else { return [] }
            return startAtEarliestHeld()
        }

        // Signed distance ahead of the next expected number: negative means behind it.
        let distance = Int16(bitPattern: packet.seq &- expected)
        if distance < 0 || held[packet.seq] != nil {
            stats.discarded += 1
            return []
        }
        if distance == 0 {
            next = expected &+ 1
            return [packet] + releaseInOrder()
        }
        held[packet.seq] = packet
        stats.early += 1
        var out: [Argusis.Packet] = []
        while held.count > maxHeld {
            out += skipToEarliestHeld()
        }
        return out
    }

    /// Releases everything still held, giving up on any numbers still missing.
    /// Call when the stream stops, so nothing received is left behind.
    public mutating func flush() -> [Argusis.Packet] {
        var out: [Argusis.Packet] = []
        if next == nil { out += startAtEarliestHeld() }
        while !held.isEmpty {
            out += skipToEarliestHeld()
        }
        return out
    }

    /// Starts the stream at the held packet that comes first, measured from the first arrival.
    private mutating func startAtEarliestHeld() -> [Argusis.Packet] {
        guard let anchor = firstArrival, let start = held.keys.min(by: {
            Int16(bitPattern: $0 &- anchor) < Int16(bitPattern: $1 &- anchor)
        }) else { return [] }
        next = start
        var out = releaseInOrder()
        while held.count > maxHeld {
            out += skipToEarliestHeld()
        }
        return out
    }

    /// Gives up on the numbers before the earliest held packet and releases from there.
    private mutating func skipToEarliestHeld() -> [Argusis.Packet] {
        guard let expected = next, let earliest = held.keys.min(by: {
            UInt16($0 &- expected) < UInt16($1 &- expected)
        }) else { return [] }
        stats.skipped += Int(UInt16(earliest &- expected))
        next = earliest
        return releaseInOrder()
    }

    /// Releases held packets for as long as they continue the sequence.
    private mutating func releaseInOrder() -> [Argusis.Packet] {
        var out: [Argusis.Packet] = []
        while let expected = next, let packet = held.removeValue(forKey: expected) {
            out.append(packet)
            next = expected &+ 1
        }
        return out
    }
}
