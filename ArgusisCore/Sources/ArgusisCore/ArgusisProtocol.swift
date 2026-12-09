import Foundation

/// Swift port of `pc_app/argus/protocol.py`: constants, packet decoding and the EEG montage.
///
/// Mirrors the firmware (firmware 1.0.0, protocol version 1); `BLE_PROTOCOL.md` describes the
/// wire format. All multi-byte fields are little-endian. Names follow the Python module, in
/// Swift casing, under the `Argusis` namespace.
public enum Argusis {}

// MARK: - Errors and byte helpers

public enum ArgusisDecodeError: Error, LocalizedError {
    case tooShort(needed: Int, got: Int)
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .tooShort(let needed, let got): "needs \(needed) bytes, got \(got)"
        case .invalid(let message): message
        }
    }
}

/// Sequential little-endian reader over a byte buffer (the `struct.unpack_from` equivalent).
public struct ByteReader: Sendable {
    public let bytes: [UInt8]
    public private(set) var offset: Int

    public init(_ data: Data, offset: Int = 0) {
        self.bytes = [UInt8](data)
        self.offset = offset
    }

    public init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func read<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= bytes.count else {
            throw ArgusisDecodeError.tooShort(needed: offset + size, got: bytes.count)
        }
        var raw: UInt64 = 0
        for i in 0..<size {
            raw |= UInt64(bytes[offset + i]) << (8 * i)
        }
        offset += size
        // Reinterpret the bit pattern, so signed types come out sign-correct.
        return T(truncatingIfNeeded: raw)
    }
}

extension Data {
    /// Appends an integer in little-endian byte order (the `struct.pack` equivalent).
    public mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

// MARK: - GATT

extension Argusis {
    public static let svcUUID = "41524755-0001-4b9e-9c3e-a1b2c3d4e5f6"
    public static let dataUUID = "41524755-0002-4b9e-9c3e-a1b2c3d4e5f6"
    public static let ctrlUUID = "41524755-0003-4b9e-9c3e-a1b2c3d4e5f6"
    public static let infoUUID = "41524755-0004-4b9e-9c3e-a1b2c3d4e5f6"

    public static let deviceName = "Argusis"

    public enum Cmd: UInt8, CaseIterable {
        case start = 0x01
        case stop = 0x02
        case setMontage = 0x03
        case setRate = 0x04
        case getStreams = 0x05
        case setTime = 0x06
        case setLED = 0x07
        case getStats = 0x08
        case setPPGCurrent = 0x09
        case getMontage = 0x0A
        case setSpectralGain = 0x0B
        case getLink = 0x0C
        case setTxPower = 0x0D
        case getStatus = 0x0E
        case setSpectralMode = 0x0F
        case setCharger = 0x10
        case getCharger = 0x11
    }

    /// LED identifiers for `Cmd.setLED` (enum argus_led in argus_svc.h).
    public enum LED: UInt8 {
        case pmicRed = 0x00     // brightness 1..31
        case pmicBlue = 0x01    // brightness 1..31
        case spectral = 0xFE    // D3 on the AS7343, brightness in milliamps
        case mcu = 0xFF         // D6, any non-zero brightness is on
    }

    public enum Status: UInt8 {
        case ok = 0x00
        case length = 0x01
        case param = 0x02
        case state = 0x03
        case failed = 0x04
        case unknownCmd = 0x05

        public var text: String {
            switch self {
            case .ok: "ok"
            case .length: "bad length"
            case .param: "bad parameter"
            case .state: "wrong state"
            case .failed: "failed"
            case .unknownCmd: "unknown command"
            }
        }
    }

    /// A Control notification: the opcode it answers, a status and the response payload.
    public struct ControlResponse: Sendable {
        public let opcode: UInt8
        public let status: UInt8
        public let payload: Data

        public var statusText: String {
            Status(rawValue: status)?.text ?? String(format: "status 0x%02X", status)
        }
    }

    public static func decodeControlResponse(_ data: Data) -> ControlResponse? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        return ControlResponse(opcode: bytes[0], status: bytes[1], payload: Data(bytes[2...]))
    }

    /// A Control write: the opcode followed by its payload.
    public static func encodeCommand(_ cmd: Cmd, payload: Data = Data()) -> Data {
        var data = Data([cmd.rawValue])
        data.append(payload)
        return data
    }
}

// MARK: - Streams and packets

extension Argusis {
    public enum Stream: UInt8, CaseIterable, Sendable {
        case eeg = 0
        case ppg = 1
        case bioz = 2
        case imu = 3
        case temp = 4
        case mic = 5
        case battery = 6
        case spectral = 7

        /// Lower-case name, as `STREAM_NAMES`.
        public var name: String { String(describing: self) }

        /// Bytes per value on the wire, fixed per stream type. Channel counts are NOT fixed
        /// (EEG has 1 or 2, PPG depends on the phase table), so the decoder works them out
        /// from each packet's length.
        public var valueBytes: Int {
            switch self {
            case .eeg, .ppg, .bioz: 3
            case .imu, .mic, .spectral: 2
            case .temp: 4
            case .battery: 1
            }
        }

        /// Battery and spectral values are unsigned; everything else is signed.
        public var isUnsigned: Bool { self == .battery || self == .spectral }
    }

    /// stream, flags, seq, t_us, period_us, frames (`<BBHIIH`).
    public static let packetHeaderSize = 14
    public static let flagDropped: UInt8 = 0x01

    /// stream, channels, bytes_per_value, flags, rate_mhz (`<BBBBI`).
    public static let streamDescSize = 8

    /// proto_version, stream_count, pkt_max, fw_version (`<BBHI`).
    public static let infoSize = 8

    public static let statsFields = [
        "packets_queued",
        "packets_sent",
        "frames_dropped",
        "alloc_failures",
        "afe_fifo_reads",
        "afe_fifo_words",
        "afe_resyncs",
        "afe_overruns",
        "afe_bus_errors",
        "afe_incomplete_frames",
    ]

    // EEG conversion: the ADC spans +/-1.11 V over +/-2^21 codes.
    public static let adcFullScaleV = 1.11
    public static let adcFullScaleCodes = Double(1 << 21)
    public static let adcUsableV = 1.0     // for ECG channels, datasheet Table 7-4

    /// ADC code to microvolts at the electrodes.
    public static func eegCodeToUV(_ code: Int, gain: Double) -> Double {
        Double(code) * (adcFullScaleV / adcFullScaleCodes) / gain * 1e6
    }

