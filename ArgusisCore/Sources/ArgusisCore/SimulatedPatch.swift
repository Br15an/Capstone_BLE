import Foundation

/// A software patch that streams known samples (check 6, M1). Every value is a fixed function of
/// stream, channel and frame number, so saved data can be checked exactly. Faults can be injected:
/// packets lost over the air, duplicates, adjacent swaps and malformed notifications.
///
/// It produces the bytes a patch would send. Feed them to `PatchPipeline.receive(_:)`, the same
/// entry point the app's Bluetooth receive handler uses.
public struct SimulatedPatch: Sendable {
    public struct StreamSpec: Sendable {
        public var stream: Argusis.Stream
        public var channels: Int
        public var rateHz: Double
        public var framesPerPacket: Int

        public init(stream: Argusis.Stream, channels: Int, rateHz: Double, framesPerPacket: Int) {
            self.stream = stream
            self.channels = channels
            self.rateHz = rateHz
            self.framesPerPacket = framesPerPacket
        }

        var periodUs: UInt32 { UInt32((1e6 / rateHz).rounded()) }
    }

    /// Each fault applies to every Nth packet of each stream; nil turns it off.
    public struct Faults: Sendable {
        /// Never delivered, as if lost over the air.
        public var dropEvery: Int?
        /// Delivered twice.
        public var duplicateEvery: Int?
        /// Delivered after the packet that follows it.
        public var swapEvery: Int?
        /// Followed by a copy with its last byte cut off, which must be rejected.
        public var malformedEvery: Int?

        public init(dropEvery: Int? = nil, duplicateEvery: Int? = nil, swapEvery: Int? = nil, malformedEvery: Int? = nil) {
            self.dropEvery = dropEvery
            self.duplicateEvery = duplicateEvery
            self.swapEvery = swapEvery
            self.malformedEvery = malformedEvery
        }
    }

    /// What a run delivered, and the faults injected along the way.
    public struct Run: Sendable {
        public var deliveries: [Data] = []
        /// Packets generated, including those dropped.
        public var packetsGenerated = 0
        public var dropped = 0
        public var duplicated = 0
        public var swapped = 0
        public var malformed = 0
    }

    /// The agreed rate: EEG at 500 Hz with PPG on. Two EEG channels, PPG at 62.5 Hz, IMU at 120 Hz.
    /// EEG arrives in 72-frame batches, as on a patch.
    public static let agreedRate: [StreamSpec] = [
        StreamSpec(stream: .eeg, channels: 2, rateHz: 500, framesPerPacket: 72),
        StreamSpec(stream: .ppg, channels: 2, rateHz: 62.5, framesPerPacket: 9),
        StreamSpec(stream: .imu, channels: 6, rateHz: 120, framesPerPacket: 12),
    ]

    public let streams: [StreamSpec]
    /// Sequence number of each stream's first packet; set near 65535 to cross the wrap.
    public let startSeq: UInt16

    public init(streams: [StreamSpec] = SimulatedPatch.agreedRate, startSeq: UInt16 = 0) {
        precondition(Set(streams.map(\.stream)).count == streams.count, "one spec per stream")
        self.streams = streams
        self.startSeq = startSeq
    }

    /// The known value of one sample. Spread across the stream's whole range, so every bit of
    /// every value width is exercised.
    public static func expectedValue(stream: Argusis.Stream, channel: Int, frame: Int) -> Int {
        let range = Argusis.valueRange(stream)
        let span = range.upperBound - range.lowerBound + 1
        let mixed = frame &* 7919 &+ channel &* 104_729 &+ Int(stream.rawValue) &* 13
        return range.lowerBound + ((mixed % span) + span) % span
    }

