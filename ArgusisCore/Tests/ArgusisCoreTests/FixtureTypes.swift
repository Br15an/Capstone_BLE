import Foundation
import Testing

// Types for the known-answer fixtures in ReferenceFixtures.swift, which
// Tools/make_reference_fixtures.py generates from the Argusis kit's protocol.py.

/// A packet the reference decoder accepts, with the header and values it was built from.
struct PacketFixture: Sendable, CustomTestStringConvertible {
    let name: String
    let hex: String
    let stream: UInt8
    let flags: UInt8
    let seq: UInt16
    let tUs: UInt32
    let periodUs: UInt32
    let frames: Int
    let channels: Int
    let values: [Int]

    var data: Data { Data(hex: hex) }
    var testDescription: String { name }
}

/// A packet the reference decoder rejects, and why.
struct InvalidPacketFixture: Sendable, CustomTestStringConvertible {
    let name: String
    let hex: String
    let reason: String

    var data: Data { Data(hex: hex) }
    var testDescription: String { "\(name) (\(reason))" }
}

/// EEG ADC code to microvolts at the electrodes; `lsb` is one code at that gain.
struct EEGConversionFixture: Sendable, CustomTestStringConvertible {
    let code: Int
    let gain: Int
    let microvolts: Double
    let lsb: Double

    var testDescription: String { "code \(code) at gain \(gain)" }
}

/// A montage's 14 wire bytes with the reference's gains and microvolts per code.
struct MontageFixture: Sendable, CustomTestStringConvertible {
    let name: String
    let hex: String
    let gains: [Int]
    let uvPerCode: [Double]

    var data: Data { Data(hex: hex) }
    var testDescription: String { name }
}

/// A TEMP value (micro-degrees C) to degrees C; nil when the source is unavailable.
struct TemperatureConversionFixture: Sendable, CustomTestStringConvertible {
    let code: Int
    let celsius: Double?

    var testDescription: String { "\(code)" }
}

extension Data {
    /// Bytes from a hex string such as "0a1b"; the fixtures are generated, so the input is trusted.
    init(hex: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