    public struct Packet: Sendable {
        public let stream: UInt8
        public let flags: UInt8
        public let seq: UInt16
        public let tUs: UInt32         // low 32 bits of device uptime, first frame
        public let periodUs: UInt32
        public let frames: Int
        public let channels: Int
        public let values: [Int]       // frames x channels, row-major

        public var kind: Stream? { Stream(rawValue: stream) }

        public var droppedBefore: Bool { flags & Argusis.flagDropped != 0 }

        public func row(_ frame: Int) -> ArraySlice<Int> {
            values[(frame * channels)..<((frame + 1) * channels)]
        }

        public func rows() -> [ArraySlice<Int>] {
            (0..<frames).map(row)
        }
    }

    public static func unpackValues(_ bytes: UnsafeRawBufferPointer, from start: Int, count: Int, width: Int, signed: Bool) -> [Int] {
        var out = [Int]()
        out.reserveCapacity(count)
        switch width {
        case 1:
            for i in 0..<count { out.append(Int(bytes[start + i])) }
        case 2:
            for i in 0..<count {
                let p = start + 2 * i
                let raw = UInt16(bytes[p]) | UInt16(bytes[p + 1]) << 8
                out.append(signed ? Int(Int16(bitPattern: raw)) : Int(raw))
            }
        case 3:
            for i in 0..<count {
                let p = start + 3 * i
                var v = Int(bytes[p]) | Int(bytes[p + 1]) << 8 | Int(bytes[p + 2]) << 16
                if signed && v & 0x80_0000 != 0 {
                    v -= 0x100_0000
                }
                out.append(v)
            }
        case 4:
            for i in 0..<count {
                let p = start + 4 * i
                let raw = UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8
                    | UInt32(bytes[p + 2]) << 16 | UInt32(bytes[p + 3]) << 24
                out.append(signed ? Int(Int32(bitPattern: raw)) : Int(raw))
            }
        default:
            preconditionFailure("unsupported value width \(width)")
        }
        return out
    }

    /// Decode one Data notification. Returns nil if it is malformed.
    /// Reads the notification's bytes in place (this runs for every packet, so it avoids
    /// copying them into an array first).
    public static func decodePacket(_ data: Data) -> Packet? {
        guard data.count >= packetHeaderSize else { return nil }
        return data.withUnsafeBytes { bytes -> Packet? in
            // Header `<BBHIIH`: stream, flags, seq, t_us, period_us, frames.
            let stream = bytes[0]
            let flags = bytes[1]
            let seq = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            let tUs = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let periodUs = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let frames = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt16.self))

            guard let kind = Stream(rawValue: stream), frames > 0 else { return nil }
            let width = kind.valueBytes
            let payloadCount = bytes.count - packetHeaderSize
            let (frameBytes, rem) = payloadCount.quotientAndRemainder(dividingBy: Int(frames))
            guard rem == 0, frameBytes % width == 0 else { return nil }
            let channels = frameBytes / width

            let values = unpackValues(bytes, from: packetHeaderSize, count: Int(frames) * channels,
                                      width: width, signed: !kind.isUnsigned)
            return Packet(stream: stream, flags: flags, seq: seq, tUs: tUs, periodUs: periodUs,
                          frames: Int(frames), channels: channels, values: values)
        }
    }

    /// The Info characteristic (8 bytes).
    public struct Info: Sendable {
        public let protoVersion: Int
        public let streamCount: Int
        public let pktMax: Int
        public let fwVersion: UInt32
    }

    public static func decodeInfo(_ data: Data) throws -> Info {
        var r = ByteReader(data)
        return Info(protoVersion: Int(try r.read(UInt8.self)),
                    streamCount: Int(try r.read(UInt8.self)),
                    pktMax: Int(try r.read(UInt16.self)),
                    fwVersion: try r.read(UInt32.self))
    }
}

// MARK: - AS7343 spectral frames (src/sensors/spectral_source.c)

extension Argusis {
    /// The twelve band channels, in wire order: by centre wavelength in nm.
    public static let spectralBands: [(name: String, nm: Int)] = [
        ("F1", 405), ("F2", 425), ("FZ", 450), ("F3", 475), ("F4", 515), ("F5", 550),
        ("FY", 555), ("FXL", 600), ("F6", 640), ("F7", 690), ("F8", 745), ("NIR", 855),
    ]
    public static let spectralColumns: [String] =
        spectralBands.map { "\($0.name)_\($0.nm)nm" } + ["VIS", "FD", "gain_code", "flags"]

    public static let spectralFlagSaturated = 0x01
    public static let spectralFlagLEDOn = 0x02
    public static let spectralFlagFast = 0x04

    public static let spectralGainMax = 12         // AGAIN code: 0 is 0.5x, each step doubles
    public static let spectralLEDMinMA = 4
    public static let spectralLEDMaxMA = 12        // led-max-microamp in the board devicetree

    // Measurement modes (Cmd.setSpectralMode) and the rates each allows.
    public static let spectralModeFull = 0         // all 12 bands, up to 5 Hz
    public static let spectralModeFast = 1         // FZ, FY, FXL, NIR + VIS/FD only, up to 45 Hz
    public static let spectralModeNames = [spectralModeFull: "full spectrum",
                                    spectralModeFast: "fast (4 bands)"]
    public static let spectralRateMaxHz = [spectralModeFull: 5.0, spectralModeFast: 45.0]
    public static let spectralRateDefaultHz = [spectralModeFull: 2.0, spectralModeFast: 40.0]
    /// Bands the fast mode measures; the others read zero in it.
    public static let spectralFastBands: Set<String> = ["FZ", "FY", "FXL", "NIR"]

    /// TEMP frames (src/sensors/temp_source.c): one int32 in micro-degrees C per source, in
    /// this order. `tempUnavailable` marks a source that is not fitted or failed that time.
    /// Firmware before the multi-source change sent only the first (skin) channel.
    public static let tempChannels = ["Skin (MAX30210)", "MCU die (nRF54L15)", "IMU die (LSM6DSV16B)"]
    public static let tempColumns = ["skin_udegC", "mcu_die_udegC", "imu_die_udegC"]
    public static let tempUnavailable = Int(Int32.min)

    /// IMU WHO_AM_I values the firmware accepts.
    public static let imuChips = [0x71: "LSM6DSV16B", 0x70: "LSM6DSV16X"]

