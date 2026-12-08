import Foundation

/// Swift port of `pc_app/argus/protocol.py`: constants, packet decoding and the EEG montage.
///
/// Mirrors the firmware (firmware 1.0.0, protocol version 1); `BLE_PROTOCOL.md` describes the
/// wire format. All multi-byte fields are little-endian. Names follow the Python module, in
/// Swift casing, under the `Argus` namespace.
enum Argus {}

// MARK: - Errors and byte helpers

enum ArgusDecodeError: Error, LocalizedError {
    case tooShort(needed: Int, got: Int)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .tooShort(let needed, let got): "needs \(needed) bytes, got \(got)"
        case .invalid(let message): message
        }
    }
}

/// Sequential little-endian reader over a byte buffer (the `struct.unpack_from` equivalent).
struct ByteReader {
    let bytes: [UInt8]
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.bytes = [UInt8](data)
        self.offset = offset
    }

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func read<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= bytes.count else {
            throw ArgusDecodeError.tooShort(needed: offset + size, got: bytes.count)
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
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

// MARK: - GATT

extension Argus {
    static let svcUUID = "41524755-0001-4b9e-9c3e-a1b2c3d4e5f6"
    static let dataUUID = "41524755-0002-4b9e-9c3e-a1b2c3d4e5f6"
    static let ctrlUUID = "41524755-0003-4b9e-9c3e-a1b2c3d4e5f6"
    static let infoUUID = "41524755-0004-4b9e-9c3e-a1b2c3d4e5f6"

    static let deviceName = "Argusis"

    enum Cmd: UInt8, CaseIterable {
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
    enum LED: UInt8 {
        case pmicRed = 0x00     // brightness 1..31
        case pmicBlue = 0x01    // brightness 1..31
        case spectral = 0xFE    // D3 on the AS7343, brightness in milliamps
        case mcu = 0xFF         // D6, any non-zero brightness is on
    }

    enum Status: UInt8 {
        case ok = 0x00
        case length = 0x01
        case param = 0x02
        case state = 0x03
        case failed = 0x04
        case unknownCmd = 0x05

        var text: String {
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
    struct ControlResponse {
        let opcode: UInt8
        let status: UInt8
        let payload: Data

        var statusText: String {
            Status(rawValue: status)?.text ?? String(format: "status 0x%02X", status)
        }
    }

    static func decodeControlResponse(_ data: Data) -> ControlResponse? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        return ControlResponse(opcode: bytes[0], status: bytes[1], payload: Data(bytes[2...]))
    }

    /// A Control write: the opcode followed by its payload.
    static func encodeCommand(_ cmd: Cmd, payload: Data = Data()) -> Data {
        var data = Data([cmd.rawValue])
        data.append(payload)
        return data
    }
}

// MARK: - Streams and packets

extension Argus {
    enum Stream: UInt8, CaseIterable {
        case eeg = 0
        case ppg = 1
        case bioz = 2
        case imu = 3
        case temp = 4
        case mic = 5
        case battery = 6
        case spectral = 7

        /// Lower-case name, as `STREAM_NAMES`.
        var name: String { String(describing: self) }

        /// Bytes per value on the wire, fixed per stream type. Channel counts are NOT fixed
        /// (EEG has 1 or 2, PPG depends on the phase table), so the decoder works them out
        /// from each packet's length.
        var valueBytes: Int {
            switch self {
            case .eeg, .ppg, .bioz: 3
            case .imu, .mic, .spectral: 2
            case .temp: 4
            case .battery: 1
            }
        }

        /// Battery and spectral values are unsigned; everything else is signed.
        var isUnsigned: Bool { self == .battery || self == .spectral }
    }

    /// stream, flags, seq, t_us, period_us, frames (`<BBHIIH`).
    static let packetHeaderSize = 14
    static let flagDropped: UInt8 = 0x01

    /// stream, channels, bytes_per_value, flags, rate_mhz (`<BBBBI`).
    static let streamDescSize = 8

    /// proto_version, stream_count, pkt_max, fw_version (`<BBHI`).
    static let infoSize = 8

    static let statsFields = [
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
    static let adcFullScaleV = 1.11
    static let adcFullScaleCodes = Double(1 << 21)
    static let adcUsableV = 1.0     // for ECG channels, datasheet Table 7-4

    /// ADC code to microvolts at the electrodes.
    static func eegCodeToUV(_ code: Int, gain: Double) -> Double {
        Double(code) * (adcFullScaleV / adcFullScaleCodes) / gain * 1e6
    }

    struct Packet {
        let stream: UInt8
        let flags: UInt8
        let seq: UInt16
        let tUs: UInt32         // low 32 bits of device uptime, first frame
        let periodUs: UInt32
        let frames: Int
        let channels: Int
        let values: [Int]       // frames x channels, row-major

        var kind: Stream? { Stream(rawValue: stream) }

        var droppedBefore: Bool { flags & Argus.flagDropped != 0 }

        func row(_ frame: Int) -> ArraySlice<Int> {
            values[(frame * channels)..<((frame + 1) * channels)]
        }

        func rows() -> [ArraySlice<Int>] {
            (0..<frames).map(row)
        }
    }

    static func unpackValues(_ bytes: UnsafeRawBufferPointer, from start: Int, count: Int, width: Int, signed: Bool) -> [Int] {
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
    static func decodePacket(_ data: Data) -> Packet? {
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
    struct Info {
        let protoVersion: Int
        let streamCount: Int
        let pktMax: Int
        let fwVersion: UInt32
    }

    static func decodeInfo(_ data: Data) throws -> Info {
        var r = ByteReader(data)
        return Info(protoVersion: Int(try r.read(UInt8.self)),
                    streamCount: Int(try r.read(UInt8.self)),
                    pktMax: Int(try r.read(UInt16.self)),
                    fwVersion: try r.read(UInt32.self))
    }
}

// MARK: - AS7343 spectral frames (src/sensors/spectral_source.c)

extension Argus {
    /// The twelve band channels, in wire order: by centre wavelength in nm.
    static let spectralBands: [(name: String, nm: Int)] = [
        ("F1", 405), ("F2", 425), ("FZ", 450), ("F3", 475), ("F4", 515), ("F5", 550),
        ("FY", 555), ("FXL", 600), ("F6", 640), ("F7", 690), ("F8", 745), ("NIR", 855),
    ]
    static let spectralColumns: [String] =
        spectralBands.map { "\($0.name)_\($0.nm)nm" } + ["VIS", "FD", "gain_code", "flags"]

    static let spectralFlagSaturated = 0x01
    static let spectralFlagLEDOn = 0x02
    static let spectralFlagFast = 0x04

    static let spectralGainMax = 12         // AGAIN code: 0 is 0.5x, each step doubles
    static let spectralLEDMinMA = 4
    static let spectralLEDMaxMA = 12        // led-max-microamp in the board devicetree

    // Measurement modes (Cmd.setSpectralMode) and the rates each allows.
    static let spectralModeFull = 0         // all 12 bands, up to 5 Hz
    static let spectralModeFast = 1         // FZ, FY, FXL, NIR + VIS/FD only, up to 45 Hz
    static let spectralModeNames = [spectralModeFull: "full spectrum",
                                    spectralModeFast: "fast (4 bands)"]
    static let spectralRateMaxHz = [spectralModeFull: 5.0, spectralModeFast: 45.0]
    static let spectralRateDefaultHz = [spectralModeFull: 2.0, spectralModeFast: 40.0]
    /// Bands the fast mode measures; the others read zero in it.
    static let spectralFastBands: Set<String> = ["FZ", "FY", "FXL", "NIR"]

    /// TEMP frames (src/sensors/temp_source.c): one int32 in micro-degrees C per source, in
    /// this order. `tempUnavailable` marks a source that is not fitted or failed that time.
    /// Firmware before the multi-source change sent only the first (skin) channel.
    static let tempChannels = ["Skin (MAX30210)", "MCU die (nRF54L15)", "IMU die (LSM6DSV16B)"]
    static let tempColumns = ["skin_udegC", "mcu_die_udegC", "imu_die_udegC"]
    static let tempUnavailable = Int(Int32.min)

    /// IMU WHO_AM_I values the firmware accepts.
    static let imuChips = [0x71: "LSM6DSV16B", 0x70: "LSM6DSV16X"]

    /// One TEMP frame -> degrees C per channel, nil where unavailable.
    static func decodeTemps<C: Collection<Int>>(_ row: C) -> [Double?] {
        row.map { $0 == tempUnavailable ? nil : Double($0) / 1e6 }
    }

    /// Microphone stream rates (Cmd.setRate on Stream.mic, in mHz like the rest).
    static let micRatesHz = [16000, 8000]

    /// The microphone rate a packet's period_us stands for. The header carries whole
    /// microseconds, so 16 kHz arrives as 62 us, not 62.5.
    static func micRateHz(periodUs: UInt32) -> Int {
        guard periodUs != 0 else { return micRatesHz[0] }
        return micRatesHz.min { abs(1e6 / Double($0) - Double(periodUs)) < abs(1e6 / Double($1) - Double(periodUs)) }!
    }

    /// The default PPG phase table: TX1 drives the SFH 7050's infrared LED and TX2 its red
    /// LED (docs/HARDWARE.md, PPG optics), each sampled minus ambient.
    static let ppgChannelLabels = ["IR 950 nm (TX1) - ambient", "Red 660 nm (TX2) - ambient"]

    /// AGAIN code to the gain factor: 0 -> 0.5x ... 12 -> 2048x.
    static func spectralGain(_ code: Int) -> Double {
        0.5 * Double(1 << code)
    }

    struct SpectralReading {
        let bands: [(name: String, counts: Int)]    // raw counts, in wavelength order
        let vis: Int
        let fd: Int
        let gainCode: Int
        let saturated: Bool
        let ledOn: Bool
        var fast = false    // fast mode: only spectralFastBands are measured

        var gain: Double { Argus.spectralGain(gainCode) }

        /// (name, nm) of the bands this reading actually measured.
        func measuredBands() -> [(name: String, nm: Int)] {
            fast ? Argus.spectralBands.filter { Argus.spectralFastBands.contains($0.name) } : Argus.spectralBands
        }
    }

    /// One 16-value SPECTRAL frame (a Packet row) to a SpectralReading.
    static func decodeSpectral<C: Collection<Int>>(_ row: C) throws -> SpectralReading {
        let row = Array(row)
        guard row.count >= spectralColumns.count else {
            throw ArgusDecodeError.invalid("spectral frame has \(row.count) values, expected \(spectralColumns.count)")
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

    struct StreamDesc {
        let stream: Int
        let channels: Int
        let valueBytes: Int
        let enabled: Bool
        let rateMHz: UInt32

        var rateHz: Double { Double(rateMHz) / 1000.0 }
    }

    static func decodeStreamDescs(_ body: Data) -> [StreamDesc] {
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
    static func decodeStats(_ body: Data) -> [(name: String, value: UInt32)] {
        var r = ByteReader(body)
        let n = min(statsFields.count, body.count / 4)
        return (0..<n).map { i in (statsFields[i], (try? r.read(UInt32.self)) ?? 0) }
    }
}

// MARK: - Battery frames

extension Argus {
    /// One BATTERY frame (4 x uint8), as BLE_PROTOCOL.md describes.
    struct BatteryReading: Equatable {
        let status: Int         // 0 off, 1 charging, 2 done, 3 fault
        let percent: Int?       // nil when the level is unknown (0xFF)
        let chargerInput: Bool
        let levelUnknown: Bool
        let rawChgDtls: Int

        static let statusText = [0: "off", 1: "charging", 2: "done", 3: "fault"]

        var statusDescription: String {
            Self.statusText[status] ?? "status \(status)"
        }

        var chgDtlsText: String {
            Argus.chgDtlsText[rawChgDtls] ?? String(format: "0x%X", rawChgDtls)
        }
    }

    static func decodeBattery<C: Collection<Int>>(_ row: C) throws -> BatteryReading {
        let row = Array(row)
        guard row.count >= 4 else {
            throw ArgusDecodeError.invalid("battery frame has \(row.count) values, expected 4")
        }
        return BatteryReading(status: row[0],
                              percent: row[1] == 0xFF ? nil : row[1],
                              chargerInput: row[2] & 0x01 != 0,
                              levelUnknown: row[2] & 0x02 != 0,
                              rawChgDtls: row[3])
    }
}

// MARK: - Link quality (Cmd.getLink, struct argus_link_info in src/ble/ble.h)

extension Argus {
    /// `<bbHHHBBHHHIIHBB`
    static let linkInfoSize = 28
    static let linkUnknownDBm = 127

    static let phyNames = [0: "-", 1: "1M", 2: "2M", 4: "Coded"]

    /// The HCI disconnect reasons a BLE link actually ends with.
    static let disconnectReasons = [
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

    static let txPowerLevelsDBm = [8, 6, 4, 2, 0, -4, -8, -12, -16, -20, -40]

    struct LinkInfo {
        let rssiDBm: Int
        let txPowerDBm: Int
        let intervalMs: Double
        let latency: Int
        let timeoutMs: Int
        let txPHY: Int
        let rxPHY: Int
        let attMTU: Int
        let txDataLen: Int
        let rxDataLen: Int
        let notifyTimeouts: UInt32
        let notifyErrors: UInt32
        let connections: Int
        let lastDisconnectReason: Int

        var rssi: Int? { rssiDBm == Argus.linkUnknownDBm ? nil : rssiDBm }
        var txPower: Int? { txPowerDBm == Argus.linkUnknownDBm ? nil : txPowerDBm }

        func disconnectText() -> String {
            Argus.disconnectReasons[lastDisconnectReason]
                ?? String(format: "HCI reason 0x%02X", lastDisconnectReason)
        }
    }

    static func decodeLink(_ body: Data) throws -> LinkInfo {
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

extension Argus {
    /// `<IIHBBHBBBBHIIIIBBBB`
    static let deviceStatusSize = 40
    static let deviceStatusV1Size = 36      // before imu_chip_id and temp_sources

    static let sensorBits: [(key: String, bit: Int, name: String)] = [
        ("afe", 0x01, "AFE4960P (EEG / PPG)"),
        ("imu", 0x02, "LSM6DSV16B (motion)"),
        ("temp", 0x04, "Temperature (any source)"),
        ("mic", 0x08, "SPH0641 (microphone)"),
        ("pmic", 0x10, "MAX77650 (power)"),
        ("spectral", 0x20, "AS7343 (spectral)"),
    ]
    static let sensorPMICIdentified = 0x40

    /// Zephyr hwinfo RESET_* bits.
    static let resetCauses: [(bit: Int, name: String)] = [
        (0x0001, "reset pin"), (0x0002, "software"), (0x0004, "brownout"),
        (0x0008, "power-on"), (0x0010, "watchdog"), (0x0020, "debugger"),
        (0x0040, "security"), (0x0080, "wake from low power"), (0x0100, "CPU lockup"),
    ]

    // MAX77650 status fields (Programmer's Guide UG6428, sections 9.1.4, 9.2.3, 9.2.4).
    static let chgDtlsText = [
        0x0: "charger off", 0x1: "prequalification", 0x2: "fast charge, constant current",
        0x3: "fast charge CC (JEITA)", 0x4: "fast charge, constant voltage",
        0x5: "fast charge CV (JEITA)", 0x6: "top-off", 0x7: "top-off (JEITA)",
        0x8: "done", 0x9: "done (JEITA)", 0xA: "suspended: prequalification timer fault",
        0xB: "suspended: fast-charge timer fault", 0xC: "suspended: battery temperature fault",
    ]
    static let chginDtlsText = [0: "below undervoltage lockout (no charger)",
                                1: "above overvoltage lockout", 2: "being debounced", 3: "valid"]
    static let thmDtlsText = [0: "not monitored", 1: "cold", 2: "cool", 3: "warm", 4: "hot", 5: "normal"]
    /// STAT_CHG_A: charger control loops that limit the charge right now.
    static let chgALoops: [(bit: Int, text: String)] = [
        (0x40, "input voltage at its minimum"), (0x20, "input current at its limit"),
        (0x10, "system voltage at its minimum"), (0x08, "die temperature limit"),
    ]
    // STAT_GLBL.
    static let glblTJAL2 = 0x10
    static let glblTJAL1 = 0x08
    static let glblNENLow = 0x04

    /// ERCFLAG: what ended the PMIC's previous power cycle (read once at boot).
    static let ercflagBits: [(bit: Int, text: String)] = [
        (0x40, "PWR_HLD released"), (0x20, "software cold reset"), (0x10, "software off"),
        (0x08, "manual reset (nEN held)"), (0x04, "system undervoltage"),
        (0x02, "system overvoltage"), (0x01, "thermal overload"),
    ]

    static let buttonWiringText = [
        0: "not decided yet",
        1: "SW1 also reaches the MCU, as built: holding it turns the board off, but only "
            + "plugging in a charger can wake it",
        2: "SW1 reaches only the PMIC: holding it turns the board off, pressing it turns it on",
    ]

    struct DeviceStatus {
        let uptimeS: UInt32
        let resetCause: Int
        let sensors: Int
        let imuAddr: Int
        let spectralMode: Int
        let micRateHz: Int
        let pmicCID: Int
        let pmicStatChgA: Int
        let pmicStatChgB: Int
        let pmicStatGlbl: Int
        let fwVersion: Int
        let imuSamples: UInt32
        let imuErrors: UInt32
        let micBlocks: UInt32
        let micReadErrors: UInt32
        var imuChipID = 0
        var tempSources = 0         // bit n: tempChannels[n] works
        var buttonWiring = 0        // buttonWiringText
        var pmicErcflag = 0         // ercflagBits: why the PMIC last shut down

        func sensorOK(_ key: String) -> Bool {
            Argus.sensorBits.contains { $0.key == key && sensors & $0.bit != 0 }
        }

        var pmicIdentified: Bool { sensors & Argus.sensorPMICIdentified != 0 }

        func resetText() -> String {
            let names = Argus.resetCauses.filter { resetCause & $0.bit != 0 }.map(\.name)
            return names.isEmpty ? String(format: "unknown (0x%X)", resetCause) : names.joined(separator: ", ")
        }

        func imuChip() -> String {
            guard imuChipID != 0 else { return "-" }
            return Argus.imuChips[imuChipID] ?? String(format: "WHO_AM_I 0x%02X", imuChipID)
        }

        func tempOK(_ channel: Int) -> Bool { tempSources & (1 << channel) != 0 }

        var chgDtls: Int { (pmicStatChgB >> 4) & 0xF }
        var chginDtls: Int { (pmicStatChgB >> 2) & 0x3 }
        var charging: Bool { pmicStatChgB & 0x02 != 0 }
        var thmDtls: Int { pmicStatChgA & 0x07 }

        func chargeLimits() -> [String] {
            Argus.chgALoops.filter { pmicStatChgA & $0.bit != 0 }.map(\.text)
        }

        func shutdownReasons() -> [String] {
            Argus.ercflagBits.filter { pmicErcflag & $0.bit != 0 }.map(\.text)
        }

        func thermalAlarm() -> String? {
            if pmicStatGlbl & Argus.glblTJAL2 != 0 { return "above the second junction-temperature alarm" }
            if pmicStatGlbl & Argus.glblTJAL1 != 0 { return "above the first junction-temperature alarm" }
            return nil
        }
    }

    static func decodeStatus(_ body: Data) throws -> DeviceStatus {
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

extension Argus {
    /// `<BBHHBBBB`; firmware before charging was on by default sent only these 10 bytes.
    static let chargerInfoSize = 10
    /// `<Bb`
    static let chargerHoldSize = 2
    static let chargeCurrentsMA = [7.5, 15.0, 22.5, 30.0, 45.0, 60.0, 75.0, 90.0, 150.0, 300.0]
    static let chargeVoltagesMV = [4100, 4200, 4000, 4300]
    static let chargeDefault = (currentMA: 15.0, cvMV: 4100)    // CONFIG_ARGUS_CHARGE_CURRENT_X10MA, _CV_MV
    static let chargeTempRangeC = (min: 2, max: 45)              // CONFIG_ARGUS_CHARGE_MIN_C, _MAX_C
    static let chargeHoldText = [
        1: "paused: the board is too warm (above \(chargeTempRangeC.max) C)",
        2: "paused: the board is too cold (below \(chargeTempRangeC.min) C)",
        3: "paused: no temperature could be read",
    ]
    /// Above this the chip's default 95 mA input limit, shared with the board, decides.
    static let chargeInputLimitMA = 95.0

    struct ChargerInfo {
        let requested: Bool         // the stored choice: charge whenever input is present
        let active: Bool            // CHG_EN in the chip now
        let currentMA: Double       // read back from the chip
        let cvMV: Int               // read back from the chip
        let cnfgB: Int
        let cnfgE: Int
        let cnfgG: Int
        let lastError: Int
        var hold = 0                // why the firmware pauses charging, chargeHoldText
        var boardTempC: Int?        // what it judges that on; nil if unknown or old firmware

        func holdText() -> String {
            requested ? (Argus.chargeHoldText[hold] ?? "") : ""
        }
    }

    static func decodeCharger(_ body: Data) throws -> ChargerInfo {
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

    static func encodeCharger(enable: Bool, currentMA: Double = 0, cvMV: Int = 0) -> Data {
        var data = Data()
        data.appendLE(UInt8(enable ? 1 : 0))
        data.appendLE(UInt16(clamping: Int((currentMA * 10).rounded())))
        data.appendLE(UInt16(clamping: cvMV))
        return data
    }
}

// MARK: - Time

extension Argus {
    /// Extends the 32-bit packet timestamps back to 64 bits.
    struct TimeUnwrapper {
        private var high: UInt64
        private var last: UInt32
        private var primed: Bool

        init(baseUs: UInt64 = 0) {
            high = baseUs & ~0xFFFF_FFFF
            last = UInt32(truncatingIfNeeded: baseUs)
            primed = baseUs != 0
        }

        mutating func callAsFunction(_ t32: UInt32) -> UInt64 {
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

extension Argus {
    static let electrodes = [1, 2, 3, 4]

    /// Which snap connectors feed each AFE electrode node on the V1 board.
    static let electrodeConnectors = [1: "J5", 2: "J13", 3: "J4 + J6", 4: "J7 + J8"]

    static let biasInternal = 0

    static let supportedRates = [250, 500, 1000, 2000]

    /// Gain value -> register code, per channel. Channel 1 is the ECG INA (datasheet
    /// Table 7-19), channel 2 the Bio-Z INA (Table 7-29).
    static let ch1GainCodes = [3: 0, 2: 1, 4: 2, 5: 3, 6: 4, 9: 5, 12: 6]
    static let ch2GainCodes = [2: 0, 3: 1, 5: 2, 9: 3, 12: 4]
    /// Gains both amplifiers support, what the UI offers for two channels.
    static let commonGains = Set(ch1GainCodes.keys).intersection(ch2GainCodes.keys).sorted()

    /// Internal bias resistor code -> megaohms (Tables 7-41 / 7-42).
    static let rbiasMOhm = [0: 100.0, 1: 50.0, 3: 25.0, 7: 12.5, 15: 6.25]
    static let rbias100M = 0
    static let rbias25M = 3

    /// Which channel's electrodes carry the EDA/GSR carrier, and the carrier as a division of
    /// the sample rate (eda_freq code -> divider).
    static let edaOff = 0
    static let edaCH1 = 1
    static let edaCH2 = 2
    static let edaDividers = [2, 4, 8, 16]
    static let edaDiv4 = 1
    static let edaDiv16 = 3

    /// Keep a carrier this far from 50 Hz, 60 Hz and their harmonics.
    static let edaMainsMarginHz = 3.0
    /// EEG below this is what a carrier on the same channel must stay above.
    static let edaEEGBandHz = 45.0
    /// Both channels' low-pass corner, datasheet section 7.3.4.2.
    static let edaLPFHz = 370.0
    /// A clipped channel can settle just inside the ADC's usable range.
    static let edaSaturatedFraction = 0.98

    static let slotRateHz = 4000
    static let ppgSlots = 4

    static let montageVersion = 1
    /// `<BBBBBBBBBBHBB`
    static let montageWireSize = 14

    enum MontageError: Int {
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

        var text: String {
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

    struct Montage: Equatable {
        var channels = 1
        var ch1Pos = 3
        var ch1Neg = 2
        var ch2Pos = 1
        var ch2Neg = 2
        var bias = 4            // 0 = internal RBIAS, 1..4 = RLD drive electrode
        var ch1Gain = 2
        var ch2Gain = 2
        var rbiasCode = 0
        var rateHz = 500
        var ppg = true
        var eda = Argus.edaOff  // channel carrying the EDA carrier
        var edaFreq = 0         // index into edaDividers
        var edaRbiasCode = 0

        // ---- wire format ----

        func encode() -> Data {
            let edaByte = (eda & 0x3) | (edaFreq & 0x3) << 2 | (edaRbiasCode & 0xF) << 4
            var data = Data()
            for value in [Argus.montageVersion, channels, ch1Pos, ch1Neg, ch2Pos, ch2Neg,
                          bias, ch1Gain, ch2Gain, rbiasCode] {
                data.appendLE(UInt8(truncatingIfNeeded: value))
            }
            data.appendLE(UInt16(truncatingIfNeeded: rateHz))
            data.appendLE(UInt8(ppg ? 1 : 0))
            data.appendLE(UInt8(truncatingIfNeeded: edaByte))
            return data
        }

        static func decode(_ data: Data) throws -> Montage {
            guard data.count >= Argus.montageWireSize else {
                throw ArgusDecodeError.invalid("montage needs \(Argus.montageWireSize) bytes, got \(data.count)")
            }
            var r = ByteReader(data)
            let ver = Int(try r.read(UInt8.self))
            guard ver == Argus.montageVersion else {
                throw ArgusDecodeError.invalid("montage version \(ver) not supported")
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

        func slotsNeeded() -> Int {
            1 + (channels == 2 ? 1 : 0) + (ppg ? Argus.ppgSlots : 0) + 1
        }

        func validate() -> MontageError {
            let e = Argus.electrodes
            guard [1, 2].contains(channels) else { return .channels }
            guard e.contains(ch1Pos), e.contains(ch1Neg) else { return .electrode }
            guard ch1Pos != ch1Neg else { return .sameElectrode }
            if channels == 2 {
                guard e.contains(ch2Pos), e.contains(ch2Neg) else { return .electrode }
                guard ch2Pos != ch2Neg else { return .sameElectrode }
            }
            if bias != Argus.biasInternal {
                guard e.contains(bias) else { return .electrode }
                if sensingElectrodes().contains(bias) { return .biasConflict }
            } else if Argus.rbiasMOhm[rbiasCode] == nil {
                return .rbias
            }
            let edaError = validateEDA()
            guard edaError == .ok else { return edaError }
            guard Argus.ch1GainCodes[ch1Gain] != nil else { return .gain }
            if channels == 2 && Argus.ch2GainCodes[ch2Gain] == nil { return .gain }
            guard Argus.supportedRates.contains(rateHz) else { return .rate }
            if slotsNeeded() > Argus.slotRateHz / rateHz { return .rate }
            return .ok
        }

        private func validateEDA() -> MontageError {
            if eda == Argus.edaOff { return .ok }
            guard [Argus.edaCH1, Argus.edaCH2].contains(eda),
                  Argus.edaDividers.indices.contains(edaFreq) else { return .eda }
            guard Argus.rbiasMOhm[edaRbiasCode] != nil else { return .rbias }
            if eda == Argus.edaCH2 {
                // RBIAS3 and RBIAS4 are fixed to the E1 and E2 pins.
                if channels != 2 || Set([ch2Pos, ch2Neg]) != [1, 2] { return .eda }
                // Internal bias would put RBIAS1/2 on that electrode as well.
                if bias == Argus.biasInternal && !Set([ch1Pos, ch1Neg]).isDisjoint(with: [1, 2]) {
                    return .eda
                }
            }
            return .ok
        }

        /// Highest supported rate for this channel count and PPG setting.
        func maxRateHz() -> Int? {
            Argus.supportedRates.filter { slotsNeeded() <= Argus.slotRateHz / $0 }.max()
        }

        // ---- EDA carrier ----

        /// Samples per carrier period, 0 with the carrier off.
        func edaPeriodSamples() -> Int {
            eda != Argus.edaOff ? Argus.edaDividers[edaFreq] : 0
        }

        func edaCarrierHz() -> Double {
            eda != Argus.edaOff ? Double(rateHz) / Double(edaPeriodSamples()) : 0.0
        }

        func edaRbiasOhm() -> Double {
            (Argus.rbiasMOhm[edaRbiasCode] ?? 0) * 1e6
        }

        /// Input level, at the electrodes, that counts as the channel saturating.
        func edaLimitUV() -> Double {
            let gain = Double(gains()[eda - 1])
            return Argus.edaSaturatedFraction * Argus.adcUsableV * 1e6 / gain
        }

        func edaElectrodes() -> [Int] {
            if eda == Argus.edaCH1 { return [ch1Pos, ch1Neg] }
            return eda == Argus.edaCH2 ? [ch2Pos, ch2Neg] : []
        }

        /// What this carrier will disturb. None of it stops it working.
        func edaWarnings() -> [String] {
            guard eda != Argus.edaOff else { return [] }
            let f = edaCarrierHz()
            let fs = String(format: "%g", f)
            var out: [String] = []
            if f < Argus.edaEEGBandHz {
                out.append("the \(fs) Hz carrier is inside the EEG band: that channel's EEG is not usable")
            }
            let nearMains = [50.0, 60.0].contains { m in
                f > m / 2 && abs(f - (f / m).rounded() * m) < Argus.edaMainsMarginHz
            }
            if nearMains {
                out.append("the \(fs) Hz carrier is close to a mains harmonic")
            }
            if f >= Argus.edaLPFHz {
                out.append("the \(fs) Hz carrier is above the amplifier's \(String(format: "%g", Argus.edaLPFHz)) Hz "
                    + "low-pass, which filters most of it away")
            }
            return out
        }

        // ---- presentation ----

        func sensingElectrodes() -> Set<Int> {
            var s: Set = [ch1Pos, ch1Neg]
            if channels == 2 { s.formUnion([ch2Pos, ch2Neg]) }
            return s
        }

        /// Electrode -> short role description, for the UI, in electrode order.
        func roles() -> [(electrode: Int, role: String)] {
            var roles: [Int: [String]] = [:]
            roles[ch1Pos, default: []].append("CH1 +")
            roles[ch1Neg, default: []].append("CH1 -")
            if channels == 2 {
                roles[ch2Pos, default: []].append("CH2 +")
                roles[ch2Neg, default: []].append("CH2 -")
            }
            if bias != Argus.biasInternal {
                roles[bias, default: []].append("bias (RLD)")
            }
            for el in edaElectrodes() {
                roles[el, default: []].append("EDA")
            }
            return Argus.electrodes.map { el in
                let r = roles[el] ?? []
                return (el, r.isEmpty ? "free" : r.joined(separator: ", "))
            }
        }

        func channelLabels() -> [String] {
            var labels = ["CH1 E\(ch1Pos)-E\(ch1Neg)"]
            if channels == 2 { labels.append("CH2 E\(ch2Pos)-E\(ch2Neg)") }
            return labels
        }

        func gains() -> [Int] {
            [ch1Gain] + (channels == 2 ? [ch2Gain] : [])
        }

        /// Microvolts at the electrodes per ADC code, per channel.
        func uvPerCode() -> [Double] {
            gains().map { Argus.eegCodeToUV(1, gain: Double($0)) }
        }

        func describe() -> String {
            let biasText = bias != 0
                ? "RLD on E\(bias)"
                : "internal \(String(format: "%g", Argus.rbiasMOhm[rbiasCode] ?? 0)) MOhm"
            var text = "\(channelLabels().joined(separator: ", ")) | bias \(biasText) | "
                + "x\(gains().map(String.init).joined(separator: "/x")) | \(rateHz) Hz | PPG \(ppg ? "on" : "off")"
            if eda != Argus.edaOff {
                text += " | EDA on CH\(eda), \(String(format: "%g", edaCarrierHz())) Hz, "
                    + "\(String(format: "%g", Argus.rbiasMOhm[edaRbiasCode] ?? 0)) MOhm"
            }
            return text
        }
    }

    struct Preset {
        let key: String
        let name: String
        let summary: String
        let montage: Montage
    }

    /// The electrode scenarios the V1 board was built to explore. A "free" electrode is left
    /// disconnected from the AFE.
    static let presets: [Preset] = [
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
    static func presetMatching(_ montage: Montage) -> Preset? {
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
