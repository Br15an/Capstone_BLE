import Foundation
import Testing
@testable import ArgusisCore

/// Check 6 (M1, VT-01): a simulator streams known samples; the app's data path decodes them
/// exactly, rejects invalid packets, and saves them in order with the right patch and channels.
@Suite("Check 6 Simulated patch (VT-01, M1)")
struct SimulatedPatchTests {
    private let patchID = "SIMULATED-PATCH"

    /// Feeds a run through the pipeline and returns the pipeline and the saved packets.
    private func record(_ run: SimulatedPatch.Run) throws -> (pipeline: PatchPipeline, saved: [StoredPacket], segments: [Data]) {
        var pipeline = PatchPipeline(patchID: patchID, cipher: PlainCipher())
        var segments: [Data] = []
        for data in run.deliveries {
            segments += try pipeline.receive(data).segments
        }
        segments += try pipeline.finish().segments
        let saved = try segments.flatMap { try SegmentCodec.decode($0, key: nil) }
        return (pipeline, saved, segments)
    }

    @Test("The encoder reproduces every reference packet byte for byte", arguments: ReferenceFixtures.validPackets)
    func encoderMatchesReference(_ fixture: PacketFixture) throws {
        let stream = try #require(Argusis.Stream(rawValue: fixture.stream))
        let data = Argusis.encodePacket(stream: stream, flags: fixture.flags, seq: fixture.seq, tUs: fixture.tUs,
                                        periodUs: fixture.periodUs, frames: fixture.frames, values: fixture.values)
        #expect(data == fixture.data)
    }

    @Test("Known values for every stream survive encoding and decoding", arguments: Argusis.Stream.allCases)
    func knownValuesRoundTrip(_ stream: Argusis.Stream) throws {
        let values = (0..<24).map { SimulatedPatch.expectedValue(stream: stream, channel: $0 % 3, frame: $0 * 1000) }
        let data = Argusis.encodePacket(stream: stream, seq: 7, tUs: 1, periodUs: 2, frames: 8, values: values)
        let packet = try #require(Argusis.decodePacket(data))
        #expect(packet.values == values)
        #expect(packet.channels == 3)
    }

    @Test("A clean minute at the agreed rate is saved exactly")
    func cleanMinute() throws {
        let simulator = SimulatedPatch()
        let run = simulator.run(seconds: 60)
        let result = try record(run)
        let check = simulator.check(saved: result.saved, patchID: patchID)
        #expect(check.passed)
        #expect(check.packetsChecked == run.packetsGenerated)
        #expect(result.pipeline.malformedPackets == 0)
        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.passed == true)
        #expect(report.lossPercent == 0)
        // 30,000 EEG frames × 2 channels, 3,744 PPG frames × 2, 7,200 IMU frames × 6.
        #expect(report.receivedSamples == 416 * 72 * 2 + 416 * 9 * 2 + 600 * 12 * 6)
    }

    @Test("With faults injected, invalid packets are rejected and everything delivered is saved exactly once, in order")
    func faultsHandled() throws {
        let simulator = SimulatedPatch()
        let faults = SimulatedPatch.Faults(dropEvery: 37, duplicateEvery: 11, swapEvery: 7, malformedEvery: 13)
        let run = simulator.run(seconds: 120, faults: faults)
        #expect(run.dropped > 0 && run.duplicated > 0 && run.swapped > 0 && run.malformed > 0)

        let result = try record(run)
        let check = simulator.check(saved: result.saved, patchID: patchID)
        #expect(check.passed)
        #expect(check.packetsChecked == run.packetsGenerated - run.dropped)
        #expect(result.pipeline.malformedPackets == run.malformed)

        let report = result.pipeline.ledger.report(saved: result.saved)
        #expect(report.passed == true)
        #expect(report.missingSamples == 0)
        #expect(report.streams.reduce(0) { $0 + $1.duplicateDeliveries } == run.duplicated)
        #expect(report.streams.allSatisfy { $0.outOfOrderPackets == 0 && $0.duplicateSavedPackets == 0 })
    }

    /// 15 minutes keeps the everyday suite fast in debug builds; it still crosses the 16-bit
    /// sequence wrap. A full hour takes under a second in an optimized build:
    /// `ARGUSIS_SIM_SECONDS=3600 swift test -c release -Xswiftc -enable-testing --filter longRecording`.
    @Test("A simulated 15 minutes crossing the sequence wrap is saved exactly")
    func longRecording() throws {
        let simulator = SimulatedPatch(startSeq: 65_000)
        let seconds = Double(ProcessInfo.processInfo.environment["ARGUSIS_SIM_SECONDS"] ?? "") ?? 900
        let run = simulator.run(seconds: seconds, faults: .init(dropEvery: 997, duplicateEvery: 503, swapEvery: 211))
        let result = try record(run)
        let check = simulator.check(saved: result.saved, patchID: patchID)
        #expect(check.passed)
        #expect(check.packetsChecked == run.packetsGenerated - run.dropped)
        #expect(result.pipeline.ledger.report(saved: result.saved).passed == true)
    }

    @Test("The check catches a wrong value, a wrong patch ID and a wrong shape")
    func checkDetectsErrors() throws {
        let simulator = SimulatedPatch()
        var saved = try record(simulator.run(seconds: 2)).saved
        saved[0].values[3] &+= 1
        saved[1].patchID = "OTHER"
        saved[2].channels = 1
        let check = simulator.check(saved: saved, patchID: patchID)
        #expect(check.valueMismatches == 1)
        #expect(check.patchIDMismatches == 1)
        #expect(check.shapeMismatches == 1)
        #expect(!check.passed)
    }

    @Test("Raw captures read back exactly the notifications written")
    func rawCaptureRoundTrip() throws {
        let run = SimulatedPatch().run(seconds: 5, faults: .init(malformedEvery: 3))
        var file = RawCaptureFormat.header
        for data in run.deliveries { file += RawCaptureFormat.record(data) }
        #expect(try RawCaptureFormat.parse(file) == run.deliveries)
        #expect(throws: SegmentError.truncated) { try RawCaptureFormat.parse(file.dropLast()) }
        #expect(throws: SegmentError.badMagic) { try RawCaptureFormat.parse(Data("NOPE0000".utf8)) }
    }

    /// Writes a capture and plain segments from a faulted simulator run, so the Python comparison
    /// script can be checked against the Swift implementation. Runs only when
    /// ARGUSIS_EXAMPLE_DIR is set: `ARGUSIS_EXAMPLE_DIR=/tmp/x swift test --filter writeExampleFiles`.
    @Test("Write example capture and segments for the comparison script",
          .enabled(if: ProcessInfo.processInfo.environment["ARGUSIS_EXAMPLE_DIR"] != nil))
    func writeExampleFiles() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ARGUSIS_EXAMPLE_DIR"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let run = SimulatedPatch(startSeq: 65_400).run(
            seconds: 90, faults: .init(dropEvery: 37, duplicateEvery: 11, swapEvery: 7, malformedEvery: 13))

        var capture = RawCaptureFormat.header
        for data in run.deliveries { capture += RawCaptureFormat.record(data) }
        try capture.write(to: folder.appendingPathComponent("example-raw.bin"))

        let result = try record(run)
        for (index, segment) in result.segments.enumerated() {
            try segment.write(to: folder.appendingPathComponent(String(format: "example-%04d.seg", index + 1)))
        }
    }
}