    /// One TEMP frame -> degrees C per channel, nil where unavailable.
    public static func decodeTemps<C: Collection<Int>>(_ row: C) -> [Double?] {
        row.map { $0 == tempUnavailable ? nil : Double($0) / 1e6 }
    }

    /// Microphone stream rates (Cmd.setRate on Stream.mic, in mHz like the rest).
    public static let micRatesHz = [16000, 8000]

    /// The microphone rate a packet's period_us stands for. The header carries whole
    /// microseconds, so 16 kHz arrives as 62 us, not 62.5.
    public static func micRateHz(periodUs: UInt32) -> Int {
        guard periodUs != 0 else { return micRatesHz[0] }
        return micRatesHz.min { abs(1e6 / Double($0) - Double(periodUs)) < abs(1e6 / Double($1) - Double(periodUs)) }!
    }

    /// The default PPG phase table: TX1 drives the SFH 7050's infrared LED and TX2 its red
    /// LED (docs/HARDWARE.md, PPG optics), each sampled minus ambient.
    public static let ppgChannelLabels = ["IR 950 nm (TX1) - ambient", "Red 660 nm (TX2) - ambient"]

    /// AGAIN code to the gain factor: 0 -> 0.5x ... 12 -> 2048x.
    public static func spectralGain(_ code: Int) -> Double {
        0.5 * Double(1 << code)
    }

    public struct SpectralReading: Sendable {
        public let bands: [(name: String, counts: Int)]    // raw counts, in wavelength order
        public let vis: Int
        public let fd: Int
        public let gainCode: Int
        public let saturated: Bool
        public let ledOn: Bool
        public var fast = false    // fast mode: only spectralFastBands are measured

        public var gain: Double { Argusis.spectralGain(gainCode) }

        /// (name, nm) of the bands this reading actually measured.
        public func measuredBands() -> [(name: String, nm: Int)] {
            fast ? Argusis.spectralBands.filter { Argusis.spectralFastBands.contains($0.name) } : Argusis.spectralBands
        }
    }

    /// One 16-value SPECTRAL frame (a Packet row) to a SpectralReading.
    public static func decodeSpectral<C: Collection<Int>>(_ row: C) throws -> SpectralReading {
        let row = Array(row)
        guard row.count >= spectralColumns.count else {
            throw ArgusisDecodeError.invalid("spectral frame has \(row.count) values, expected \(spectralColumns.count)")
        }
        let n = spectralBands.count
        let flags = row[n + 3]
        return SpectralReading(
            bands: spectralBands.enumerated().map { (i, band) in (band.name, row[i]) },
            vis: row[n], fd: row[n + 1], gainCode: row[n + 2],
            saturated: flags & spectralFlagSaturated != 0,
            ledOn: flags & spectralFlagLEDOn != 0,
            fast: flags & spectralFlagFast != 0)
    }

    public struct StreamDesc: Sendable {
        public let stream: Int
        public let channels: Int
        public let valueBytes: Int
        public let enabled: Bool
        public let rateMHz: UInt32

        public var rateHz: Double { Double(rateMHz) / 1000.0 }
    }

    public static func decodeStreamDescs(_ body: Data) -> [StreamDesc] {
        var r = ByteReader(body)
        var out: [StreamDesc] = []
        while r.remaining >= streamDescSize {
            // Length checked above, so these reads cannot fail.
            let sid = (try? r.read(UInt8.self)) ?? 0
            let ch = (try? r.read(UInt8.self)) ?? 0
            let width = (try? r.read(UInt8.self)) ?? 0
            let flags = (try? r.read(UInt8.self)) ?? 0
            let rate = (try? r.read(UInt32.self)) ?? 0
            out.append(StreamDesc(stream: Int(sid), channels: Int(ch), valueBytes: Int(width),
                                  enabled: flags & 1 != 0, rateMHz: rate))
        }
        return out
    }

    /// GET_STATS counters, in `statsFields` order.
    public static func decodeStats(_ body: Data) -> [(name: String, value: UInt32)] {
        var r = ByteReader(body)
        let n = min(statsFields.count, body.count / 4)
        return (0..<n).map { i in (statsFields[i], (try? r.read(UInt32.self)) ?? 0) }
    }
}

// MARK: - Battery frames

extension Argusis {
    /// One BATTERY frame (4 x uint8), as BLE_PROTOCOL.md describes.
    public struct BatteryReading: Equatable, Sendable {
        public let status: Int         // 0 off, 1 charging, 2 done, 3 fault
        public let percent: Int?       // nil when the level is unknown (0xFF)
        public let chargerInput: Bool
        public let levelUnknown: Bool
        public let rawChgDtls: Int

        public static let statusText = [0: "off", 1: "charging", 2: "done", 3: "fault"]

        public var statusDescription: String {
            Self.statusText[status] ?? "status \(status)"
        }

        public var chgDtlsText: String {
            Argusis.chgDtlsText[rawChgDtls] ?? String(format: "0x%X", rawChgDtls)
        }
    }

    public static func decodeBattery<C: Collection<Int>>(_ row: C) throws -> BatteryReading {
        let row = Array(row)
        guard row.count >= 4 else {
            throw ArgusisDecodeError.invalid("battery frame has \(row.count) values, expected 4")
        }
        return BatteryReading(status: row[0],
                              percent: row[1] == 0xFF ? nil : row[1],
                              chargerInput: row[2] & 0x01 != 0,
                              levelUnknown: row[2] & 0x02 != 0,
                              rawChgDtls: row[3])
    }
}

// MARK: - Link quality (Cmd.getLink, struct argus_link_info in src/ble/ble.h)

extension Argusis {
    /// `<bbHHHBBHHHIIHBB`
    public static let linkInfoSize = 28
    public static let linkUnknownDBm = 127

    public static let phyNames = [0: "-", 1: "1M", 2: "2M", 4: "Coded"]

    /// The HCI disconnect reasons a BLE link actually ends with.
    public static let disconnectReasons = [
        0x00: "none yet",
        0x08: "supervision timeout (link lost)",
        0x13: "closed by the PC",
        0x16: "closed by the device",
        0x1F: "unspecified error",
        0x22: "link-layer response timeout",
        0x28: "instant passed",
        0x3B: "connection parameters refused",
        0x3D: "MIC failure",
        0x3E: "connection failed to establish",
    ]

    public static let txPowerLevelsDBm = [8, 6, 4, 2, 0, -4, -8, -12, -16, -20, -40]