    /// Generates `seconds` of data, in the order the packets complete across streams, with faults.
    public func run(seconds: Double, faults: Faults = Faults()) -> Run {
        var result = Run()
        var timed: [(time: Double, order: Int, data: Data)] = []
        var order = 0

        for spec in streams {
            let packets = Int(seconds * spec.rateHz) / spec.framesPerPacket
            result.packetsGenerated += packets
            var stream: [(time: Double, data: Data)] = []
            for index in 0..<packets {
                let number = index + 1
                if let every = faults.dropEvery, number % every == 0 {
                    result.dropped += 1
                    continue
                }
                stream.append((Double((index + 1) * spec.framesPerPacket) / spec.rateHz, packet(spec, index: index)))
            }
            if let every = faults.swapEvery {
                var i = every - 1
                while i + 1 < stream.count {
                    let first = stream[i].data
                    stream[i].data = stream[i + 1].data
                    stream[i + 1].data = first
                    result.swapped += 1
                    i += every
                }
            }
            for (index, item) in stream.enumerated() {
                let number = index + 1
                timed.append((item.time, order, item.data)); order += 1
                if let every = faults.duplicateEvery, number % every == 0 {
                    timed.append((item.time, order, item.data)); order += 1
                    result.duplicated += 1
                }
                if let every = faults.malformedEvery, number % every == 0 {
                    timed.append((item.time, order, item.data.dropLast())); order += 1
                    result.malformed += 1
                }
            }
        }
        result.deliveries = timed.sorted { ($0.time, $0.order) < ($1.time, $1.order) }.map(\.data)
        return result
    }

    private func packet(_ spec: StreamSpec, index: Int) -> Data {
        let firstFrame = index * spec.framesPerPacket
        var values: [Int] = []
        values.reserveCapacity(spec.framesPerPacket * spec.channels)
        for frame in firstFrame..<(firstFrame + spec.framesPerPacket) {
            for channel in 0..<spec.channels {
                values.append(Self.expectedValue(stream: spec.stream, channel: channel, frame: frame))
            }
        }
        let tUs = UInt32(truncatingIfNeeded: Int64((Double(firstFrame) * 1e6 / spec.rateHz).rounded()))
        return Argusis.encodePacket(stream: spec.stream, seq: startSeq &+ UInt16(truncatingIfNeeded: index),
                                    tUs: tUs, periodUs: spec.periodUs, frames: spec.framesPerPacket, values: values)
    }

    /// The result of checking saved data against the known values.
    public struct Check: Equatable, Sendable {
        public var packetsChecked = 0
        /// Samples whose saved value differs from the known value. Must be 0.
        public var valueMismatches = 0
        /// Packets saved with the wrong channel or frame count. Must be 0.
        public var shapeMismatches = 0
        /// Packets saved with the wrong patch ID. Must be 0.
        public var patchIDMismatches = 0
        /// Packets from a stream the simulator never sent. Must be 0.
        public var unknownStreamPackets = 0

        public var passed: Bool {
            packetsChecked > 0 && valueMismatches == 0 && shapeMismatches == 0
                && patchIDMismatches == 0 && unknownStreamPackets == 0
        }
    }

    /// Checks saved packets, in file order, against the known values and the patch ID.
    public func check(saved: [StoredPacket], patchID: String) -> Check {
        var result = Check()
        var unwrappers: [UInt8: SequenceUnwrapper] = [:]
        for packet in saved {
            guard let spec = streams.first(where: { $0.stream.rawValue == packet.stream }) else {
                result.unknownStreamPackets += 1
                continue
            }
            result.packetsChecked += 1
            if packet.patchID != patchID { result.patchIDMismatches += 1 }
            guard Int(packet.channels) == spec.channels, Int(packet.frames) == spec.framesPerPacket,
                  packet.values.count == spec.channels * spec.framesPerPacket else {
                result.shapeMismatches += 1
                continue
            }
            var unwrapper = unwrappers[packet.stream] ?? SequenceUnwrapper(anchor: startSeq)
            let index = Int(unwrapper.unwrap(packet.seq) - Int64(startSeq))
            unwrappers[packet.stream] = unwrapper

            let firstFrame = index * spec.framesPerPacket
            for (offset, value) in packet.values.enumerated() {
                let frame = firstFrame + offset / spec.channels
                let expected = Self.expectedValue(stream: spec.stream, channel: offset % spec.channels, frame: frame)
                if Int(value) != expected { result.valueMismatches += 1 }
            }
        }
        return result
    }
}
