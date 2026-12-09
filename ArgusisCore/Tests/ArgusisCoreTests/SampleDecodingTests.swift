import Foundation
import Testing
@testable import ArgusisCore

/// VT-01, APP-1: when a valid packet is received, every raw sample decodes to its exact
/// transmitted value. Pass level is 100 % (decoding is deterministic).
@Suite("APP-1 Bit-exact decoding (VT-01)")
struct SampleDecodingTests {
    @Test("Header fields and every sample match the reference", arguments: ReferenceFixtures.validPackets)
    func decodesBitExact(_ fixture: PacketFixture) throws {
        let packet = try #require(Argusis.decodePacket(fixture.data))
        #expect(packet.stream == fixture.stream)
        #expect(packet.flags == fixture.flags)
        #expect(packet.seq == fixture.seq)
        #expect(packet.tUs == fixture.tUs)
        #expect(packet.periodUs == fixture.periodUs)
        #expect(packet.frames == fixture.frames)
        #expect(packet.channels == fixture.channels)
        #expect(packet.values == fixture.values)
    }

    @Test("Rows assign each sample to the right frame and channel", arguments: ReferenceFixtures.validPackets)
    func rowsSplitByFrameAndChannel(_ fixture: PacketFixture) throws {
        let packet = try #require(Argusis.decodePacket(fixture.data))
        for frame in 0..<fixture.frames {
            let expected = fixture.values[(frame * fixture.channels)..<((frame + 1) * fixture.channels)]
            #expect(Array(packet.row(frame)) == Array(expected), "frame \(frame)")
        }
    }

    @Test("Bytes not starting at index 0 decode the same", arguments: ReferenceFixtures.validPackets)
    func decodesDataSlice(_ fixture: PacketFixture) throws {
        // CoreBluetooth can hand over Data whose indices don't start at zero.
        let slice = (Data([0xAA, 0xBB, 0xCC]) + fixture.data).dropFirst(3)
        let packet = try #require(Argusis.decodePacket(slice))
        #expect(packet.values == fixture.values)
        #expect(packet.seq == fixture.seq)
    }

    @Test("Dropped-frames flag is reported", arguments: ReferenceFixtures.validPackets)
    func droppedFlag(_ fixture: PacketFixture) throws {
        let packet = try #require(Argusis.decodePacket(fixture.data))
        #expect(packet.droppedBefore == (fixture.flags & 0x01 != 0))
    }
}