    public struct LinkInfo: Sendable {
        public let rssiDBm: Int
        public let txPowerDBm: Int
        public let intervalMs: Double
        public let latency: Int
        public let timeoutMs: Int
        public let txPHY: Int
        public let rxPHY: Int
        public let attMTU: Int
        public let txDataLen: Int
        public let rxDataLen: Int
        public let notifyTimeouts: UInt32
        public let notifyErrors: UInt32
        public let connections: Int
        public let lastDisconnectReason: Int

        public var rssi: Int? { rssiDBm == Argusis.linkUnknownDBm ? nil : rssiDBm }
        public var txPower: Int? { txPowerDBm == Argusis.linkUnknownDBm ? nil : txPowerDBm }

        public func disconnectText() -> String {
            Argusis.disconnectReasons[lastDisconnectReason]
                ?? String(format: "HCI reason 0x%02X", lastDisconnectReason)
        }
    }

    public static func decodeLink(_ body: Data) throws -> LinkInfo {
        var r = ByteReader(body)
        let rssi = Int(try r.read(Int8.self))
        let txp = Int(try r.read(Int8.self))
        let interval = try r.read(UInt16.self)
        let latency = try r.read(UInt16.self)
        let timeout = try r.read(UInt16.self)
        let txPHY = try r.read(UInt8.self)
        let rxPHY = try r.read(UInt8.self)
        let mtu = try r.read(UInt16.self)
        let txLen = try r.read(UInt16.self)
        let rxLen = try r.read(UInt16.self)
        let nTimeouts = try r.read(UInt32.self)
        let nErrors = try r.read(UInt32.self)
        let conns = try r.read(UInt16.self)
        let reason = try r.read(UInt8.self)
        _ = try r.read(UInt8.self)  // reserved
        return LinkInfo(rssiDBm: rssi, txPowerDBm: txp, intervalMs: Double(interval) * 1.25,
                        latency: Int(latency), timeoutMs: Int(timeout) * 10,
                        txPHY: Int(txPHY), rxPHY: Int(rxPHY), attMTU: Int(mtu),
                        txDataLen: Int(txLen), rxDataLen: Int(rxLen),
                        notifyTimeouts: nTimeouts, notifyErrors: nErrors,
                        connections: Int(conns), lastDisconnectReason: Int(reason))
    }
}

// MARK: - Device status (Cmd.getStatus, struct argus_device_status in src/main.c)

extension Argusis {
    /// `<IIHBBHBBBBHIIIIBBBB`
    public static let deviceStatusSize = 40
    public static let deviceStatusV1Size = 36      // before imu_chip_id and temp_sources

    public static let sensorBits: [(key: String, bit: Int, name: String)] = [
        ("afe", 0x01, "AFE4960P (EEG / PPG)"),
        ("imu", 0x02, "LSM6DSV16B (motion)"),
        ("temp", 0x04, "Temperature (any source)"),
        ("mic", 0x08, "SPH0641 (microphone)"),
        ("pmic", 0x10, "MAX77650 (power)"),
        ("spectral", 0x20, "AS7343 (spectral)"),
    ]
    public static let sensorPMICIdentified = 0x40

    /// Zephyr hwinfo RESET_* bits.
    public static let resetCauses: [(bit: Int, name: String)] = [
        (0x0001, "reset pin"), (0x0002, "software"), (0x0004, "brownout"),
        (0x0008, "power-on"), (0x0010, "watchdog"), (0x0020, "debugger"),
        (0x0040, "security"), (0x0080, "wake from low power"), (0x0100, "CPU lockup"),
    ]

    // MAX77650 status fields (Programmer's Guide UG6428, sections 9.1.4, 9.2.3, 9.2.4).
    public static let chgDtlsText = [
        0x0: "charger off", 0x1: "prequalification", 0x2: "fast charge, constant current",
        0x3: "fast charge CC (JEITA)", 0x4: "fast charge, constant voltage",
        0x5: "fast charge CV (JEITA)", 0x6: "top-off", 0x7: "top-off (JEITA)",
        0x8: "done", 0x9: "done (JEITA)", 0xA: "suspended: prequalification timer fault",
        0xB: "suspended: fast-charge timer fault", 0xC: "suspended: battery temperature fault",
    ]
    public static let chginDtlsText = [0: "below undervoltage lockout (no charger)",
                                1: "above overvoltage lockout", 2: "being debounced", 3: "valid"]
    public static let thmDtlsText = [0: "not monitored", 1: "cold", 2: "cool", 3: "warm", 4: "hot", 5: "normal"]
    /// STAT_CHG_A: charger control loops that limit the charge right now.
    public static let chgALoops: [(bit: Int, text: String)] = [
        (0x40, "input voltage at its minimum"), (0x20, "input current at its limit"),
        (0x10, "system voltage at its minimum"), (0x08, "die temperature limit"),
    ]
    // STAT_GLBL.
    public static let glblTJAL2 = 0x10
    public static let glblTJAL1 = 0x08
    public static let glblNENLow = 0x04

    /// ERCFLAG: what ended the PMIC's previous power cycle (read once at boot).
    public static let ercflagBits: [(bit: Int, text: String)] = [
        (0x40, "PWR_HLD released"), (0x20, "software cold reset"), (0x10, "software off"),
        (0x08, "manual reset (nEN held)"), (0x04, "system undervoltage"),
        (0x02, "system overvoltage"), (0x01, "thermal overload"),
    ]

    public static let buttonWiringText = [
        0: "not decided yet",
        1: "SW1 also reaches the MCU, as built: holding it turns the board off, but only "
            + "plugging in a charger can wake it",
        2: "SW1 reaches only the PMIC: holding it turns the board off, pressing it turns it on",
    ]

    public struct DeviceStatus: Sendable {
        public let uptimeS: UInt32
        public let resetCause: Int
        public let sensors: Int
        public let imuAddr: Int
        public let spectralMode: Int
        public let micRateHz: Int
        public let pmicCID: Int
        public let pmicStatChgA: Int
        public let pmicStatChgB: Int
        public let pmicStatGlbl: Int
        public let fwVersion: Int
        public let imuSamples: UInt32
        public let imuErrors: UInt32
        public let micBlocks: UInt32
        public let micReadErrors: UInt32
        public var imuChipID = 0
        public var tempSources = 0         // bit n: tempChannels[n] works
        public var buttonWiring = 0        // buttonWiringText
        public var pmicErcflag = 0         // ercflagBits: why the PMIC last shut down

