import Foundation

/// Extends 16-bit sequence numbers to a running count, taking each number as the one nearest the
/// last, so ordering survives the wrap from 65535 to 0 (about every 2.6 h of EEG).
struct SequenceUnwrapper: Sendable {
    private var last: Int64

    /// Starts at `anchor`; ledgers that must agree start from the same anchor.
    init(anchor: UInt16) {
        last = Int64(anchor)
    }

    mutating func unwrap(_ seq: UInt16) -> Int64 {
        let delta = Int16(bitPattern: seq &- UInt16(truncatingIfNeeded: last))
        last += Int64(delta)
        return last
    }
}

/// One slot per unwrapped sequence number, growing in either direction. A slot holds the
/// packet's sample count plus one, so 0 means "not seen".
struct SequenceSlots: Sendable {
    private(set) var base: Int64 = 0
    private(set) var slots: [UInt16] = []

    /// The stored count + 1 at `seq`, or 0.
    func value(at seq: Int64) -> UInt16 {
        let index = seq - base
        return index >= 0 && index < Int64(slots.count) ? slots[Int(index)] : 0
    }

    /// Sets the slot; returns false if it was already set.
    mutating func set(_ seq: Int64, samples: Int) -> Bool {
        if slots.isEmpty {
            base = seq
        } else if seq < base {
            slots.insert(contentsOf: repeatElement(0, count: Int(base - seq)), at: 0)
            base = seq
        }
        let index = Int(seq - base)
        if index >= slots.count {
            slots.append(contentsOf: repeatElement(0, count: index - slots.count + 1))
        }
        guard slots[index] == 0 else { return false }
        slots[index] = UInt16(clamping: samples + 1)
        return true
    }
}

/// Records which valid packets reached the receive handler, independently of the reorder window
/// and storage, then checks the saved segments against it (APP-3, VT-02).
///
/// Follows the blueprint's sample-loss definition: unique valid samples delivered to the receive
/// handler count once, valid samples discarded by the app count as loss, and samples that never
/// reached the handler are excluded. Battery frames are status, not sensor samples, so they are
/// not counted.
public struct LossLedger: Sendable {
    private struct StreamLedger: Sendable {
        let anchor: UInt16
        var unwrapper: SequenceUnwrapper
        var received = SequenceSlots()
        var duplicateDeliveries = 0

        init(anchor: UInt16) {
            self.anchor = anchor
            unwrapper = SequenceUnwrapper(anchor: anchor)
        }
    }

    private var streams: [UInt8: StreamLedger] = [:]

    public init() {}

    /// Notes a valid packet as it reaches the receive handler.
    public mutating func recordReceived(_ packet: Argusis.Packet) {
        guard packet.stream != Argusis.Stream.battery.rawValue else { return }
        var ledger = streams[packet.stream] ?? StreamLedger(anchor: packet.seq)
        let seq = ledger.unwrapper.unwrap(packet.seq)
        if !ledger.received.set(seq, samples: packet.frames * packet.channels) {
            ledger.duplicateDeliveries += 1
        }
        streams[packet.stream] = ledger
    }

    /// Compares the saved packets, in file order, with what was received.
    public func report(saved: [StoredPacket]) -> LossReport {
        var savedByStream: [UInt8: [StoredPacket]] = [:]
        for packet in saved where packet.stream != Argusis.Stream.battery.rawValue {
            savedByStream[packet.stream, default: []].append(packet)
        }

        let streamIDs = Set(streams.keys).union(savedByStream.keys).sorted()
        let results = streamIDs.map { id -> LossReport.StreamResult in
            let packets = savedByStream[id] ?? []
            guard let ledger = streams[id] else {
                // Saved but never received: everything is unexpected.
                let samples = packets.reduce(0) { $0 + Int($1.frames) * Int($1.channels) }
                return LossReport.StreamResult(stream: id, receivedSamples: 0, savedSamples: 0,
                                               missingSamples: 0, duplicateDeliveries: 0,
                                               unexpectedSamples: samples, outOfOrderPackets: 0,
                                               duplicateSavedPackets: 0)
            }

            var unwrapper = SequenceUnwrapper(anchor: ledger.anchor)
            var seen = SequenceSlots()
            var lastSeq: Int64?
            var savedSamples = 0, unexpected = 0, outOfOrder = 0, duplicateSaved = 0
            for packet in packets {
                let seq = unwrapper.unwrap(packet.seq)
                let samples = Int(packet.frames) * Int(packet.channels)
                guard seen.set(seq, samples: samples) else {
                    duplicateSaved += 1
                    continue
                }
                if let lastSeq, seq < lastSeq {
                    outOfOrder += 1
                }
                lastSeq = max(lastSeq ?? seq, seq)
                if ledger.received.value(at: seq) == 0 {
                    unexpected += samples
                } else {
                    savedSamples += samples
                }
            }

            var receivedSamples = 0, missing = 0
            for (offset, slot) in ledger.received.slots.enumerated() where slot != 0 {
                let samples = Int(slot) - 1
                receivedSamples += samples
                if seen.value(at: ledger.received.base + Int64(offset)) == 0 {
                    missing += samples
                }
            }
            return LossReport.StreamResult(stream: id, receivedSamples: receivedSamples,
                                           savedSamples: savedSamples, missingSamples: missing,
                                           duplicateDeliveries: ledger.duplicateDeliveries,
                                           unexpectedSamples: unexpected, outOfOrderPackets: outOfOrder,
                                           duplicateSavedPackets: duplicateSaved)
        }
        return LossReport(streams: results)
    }
}

/// The result of comparing received and saved samples for one recording.
public struct LossReport: Codable, Equatable, Sendable {
    /// App-introduced loss must stay below this percentage (APP-3).
    public static let thresholdPercent = 0.1

    public struct StreamResult: Codable, Equatable, Sendable {
        public var stream: UInt8
        /// Unique valid samples that reached the receive handler.
        public var receivedSamples: Int
        /// Received samples found in the saved segments.
        public var savedSamples: Int
        /// Received samples missing from the saved segments: app-introduced loss.
        public var missingSamples: Int
        /// Packets delivered more than once (counted once in `receivedSamples`).
        public var duplicateDeliveries: Int
        /// Saved samples that were never received. Must be 0.
        public var unexpectedSamples: Int
        /// Saved packets earlier in sequence than one saved before them. Must be 0 (APP-2).
        public var outOfOrderPackets: Int
        /// Saved packets repeated. Must be 0 (APP-2).
        public var duplicateSavedPackets: Int
    }

    public var streams: [StreamResult]
    public var receivedSamples: Int
    public var missingSamples: Int
    /// Missing as a percentage of received; nil when nothing was received, which gives no result.
    public var lossPercent: Double?
    /// Nil when nothing was received. Passes only with loss below the threshold and nothing
    /// unexpected, duplicated or out of order in the saved data.
    public var passed: Bool?

    public init(streams: [StreamResult]) {
        self.streams = streams
        receivedSamples = streams.reduce(0) { $0 + $1.receivedSamples }
        missingSamples = streams.reduce(0) { $0 + $1.missingSamples }
        guard receivedSamples > 0 else {
            lossPercent = nil
            passed = nil
            return
        }
        let loss = Double(missingSamples) / Double(receivedSamples) * 100
        lossPercent = loss
        passed = loss < Self.thresholdPercent && streams.allSatisfy {
            $0.unexpectedSamples == 0 && $0.outOfOrderPackets == 0 && $0.duplicateSavedPackets == 0
        }
    }
}
