import CryptoKit
import Foundation
import Testing
@testable import ArgusisCore

/// APP-3 / VT-02: app-introduced sample loss after the buffer is flushed, computed with the
/// blueprint's definition, through the same pipeline the app uses.
@Suite("APP-3 Pipeline and loss check (VT-02)")
struct PatchPipelineTests {
    private let patchID = "PATCH-A"

    /// An EEG packet (24-bit values) whose values are derived from its sequence number.
    private func eeg(_ seq: UInt16, frames: Int = 4, channels: Int = 2) -> Data {
        var data = Data([Argusis.Stream.eeg.rawValue, 0])
        data.appendLE(seq)
        data.appendLE(UInt32(truncatingIfNeeded: Int(seq) * 8000))
        data.appendLE(UInt32(2000))
        data.appendLE(UInt16(frames))
        for i in 0..<(frames * channels) {
            let value = (Int(seq) * 100 + i) & 0x7F_FFFF
            data.append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value >> 16)])
        }
        return data
    }

    private func battery(_ seq: UInt16) -> Data {
        var data = Data([Argusis.Stream.battery.rawValue, 0])
        data.appendLE(seq)
        data.appendLE(UInt32(0))
        data.appendLE(UInt32(10_000_000))
        data.appendLE(UInt16(1))
        data.append(contentsOf: [1, 0xFF, 1, 2])
        return data
    }

    /// Runs deliveries through a pipeline, finishes it, and reads the segments back.
    private func run(_ deliveries: [Data], cipher: SegmentCipher = PlainCipher(), key: SymmetricKey? = nil,
                     packetsPerSegment: Int = 5, window: Int = 4)
        throws -> (pipeline: PatchPipeline, segments: [Data], saved: [StoredPacket], shown: [Argusis.Packet]) {
        var pipeline = PatchPipeline(patchID: patchID, cipher: cipher,
                                     packetsPerSegment: packetsPerSegment, reorderWindow: window)
        var segments: [Data] = []
        var shown: [Argusis.Packet] = []
        for data in deliveries {
            let output = try pipeline.receive(data)
            segments += output.segments
            shown += output.packets
        }
        let last = try pipeline.finish()
        segments += last.segments
        shown += last.packets
        let saved = try segments.flatMap { try SegmentCodec.decode($0, key: key) }
        return (pipeline, segments, saved, shown)
    }

    @Test("An in-order recording saves every sample exactly, split into segments")
    func inOrderSavesEverything() throws {
        let deliveries = (1...20).map { eeg(UInt16($0)) }
        let result = try run(deliveries)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(result.segments.count == 4)
        #expect(report.receivedSamples == 20 * 8)
        #expect(report.lossPercent == 0)
        #expect(report.passed == true)
        #expect(result.saved.map(\.seq) == (1...20).map { UInt16($0) })
        #expect(result.saved.allSatisfy { $0.patchID == patchID })
        // Saved values are the ones delivered.
        let delivered = deliveries.compactMap { Argusis.decodePacket($0) }
        #expect(result.saved.map(\.values) == delivered.map { $0.values.map { Int32($0) } })
    }

    @Test("Reordered and duplicated deliveries lose nothing; duplicates count once")
    func reorderAndDuplicatesLoseNothing() throws {
        let order: [UInt16] = [1, 2, 3, 4, 5, 7, 6, 8, 8, 9, 11, 10, 12, 12, 13]
        let result = try run(order.map { eeg($0) })
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.lossPercent == 0)
        #expect(report.passed == true)
        #expect(report.streams.first?.duplicateDeliveries == 2)
        #expect(report.streams.first?.outOfOrderPackets == 0)
        #expect(result.saved.map(\.seq) == (1...13).map { UInt16($0) })
    }

    @Test("Packets that never reached the app are excluded from loss")
    func overTheAirGapsExcluded() throws {
        let order: [UInt16] = [1, 2, 3, 4, 6, 7, 8, 9, 10, 11]   // 5 never delivered
        let report = try { let r = try run(order.map { eeg($0) }); return r.pipeline.ledger.report(saved: r.saved) }()
        #expect(report.missingSamples == 0)
        #expect(report.lossPercent == 0)
        #expect(report.passed == true)
    }

    @Test("A delivered packet the app discards counts as loss")
    func lateDiscardIsLoss() throws {
        // Window of 2: 4, 5 and 6 force 3 to be given up on; when 3 then arrives it is discarded.
        let order: [UInt16] = [1, 2, 4, 5, 6, 3]
        let result = try run(order.map { eeg($0) }, window: 2)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.receivedSamples == 6 * 8)
        #expect(report.missingSamples == 8)
        #expect(report.passed == false)
        #expect(result.saved.map(\.seq) == [1, 2, 4, 5, 6])
    }

    @Test("Malformed notifications are excluded and counted, not stored or counted as received")
    func malformedExcluded() throws {
        let result = try run([eeg(1), Data([0, 0, 1]), eeg(2), Data([9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 0])])
        #expect(result.pipeline.malformedPackets == 2)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.receivedSamples == 2 * 8)
        #expect(report.passed == true)
    }

    @Test("Battery frames are shown but not stored or counted")
    func batteryNotStored() throws {
        let result = try run([eeg(1), battery(1), eeg(2), battery(2)])
        #expect(result.shown.filter { $0.stream == Argusis.Stream.battery.rawValue }.count == 2)
        #expect(result.saved.allSatisfy { $0.stream == Argusis.Stream.eeg.rawValue })
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.streams.map(\.stream) == [Argusis.Stream.eeg.rawValue])
    }

    @Test("A recording longer than one sequence wrap is checked correctly")
    func acrossSequenceWrap() throws {
        let deliveries = (0..<70_000).map { eeg(UInt16(truncatingIfNeeded: 65_000 + $0), frames: 1, channels: 1) }
        let result = try run(deliveries, packetsPerSegment: 256)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.receivedSamples == 70_000)
        #expect(report.missingSamples == 0)
        #expect(report.passed == true)
    }

    @Test("Encrypted segments are checked the same way")
    func encryptedRecording() throws {
        let key = SymmetricKey(size: .bits256)
        let result = try run((1...12).map { eeg(UInt16($0)) }, cipher: AESGCMCipher(key: key), key: key)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.lossPercent == 0)
        #expect(report.passed == true)
    }

    @Test("A run with no valid input gives no result")
    func noInputNoResult() {
        let report = LossLedger().report(saved: [])
        #expect(report.lossPercent == nil)
        #expect(report.passed == nil)
    }

    @Test("Saved data that was never received fails the check")
    func unexpectedSavedFails() throws {
        var ledger = LossLedger()
        ledger.recordReceived(try #require(Argusis.decodePacket(eeg(1))))
        let saved = [1, 2].map { StoredPacket(patchID: patchID, packet: Argusis.decodePacket(eeg($0))!) }
        let report = ledger.report(saved: saved)
        #expect(report.streams.first?.unexpectedSamples == 8)
        #expect(report.passed == false)
    }

    @Test("Saved data out of order or repeated fails the check")
    func savedOrderChecked() throws {
        var ledger = LossLedger()
        for seq: UInt16 in 1...3 { ledger.recordReceived(try #require(Argusis.decodePacket(eeg(seq)))) }
        let saved = [1, 3, 2, 2].map { StoredPacket(patchID: patchID, packet: Argusis.decodePacket(eeg($0))!) }
        let report = ledger.report(saved: saved)
        #expect(report.streams.first?.outOfOrderPackets == 1)
        #expect(report.streams.first?.duplicateSavedPackets == 1)
        #expect(report.passed == false)
    }

    @Test("Loss below 0.1% passes and at 0.1% fails")
    func thresholdBoundary() {
        let pass = LossReport(streams: [.init(stream: 0, receivedSamples: 10_000, savedSamples: 9_991, missingSamples: 9,
                                              duplicateDeliveries: 0, unexpectedSamples: 0, outOfOrderPackets: 0,
                                              duplicateSavedPackets: 0)])
        let fail = LossReport(streams: [.init(stream: 0, receivedSamples: 10_000, savedSamples: 9_990, missingSamples: 10,
                                              duplicateDeliveries: 0, unexpectedSamples: 0, outOfOrderPackets: 0,
                                              duplicateSavedPackets: 0)])
        #expect(pass.passed == true)
        #expect(fail.passed == false)
    }

    @Test("The report survives a JSON round trip, for the report file")
    func reportJSON() throws {
        let result = try run((1...6).map { eeg(UInt16($0)) })
        let report = result.pipeline.ledger.report(saved: result.saved)
        let decoded = try JSONDecoder().decode(LossReport.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
    }
}