        public func sensorOK(_ key: String) -> Bool {
            Argusis.sensorBits.contains { $0.key == key && sensors & $0.bit != 0 }
        }

        public var pmicIdentified: Bool { sensors & Argusis.sensorPMICIdentified != 0 }

        public func resetText() -> String {
            let names = Argusis.resetCauses.filter { resetCause & $0.bit != 0 }.map(\.name)
            return names.isEmpty ? String(format: "unknown (0x%X)", resetCause) : names.joined(separator: ", ")
        }

        public func imuChip() -> String {
            guard imuChipID != 0 else { return "-" }
            return Argusis.imuChips[imuChipID] ?? String(format: "WHO_AM_I 0x%02X", imuChipID)
        }

        public func tempOK(_ channel: Int) -> Bool { tempSources & (1 << channel) != 0 }

        public var chgDtls: Int { (pmicStatChgB >> 4) & 0xF }
        public var chginDtls: Int { (pmicStatChgB >> 2) & 0x3 }
        public var charging: Bool { pmicStatChgB & 0x02 != 0 }
        public var thmDtls: Int { pmicStatChgA & 0x07 }

        public func chargeLimits() -> [String] {
            Argusis.chgALoops.filter { pmicStatChgA & $0.bit != 0 }.map(\.text)
        }

        public func shutdownReasons() -> [String] {
            Argusis.ercflagBits.filter { pmicErcflag & $0.bit != 0 }.map(\.text)
        }

        public func thermalAlarm() -> String? {
            if pmicStatGlbl & Argusis.glblTJAL2 != 0 { return "above the second junction-temperature alarm" }
            if pmicStatGlbl & Argusis.glblTJAL1 != 0 { return "above the first junction-temperature alarm" }
            return nil
        }
    }

    public static func decodeStatus(_ body: Data) throws -> DeviceStatus {
        var bytes = [UInt8](body)
        if bytes.count < deviceStatusSize {     // older firmware
            bytes = Array(bytes.prefix(deviceStatusV1Size))
            bytes += [UInt8](repeating: 0, count: deviceStatusSize - bytes.count)
        }
        var r = ByteReader(bytes)
        return DeviceStatus(
            uptimeS: try r.read(UInt32.self),
            resetCause: Int(try r.read(UInt32.self)),
            sensors: Int(try r.read(UInt16.self)),
            imuAddr: Int(try r.read(UInt8.self)),
            spectralMode: Int(try r.read(UInt8.self)),
            micRateHz: Int(try r.read(UInt16.self)),
            pmicCID: Int(try r.read(UInt8.self)),
            pmicStatChgA: Int(try r.read(UInt8.self)),
            pmicStatChgB: Int(try r.read(UInt8.self)),
            pmicStatGlbl: Int(try r.read(UInt8.self)),
            fwVersion: Int(try r.read(UInt16.self)),
            imuSamples: try r.read(UInt32.self),
            imuErrors: try r.read(UInt32.self),
            micBlocks: try r.read(UInt32.self),
            micReadErrors: try r.read(UInt32.self),
            imuChipID: Int(try r.read(UInt8.self)),
            tempSources: Int(try r.read(UInt8.self)),
            buttonWiring: Int(try r.read(UInt8.self)),
            pmicErcflag: Int(try r.read(UInt8.self)))
    }
}

// MARK: - Battery charging (Cmd.setCharger / getCharger, src/sensors/charger.c)

extension Argusis {
    /// `<BBHHBBBB`; firmware before charging was on by default sent only these 10 bytes.
    public static let chargerInfoSize = 10
    /// `<Bb`
    public static let chargerHoldSize = 2
    public static let chargeCurrentsMA = [7.5, 15.0, 22.5, 30.0, 45.0, 60.0, 75.0, 90.0, 150.0, 300.0]
    public static let chargeVoltagesMV = [4100, 4200, 4000, 4300]
    public static let chargeDefault = (currentMA: 15.0, cvMV: 4100)    // CONFIG_ARGUS_CHARGE_CURRENT_X10MA, _CV_MV
    public static let chargeTempRangeC = (min: 2, max: 45)              // CONFIG_ARGUS_CHARGE_MIN_C, _MAX_C
    public static let chargeHoldText = [
        1: "paused: the board is too warm (above \(chargeTempRangeC.max) C)",
        2: "paused: the board is too cold (below \(chargeTempRangeC.min) C)",
        3: "paused: no temperature could be read",
    ]
    /// Above this the chip's default 95 mA input limit, shared with the board, decides.
    public static let chargeInputLimitMA = 95.0

    public struct ChargerInfo: Sendable {
        public let requested: Bool         // the stored choice: charge whenever input is present
        public let active: Bool            // CHG_EN in the chip now
        public let currentMA: Double       // read back from the chip
        public let cvMV: Int               // read back from the chip
        public let cnfgB: Int
        public let cnfgE: Int
        public let cnfgG: Int
        public let lastError: Int
        public var hold = 0                // why the firmware pauses charging, chargeHoldText
        public var boardTempC: Int?        // what it judges that on; nil if unknown or old firmware

        public func holdText() -> String {
            requested ? (Argusis.chargeHoldText[hold] ?? "") : ""
        }
    }

    public static func decodeCharger(_ body: Data) throws -> ChargerInfo {
        var r = ByteReader(body)
        var info = ChargerInfo(
            requested: try r.read(UInt8.self) != 0,
            active: try r.read(UInt8.self) != 0,
            currentMA: Double(try r.read(UInt16.self)) / 10.0,
            cvMV: Int(try r.read(UInt16.self)),
            cnfgB: Int(try r.read(UInt8.self)),
            cnfgE: Int(try r.read(UInt8.self)),
            cnfgG: Int(try r.read(UInt8.self)),
            lastError: Int(try r.read(UInt8.self)))
        if body.count >= chargerInfoSize + chargerHoldSize {
            info.hold = Int(try r.read(UInt8.self))
            let temp = Int(try r.read(Int8.self))
            info.boardTempC = temp == -128 ? nil : temp
        }
        return info
    }

    public static func encodeCharger(enable: Bool, currentMA: Double = 0, cvMV: Int = 0) -> Data {
        var data = Data()
        data.appendLE(UInt8(enable ? 1 : 0))
        data.appendLE(UInt16(clamping: Int((currentMA * 10).rounded())))
        data.appendLE(UInt16(clamping: cvMV))
        return data
    }
}

