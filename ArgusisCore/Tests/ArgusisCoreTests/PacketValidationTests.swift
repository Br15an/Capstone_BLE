import Foundation
import Testing
@testable import ArgusisCore

/// VT-01, APP-14: a packet that fails the patch data specification's validation rules is
/// excluded from sample decoding.
@Suite("APP-14 Invalid packets rejected (VT-01)")
struct PacketValidationTests {
    @Test("Malformed packets the reference rejects are rejected", arguments: ReferenceFixtures.invalidPackets)
    func rejectsInvalid(_ fixture: InvalidPacketFixture) {
        #expect(Argusis.decodePacket(fixture.data) == nil)
    }

    @Test("Every packet cut inside its 14-byte header is rejected", arguments: ReferenceFixtures.validPackets)
    func rejectsTruncatedHeader(_ fixture: PacketFixture) {
        let data = fixture.data
        for length in 0..<min(Argusis.packetHeaderSize, data.count) {
            #expect(Argusis.decodePacket(data.prefix(length)) == nil, "\(length) bytes")
        }
    }

    @Test("A packet missing its last payload byte is rejected", arguments: ReferenceFixtures.validPackets)
    func rejectsShortPayload(_ fixture: PacketFixture) {
        // One byte short can never be a whole number of frames of whole values.
        let data = fixture.data
        guard data.count > Argusis.packetHeaderSize else { return }
        #expect(Argusis.decodePacket(data.dropLast()) == nil)
    }
}
