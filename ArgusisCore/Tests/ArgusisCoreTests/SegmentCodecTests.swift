import CryptoKit
import Foundation
import Testing
@testable import ArgusisCore

/// VT-01 (samples saved match the reference, with patch and channel IDs) and VT-03 (retention:
/// stored files are read back intact). These tests cover the Local Buffer's file format.
@Suite("Local Buffer segment format (VT-01, VT-03)")
struct SegmentCodecTests {
    private let patchID = "5F2C1A9E-0B7D-4C3E-9A1B-2D3E4F5A6B7C"

    private var sample: [StoredPacket] {
        [
            StoredPacket(patchID: patchID, stream: 0, seq: 65535, tUs: 1_000_000, periodUs: 2000,
                         frames: 2, channels: 2, values: [-8_388_608, 8_388_607, 1, -1]),
            StoredPacket(patchID: patchID, stream: 4, seq: 0, tUs: 5, periodUs: 1_000_000,
                         frames: 1, channels: 3, values: [33_600_000, Int32.min, -40_000_000]),
        ]
    }

    private var key: SymmetricKey { SymmetricKey(size: .bits256) }

    @Test("Plain segments read back exactly")
    func plainRoundTrip() throws {
        let file = try SegmentCodec.encode(sample, cipher: PlainCipher())
        #expect(try SegmentCodec.decode(file, key: nil) == sample)
    }

    @Test("Encrypted segments read back exactly with the right key")
    func encryptedRoundTrip() throws {
        let k = key
        let file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: k))
        #expect(try SegmentCodec.decode(file, key: k) == sample)
    }

    @Test("Every decoded sample from the reference fixtures survives the round trip",
          arguments: ReferenceFixtures.validPackets)
    func referenceSamplesRoundTrip(_ fixture: PacketFixture) throws {
        let packet = try #require(Argusis.decodePacket(fixture.data))
        let stored = StoredPacket(patchID: patchID, packet: packet)
        let k = key   // one key for both directions; the property makes a new key each time
        let file = try SegmentCodec.encode([stored], cipher: AESGCMCipher(key: k))
        let back = try #require(try SegmentCodec.decode(file, key: k).first)
        #expect(back.values == packet.values.map { Int32(truncatingIfNeeded: $0) })
        #expect(back.patchID == patchID)
        #expect(back.stream == fixture.stream)
        #expect(back.seq == fixture.seq)
        #expect(back.channels == UInt8(fixture.channels))
    }

    @Test("Encrypted segments do not contain the patch ID or values in readable form")
    func encryptedHidesContent() throws {
        let k = key
        let file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: k))
        #expect(file.range(of: Data(patchID.utf8)) == nil)
        #expect(file.range(of: Data("ARGS".utf8)) != nil)   // the header is not encrypted
    }

    @Test("Encrypting the same segment twice gives different bytes (fresh nonce each time)")
    func freshNonce() throws {
        let k = key
        let cipher = AESGCMCipher(key: k)
        let first = try SegmentCodec.encode(sample, cipher: cipher)
        let second = try SegmentCodec.encode(sample, cipher: cipher)
        #expect(first != second)
    }

    @Test("An encrypted segment cannot be opened with the wrong key")
    func wrongKeyFails() throws {
        let file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: key))
        #expect(throws: (any Error).self) {
            try SegmentCodec.decode(file, key: SymmetricKey(size: .bits256))
        }
    }

    @Test("An encrypted segment read without a key reports the missing key")
    func missingKeyReported() throws {
        let file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: key))
        #expect(throws: SegmentError.missingKey) {
            try SegmentCodec.decode(file, key: nil)
        }
    }

    @Test("A single changed byte in an encrypted segment is detected, not read as altered data")
    func tamperedCiphertextFails() throws {
        let k = key
        var file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: k))
        file[file.count - 5] ^= 0x01
        #expect(throws: (any Error).self) {
            try SegmentCodec.decode(file, key: k)
        }
    }

    @Test("Changing the format byte of an encrypted segment makes it fail to read")
    func tamperedHeaderFails() throws {
        let k = key
        var file = try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: k))
        file[5] = StorageFormat.plain.rawValue
        #expect(throws: (any Error).self) {
            try SegmentCodec.decode(file, key: k)
        }
    }

    @Test("A plain segment is readable without a key, so test-mode files need no Keychain access")
    func plainNeedsNoKey() throws {
        let file = try SegmentCodec.encode(sample, cipher: PlainCipher())
        #expect(try SegmentCodec.decode(file, key: SymmetricKey(size: .bits256)) == sample)
    }

    @Test("Files that are not segments are rejected")
    func rejectsForeignFiles() {
        #expect(throws: SegmentError.badMagic) {
            try SegmentCodec.decode(Data("NOPE0000".utf8), key: nil)
        }
        #expect(throws: SegmentError.truncated) {
            try SegmentCodec.decode(Data("ARGS".utf8), key: nil)
        }
    }

    @Test("A truncated plain segment is rejected, not partly read")
    func truncatedPlainRejected() throws {
        let file = try SegmentCodec.encode(sample, cipher: PlainCipher())
        #expect(throws: SegmentError.truncated) {
            try SegmentCodec.decode(file.dropLast(3), key: nil)
        }
    }

    @Test("The format is read from the header without a key")
    func formatFromHeader() throws {
        #expect(SegmentCodec.format(of: try SegmentCodec.encode(sample, cipher: PlainCipher())) == .plain)
        #expect(SegmentCodec.format(of: try SegmentCodec.encode(sample, cipher: AESGCMCipher(key: key))) == .encrypted)
        #expect(SegmentCodec.format(of: Data("NOPE0000".utf8)) == nil)
    }

    @Test("SHA-256 matches the standard test vector and changes when the file changes")
    func checksum() throws {
        #expect(SegmentCodec.sha256Hex(Data("abc".utf8))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let file = try SegmentCodec.encode(sample, cipher: PlainCipher())
        var changed = file
        changed[changed.count - 1] ^= 0x01
        #expect(SegmentCodec.sha256Hex(file) != SegmentCodec.sha256Hex(changed))
    }
}