// MARK: - Time

extension Argusis {
    /// Extends the 32-bit packet timestamps back to 64 bits.
    public struct TimeUnwrapper: Sendable {
        private var high: UInt64
        private var last: UInt32
        private var primed: Bool

        public init(baseUs: UInt64 = 0) {
            high = baseUs & ~0xFFFF_FFFF
            last = UInt32(truncatingIfNeeded: baseUs)
            primed = baseUs != 0
        }

        public mutating func callAsFunction(_ t32: UInt32) -> UInt64 {
            if primed && t32 < last && (last - t32) > 0x8000_0000 {
                high += 1 << 32
            }
            last = t32
            primed = true
            return high | UInt64(t32)
        }
    }
}

// MARK: - EEG montage

extension Argusis {
    public static let electrodes = [1, 2, 3, 4]

    /// Which snap connectors feed each AFE electrode node on the V1 board.
    public static let electrodeConnectors = [1: "J5", 2: "J13", 3: "J4 + J6", 4: "J7 + J8"]

    public static let biasInternal = 0

    public static let supportedRates = [250, 500, 1000, 2000]

    /// Gain value -> register code, per channel. Channel 1 is the ECG INA (datasheet
    /// Table 7-19), channel 2 the Bio-Z INA (Table 7-29).
    public static let ch1GainCodes = [3: 0, 2: 1, 4: 2, 5: 3, 6: 4, 9: 5, 12: 6]
    public static let ch2GainCodes = [2: 0, 3: 1, 5: 2, 9: 3, 12: 4]
    /// Gains both amplifiers support, what the UI offers for two channels.
    public static let commonGains = Set(ch1GainCodes.keys).intersection(ch2GainCodes.keys).sorted()

    /// Internal bias resistor code -> megaohms (Tables 7-41 / 7-42).
    public static let rbiasMOhm = [0: 100.0, 1: 50.0, 3: 25.0, 7: 12.5, 15: 6.25]
    public static let rbias100M = 0
    public static let rbias25M = 3

    /// Which channel's electrodes carry the EDA/GSR carrier, and the carrier as a division of
    /// the sample rate (eda_freq code -> divider).
    public static let edaOff = 0
    public static let edaCH1 = 1
    public static let edaCH2 = 2
    public static let edaDividers = [2, 4, 8, 16]
    public static let edaDiv4 = 1
    public static let edaDiv16 = 3

    /// Keep a carrier this far from 50 Hz, 60 Hz and their harmonics.
    public static let edaMainsMarginHz = 3.0
    /// EEG below this is what a carrier on the same channel must stay above.
    public static let edaEEGBandHz = 45.0
    /// Both channels' low-pass corner, datasheet section 7.3.4.2.
    public static let edaLPFHz = 370.0
    /// A clipped channel can settle just inside the ADC's usable range.
    public static let edaSaturatedFraction = 0.98

    public static let slotRateHz = 4000
    public static let ppgSlots = 4

    public static let montageVersion = 1
    /// `<BBBBBBBBBBHBB`
    public static let montageWireSize = 14

    public enum MontageError: Int {
        case ok = 0
        case version = 1
        case channels = 2
        case electrode = 3
        case sameElectrode = 4
        case biasConflict = 5
        case gain = 6
        case rbias = 7
        case rate = 8
        case afe = 9
        case eda = 10

        public var text: String {
            switch self {
            case .ok: "valid"
            case .version: "montage format not understood by the firmware"
            case .channels: "channel count must be 1 or 2"
            case .electrode: "electrode numbers must be E1..E4"
            case .sameElectrode: "a channel's + and - electrodes must differ"
            case .biasConflict: "the bias (RLD) electrode cannot also be a sensing electrode"
            case .gain: "gain not supported by that channel's amplifier"
            case .rbias: "internal bias resistor must be 100, 50, 25, 12.5 or 6.25 MOhm"
            case .rate: "sample rate not supported with this channel count / PPG setting"
            case .afe: "the AFE rejected the configuration (see the device log)"
            case .eda: "EDA on CH2 needs CH2 on E1 and E2, and with internal bias CH1 "
                + "must then stay off E1 and E2"
            }
        }
    }

    public struct Montage: Equatable, Sendable {
        public var channels = 1
        public var ch1Pos = 3
        public var ch1Neg = 2
        public var ch2Pos = 1
        public var ch2Neg = 2
        public var bias = 4            // 0 = internal RBIAS, 1..4 = RLD drive electrode
        public var ch1Gain = 2
        public var ch2Gain = 2
        public var rbiasCode = 0
        public var rateHz = 500
        public var ppg = true
        public var eda = Argusis.edaOff  // channel carrying the EDA carrier
        public var edaFreq = 0         // index into edaDividers
        public var edaRbiasCode = 0

        /// Memberwise initializer; public because the synthesized one is internal to the package.
        public init(channels: Int = 1, ch1Pos: Int = 3, ch1Neg: Int = 2, ch2Pos: Int = 1, ch2Neg: Int = 2,
                    bias: Int = 4, ch1Gain: Int = 2, ch2Gain: Int = 2, rbiasCode: Int = 0, rateHz: Int = 500,
                    ppg: Bool = true, eda: Int = Argusis.edaOff, edaFreq: Int = 0, edaRbiasCode: Int = 0) {
            self.channels = channels
            self.ch1Pos = ch1Pos
            self.ch1Neg = ch1Neg
            self.ch2Pos = ch2Pos
            self.ch2Neg = ch2Neg
            self.bias = bias
            self.ch1Gain = ch1Gain
            self.ch2Gain = ch2Gain
            self.rbiasCode = rbiasCode
            self.rateHz = rateHz
            self.ppg = ppg
            self.eda = eda
            self.edaFreq = edaFreq
            self.edaRbiasCode = edaRbiasCode
        }

        // ---- wire format ----

        public func encode() -> Data {
            let edaByte = (eda & 0x3) | (edaFreq & 0x3) << 2 | (edaRbiasCode & 0xF) << 4
            var data = Data()
            for value in [Argusis.montageVersion, channels, ch1Pos, ch1Neg, ch2Pos, ch2Neg,
                          bias, ch1Gain, ch2Gain, rbiasCode] {
                data.appendLE(UInt8(truncatingIfNeeded: value))
            }
            data.appendLE(UInt16(truncatingIfNeeded: rateHz))
            data.appendLE(UInt8(ppg ? 1 : 0))
            data.appendLE(UInt8(truncatingIfNeeded: edaByte))
            return data
        }

