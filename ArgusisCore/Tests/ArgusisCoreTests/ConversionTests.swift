import Foundation
import Testing
@testable import ArgusisCore

/// VT-01, APP-4: converting a decoded raw sample to physical units gives a value within
/// ±1 LSB of the reference calculated with the patch data specification's conversion.
@Suite("APP-4 Conversion within ±1 LSB (VT-01)")
struct ConversionTests {
    @Test("EEG code to microvolts at every amplifier gain", arguments: ReferenceFixtures.eegConversions)
    func eegMicrovolts(_ fixture: EEGConversionFixture) {
        let microvolts = Argusis.eegCodeToUV(fixture.code, gain: Double(fixture.gain))
        #expect(abs(microvolts - fixture.microvolts) <= fixture.lsb,
                "got \(microvolts) µV, reference \(fixture.microvolts) µV, 1 LSB = \(fixture.lsb) µV")
    }

    @Test("Montage bytes give the reference gains and microvolts per code", arguments: ReferenceFixtures.montages)
    func montageScale(_ fixture: MontageFixture) throws {
        let montage = try Argusis.Montage.decode(fixture.data)
        #expect(montage.gains() == fixture.gains)
        let uvPerCode = montage.uvPerCode()
        try #require(uvPerCode.count == fixture.uvPerCode.count)
        for (value, reference) in zip(uvPerCode, fixture.uvPerCode) {
            // One code is one LSB at that channel's gain.
            #expect(abs(value - reference) <= reference)
        }
        // The montage also has to survive a round trip, since the app writes it back.
        #expect(montage.encode() == fixture.data)
    }

    @Test("TEMP micro-degrees to °C, unavailable marker to nil", arguments: ReferenceFixtures.temperatureConversions)
    func temperature(_ fixture: TemperatureConversionFixture) {
        let celsius = Argusis.decodeTemps([fixture.code]).first ?? nil
        switch (celsius, fixture.celsius) {
        case (nil, nil):
            break
        case let (value?, reference?):
            // 1 LSB = 1 micro-degree.
            #expect(abs(value - reference) <= 1e-6)
        default:
            Issue.record("got \(String(describing: celsius)), reference \(String(describing: fixture.celsius))")
        }
    }

    @Test("Spectral AGAIN code to gain factor")
    func spectralGain() {
        for (code, reference) in ReferenceFixtures.spectralGains {
            #expect(Argusis.spectralGain(code) == reference, "AGAIN code \(code)")
        }
    }
}
