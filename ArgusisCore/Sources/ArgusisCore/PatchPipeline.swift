import Foundation

/// The patch layer's data path for one patch and one recording, with no Bluetooth or UI:
/// validate and decode (APP-1, APP-14), count what was received (APP-3), put each stream back in
/// order (APP-2), tag samples with their patch (APP-15), and seal them into segments.
///
/// The app passes every Data notification's bytes to `receive(_:)` and writes the segments it
/// returns. Tests and a simulator can drive it the same way.
public struct PatchPipeline {
    public struct Output {
        /// Packets to show and analyse, in order per stream. Includes battery frames.
        public var packets: [Argusis.Packet] = []
        /// Sealed segment files ready to be written, in order.
        public var segments: [Data] = []
    }

    public let patchID: String
    /// What reached the receive handler, for the loss check after the recording.
    public private(set) var ledger = LossLedger()
    /// Notifications that failed validation and were excluded from decoding.
    public private(set) var malformedPackets = 0

    private let cipher: SegmentCipher
    private let packetsPerSegment: Int
    private let reorderWindow: Int
    private var reorderers: [UInt8: PacketReorderer] = [:]
    private var pending: [StoredPacket] = []

    /// - Parameters:
    ///   - patchID: stored with every sample; at most 255 UTF-8 bytes.
    ///   - packetsPerSegment: packets per segment file.
    ///   - reorderWindow: packets each stream's reorder window may hold.
    public init(patchID: String, cipher: SegmentCipher, packetsPerSegment: Int = 256, reorderWindow: Int = 4) {
        precondition(patchID.utf8.count <= 255, "patch ID too long for the segment format")
        precondition(packetsPerSegment >= 1)
        self.patchID = patchID
        self.cipher = cipher
        self.packetsPerSegment = packetsPerSegment
        self.reorderWindow = reorderWindow
    }

    /// Handles one notification as it arrives.
    public mutating func receive(_ data: Data) throws -> Output {
        var output = Output()
        guard let packet = Argusis.decodePacket(data) else {
            malformedPackets += 1
            return output
        }
        // Battery frames are status, not samples: shown, but not reordered, counted or stored.
        guard packet.stream != Argusis.Stream.battery.rawValue else {
            output.packets.append(packet)
            return output
        }
        ledger.recordReceived(packet)

        var reorderer = reorderers[packet.stream] ?? PacketReorderer(maxHeld: reorderWindow)
        let released = reorderer.accept(packet)
        reorderers[packet.stream] = reorderer
        store(released, into: &output)
        while pending.count >= packetsPerSegment {
            try seal(count: packetsPerSegment, into: &output)
        }
        return output
    }

    /// Ends the recording: releases what each reorder window still holds and seals the rest.
    public mutating func finish() throws -> Output {
        var output = Output()
        for stream in reorderers.keys.sorted() {
            var reorderer = reorderers[stream]!
            let rest = reorderer.flush()
            reorderers[stream] = reorderer
            store(rest, into: &output)
        }
        while !pending.isEmpty {
            try seal(count: min(packetsPerSegment, pending.count), into: &output)
        }
        return output
    }

    /// Reorder-window counts for one stream, if it has sent anything.
    public func reorderStats(for stream: UInt8) -> PacketReorderer.Stats? {
        reorderers[stream]?.stats
    }

    private mutating func store(_ packets: [Argusis.Packet], into output: inout Output) {
        for packet in packets {
            pending.append(StoredPacket(patchID: patchID, packet: packet))
            output.packets.append(packet)
        }
    }

    /// Seals the oldest `count` pending packets. On failure they stay pending.
    private mutating func seal(count: Int, into output: inout Output) throws {
        let segment = try SegmentCodec.encode(Array(pending.prefix(count)), cipher: cipher)
        pending.removeFirst(count)
        output.segments.append(segment)
    }
}