        public static func decode(_ data: Data) throws -> Montage {
            guard data.count >= Argusis.montageWireSize else {
                throw ArgusisDecodeError.invalid("montage needs \(Argusis.montageWireSize) bytes, got \(data.count)")
            }
            var r = ByteReader(data)
            let ver = Int(try r.read(UInt8.self))
            guard ver == Argusis.montageVersion else {
                throw ArgusisDecodeError.invalid("montage version \(ver) not supported")
            }
            let ch = Int(try r.read(UInt8.self))
            let p1 = Int(try r.read(UInt8.self))
            let n1 = Int(try r.read(UInt8.self))
            let p2 = Int(try r.read(UInt8.self))
            let n2 = Int(try r.read(UInt8.self))
            let bias = Int(try r.read(UInt8.self))
            let g1 = Int(try r.read(UInt8.self))
            let g2 = Int(try r.read(UInt8.self))
            let rb = Int(try r.read(UInt8.self))
            let rate = Int(try r.read(UInt16.self))
            let ppg = try r.read(UInt8.self) != 0
            let eda = Int(try r.read(UInt8.self))
            return Montage(channels: ch, ch1Pos: p1, ch1Neg: n1, ch2Pos: p2, ch2Neg: n2,
                           bias: bias, ch1Gain: g1, ch2Gain: g2, rbiasCode: rb, rateHz: rate,
                           ppg: ppg, eda: eda & 0x3, edaFreq: (eda >> 2) & 0x3, edaRbiasCode: eda >> 4)
        }

        // ---- rules (mirror src/sensors/montage.c argus_montage_validate) ----

        public func slotsNeeded() -> Int {
            1 + (channels == 2 ? 1 : 0) + (ppg ? Argusis.ppgSlots : 0) + 1
        }

        public func validate() -> MontageError {
            let e = Argusis.electrodes
            guard [1, 2].contains(channels) else { return .channels }
            guard e.contains(ch1Pos), e.contains(ch1Neg) else { return .electrode }
            guard ch1Pos != ch1Neg else { return .sameElectrode }
            if channels == 2 {
                guard e.contains(ch2Pos), e.contains(ch2Neg) else { return .electrode }
                guard ch2Pos != ch2Neg else { return .sameElectrode }
            }
            if bias != Argusis.biasInternal {
                guard e.contains(bias) else { return .electrode }
                if sensingElectrodes().contains(bias) { return .biasConflict }
            } else if Argusis.rbiasMOhm[rbiasCode] == nil {
                return .rbias
            }
            let edaError = validateEDA()
            guard edaError == .ok else { return edaError }
            guard Argusis.ch1GainCodes[ch1Gain] != nil else { return .gain }
            if channels == 2 && Argusis.ch2GainCodes[ch2Gain] == nil { return .gain }
            guard Argusis.supportedRates.contains(rateHz) else { return .rate }
            if slotsNeeded() > Argusis.slotRateHz / rateHz { return .rate }
            return .ok
        }

        private func validateEDA() -> MontageError {
            if eda == Argusis.edaOff { return .ok }
            guard [Argusis.edaCH1, Argusis.edaCH2].contains(eda),
                  Argusis.edaDividers.indices.contains(edaFreq) else { return .eda }
            guard Argusis.rbiasMOhm[edaRbiasCode] != nil else { return .rbias }
            if eda == Argusis.edaCH2 {
                // RBIAS3 and RBIAS4 are fixed to the E1 and E2 pins.
                if channels != 2 || Set([ch2Pos, ch2Neg]) != [1, 2] { return .eda }
                // Internal bias would put RBIAS1/2 on that electrode as well.
                if bias == Argusis.biasInternal && !Set([ch1Pos, ch1Neg]).isDisjoint(with: [1, 2]) {
                    return .eda
                }
            }
            return .ok
        }

        /// Highest supported rate for this channel count and PPG setting.
        public func maxRateHz() -> Int? {
            Argusis.supportedRates.filter { slotsNeeded() <= Argusis.slotRateHz / $0 }.max()
        }

        // ---- EDA carrier ----

        /// Samples per carrier period, 0 with the carrier off.
        public func edaPeriodSamples() -> Int {
            eda != Argusis.edaOff ? Argusis.edaDividers[edaFreq] : 0
        }

        public func edaCarrierHz() -> Double {
            eda != Argusis.edaOff ? Double(rateHz) / Double(edaPeriodSamples()) : 0.0
        }

        public func edaRbiasOhm() -> Double {
            (Argusis.rbiasMOhm[edaRbiasCode] ?? 0) * 1e6
        }

        /// Input level, at the electrodes, that counts as the channel saturating.
        public func edaLimitUV() -> Double {
            let gain = Double(gains()[eda - 1])
            return Argusis.edaSaturatedFraction * Argusis.adcUsableV * 1e6 / gain
        }

        public func edaElectrodes() -> [Int] {
            if eda == Argusis.edaCH1 { return [ch1Pos, ch1Neg] }
            return eda == Argusis.edaCH2 ? [ch2Pos, ch2Neg] : []
        }

        /// What this carrier will disturb. None of it stops it working.
        public func edaWarnings() -> [String] {
            guard eda != Argusis.edaOff else { return [] }
            let f = edaCarrierHz()
            let fs = String(format: "%g", f)
            var out: [String] = []
            if f < Argusis.edaEEGBandHz {
                out.append("the \(fs) Hz carrier is inside the EEG band: that channel's EEG is not usable")
            }
            let nearMains = [50.0, 60.0].contains { m in
                f > m / 2 && abs(f - (f / m).rounded() * m) < Argusis.edaMainsMarginHz
            }
            if nearMains {
                out.append("the \(fs) Hz carrier is close to a mains harmonic")
            }
            if f >= Argusis.edaLPFHz {
                out.append("the \(fs) Hz carrier is above the amplifier's \(String(format: "%g", Argusis.edaLPFHz)) Hz "
                    + "low-pass, which filters most of it away")
            }
            return out
        }

        // ---- presentation ----

        public func sensingElectrodes() -> Set<Int> {
            var s: Set = [ch1Pos, ch1Neg]
            if channels == 2 { s.formUnion([ch2Pos, ch2Neg]) }
            return s
        }

        /// Electrode -> short role description, for the UI, in electrode order.
        public func roles() -> [(electrode: Int, role: String)] {
            var roles: [Int: [String]] = [:]
            roles[ch1Pos, default: []].append("CH1 +")
            roles[ch1Neg, default: []].append("CH1 -")
            if channels == 2 {
                roles[ch2Pos, default: []].append("CH2 +")
                roles[ch2Neg, default: []].append("CH2 -")
            }
            if bias != Argusis.biasInternal {
                roles[bias, default: []].append("bias (RLD)")
            }
            for el in edaElectrodes() {
                roles[el, default: []].append("EDA")
            }
            return Argusis.electrodes.map { el in
                let r = roles[el] ?? []
                return (el, r.isEmpty ? "free" : r.joined(separator: ", "))
            }
        }

        public func channelLabels() -> [String] {
            var labels = ["CH1 E\(ch1Pos)-E\(ch1Neg)"]
            if channels == 2 { labels.append("CH2 E\(ch2Pos)-E\(ch2Neg)") }
            return labels
        }

        public func gains() -> [Int] {
            [ch1Gain] + (channels == 2 ? [ch2Gain] : [])
        }

        /// Microvolts at the electrodes per ADC code, per channel.
        public func uvPerCode() -> [Double] {
            gains().map { Argusis.eegCodeToUV(1, gain: Double($0)) }
        }

        public func describe() -> String {
            let biasText = bias != 0
                ? "RLD on E\(bias)"
                : "internal \(String(format: "%g", Argusis.rbiasMOhm[rbiasCode] ?? 0)) MOhm"
            var text = "\(channelLabels().joined(separator: ", ")) | bias \(biasText) | "
                + "x\(gains().map(String.init).joined(separator: "/x")) | \(rateHz) Hz | PPG \(ppg ? "on" : "off")"
            if eda != Argusis.edaOff {
                text += " | EDA on CH\(eda), \(String(format: "%g", edaCarrierHz())) Hz, "
                    + "\(String(format: "%g", Argusis.rbiasMOhm[edaRbiasCode] ?? 0)) MOhm"
            }
            return text
        }
    }

    public struct Preset: Sendable {
        public let key: String
        public let name: String
        public let summary: String
        public let montage: Montage
    }

    /// The electrode scenarios the V1 board was built to explore. A "free" electrode is left
    /// disconnected from the AFE.
    public static let presets: [Preset] = [
        Preset(
            key: "1ch-2e",
            name: "1 channel, 2 electrodes, internal bias",
            summary: "E3-E2 on channel 1. No bias electrode: the AFE's internal resistors "
                + "hold the inputs at ~0.9 V. E1 and E4 stay free. "
                + "Weakest common-mode rejection of the presets.",
            montage: Montage(channels: 1, ch1Pos: 3, ch1Neg: 2, bias: biasInternal, rbiasCode: 0)),
        Preset(
            key: "1ch-rld",
            name: "1 channel + RLD bias electrode",
            summary: "E3-E2 on channel 1, E4 driven by the right-leg-drive amplifier. "
                + "TI's recommended arrangement. E1 stays free.",
            montage: Montage(channels: 1, ch1Pos: 3, ch1Neg: 2, bias: 4)),
        Preset(
            key: "2ch-ref-rld",
            name: "2 channels, common reference + RLD",
            summary: "CH1 E3-E2 and CH2 E1-E2 share E2 as reference; E4 drives the bias. "
                + "Uses all four electrodes.",
            montage: Montage(channels: 2, ch1Pos: 3, ch1Neg: 2, ch2Pos: 1, ch2Neg: 2, bias: 4)),
        Preset(
            key: "2ch-pairs",
            name: "2 channels, independent pairs, internal bias",
            summary: "CH1 E3-E2 and CH2 E1-E4, no shared reference and no bias electrode "
                + "(internal resistors).",
            montage: Montage(channels: 2, ch1Pos: 3, ch1Neg: 2, ch2Pos: 1, ch2Neg: 4,
                             bias: biasInternal, rbiasCode: 0)),
        Preset(
            key: "eda-shared-2e",
            name: "EEG + EDA on 2 shared electrodes",
            summary: "E3-E2 carries both, 2 electrodes in all. A 125 Hz carrier (at 500 Hz) sits "
                + "above the EEG. The carrier's resistors also set the common mode, so no bias "
                + "electrode is needed, but mains rejection is the weakest here.",
            montage: Montage(channels: 1, ch1Pos: 3, ch1Neg: 2, bias: biasInternal, rbiasCode: 0,
                             eda: edaCH1, edaFreq: edaDiv4, edaRbiasCode: rbias25M)),
        Preset(
            key: "eda-shared-rld",
            name: "EEG + EDA on 2 shared electrodes + RLD",
            summary: "As above with E4 driven by the right-leg-drive amplifier, 3 electrodes in "
                + "all. Same measurement, better mains rejection.",
            montage: Montage(channels: 1, ch1Pos: 3, ch1Neg: 2, bias: 4,
                             eda: edaCH1, edaFreq: edaDiv4, edaRbiasCode: rbias25M)),
        Preset(
            key: "eda-separate",
            name: "EEG on E3-E4, EDA on separate E1-E2",
            summary: "4 electrodes. CH1 is EEG only, on internal bias. CH2 is EDA only, so the "
                + "carrier can be slow: 31 Hz at 500 Hz, closer to a true skin-conductance "
                + "measurement. EDA has to be on E1 and E2.",
            montage: Montage(channels: 2, ch1Pos: 3, ch1Neg: 4, ch2Pos: 1, ch2Neg: 2,
                             bias: biasInternal, rbiasCode: rbias100M,
                             eda: edaCH2, edaFreq: edaDiv16, edaRbiasCode: rbias25M)),
    ]

    /// The preset whose routing matches a montage, ignoring gain/rate/PPG.
    public static func presetMatching(_ montage: Montage) -> Preset? {
        presets.first { p in
            let m = p.montage
            guard m.channels == montage.channels, m.ch1Pos == montage.ch1Pos,
                  m.ch1Neg == montage.ch1Neg, m.bias == montage.bias else { return false }
            if m.channels == 2 && (m.ch2Pos != montage.ch2Pos || m.ch2Neg != montage.ch2Neg) {
                return false
            }
            return m.eda == montage.eda
        }
    }

    // `with_settings` has no Swift counterpart: Montage is a value type, so copy it into a
    // `var` and change the fields directly.
}
