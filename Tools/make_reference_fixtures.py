#!/usr/bin/env python3
"""Generate ArgusisCore/Tests/ArgusisCoreTests/ReferenceFixtures.swift: known-answer fixtures for VT-01.

Packets are built here byte by byte from known sample values (struct packing, not the
app's code), then decoded with the Argusis kit's reference decoder, pc_app/argus/protocol.py.
Every fixture must decode in the reference to exactly the values it was built from, so
the expected values in the Swift file are independent of the Swift implementation.

    python3 -I Tools/make_reference_fixtures.py \
        --protocol ~/Downloads/Argusis_App_Developer_Kit/pc_app/argus/protocol.py \
        --out ArgusisCore/Tests/ArgusisCoreTests/ReferenceFixtures.swift
"""
import argparse
import importlib.util
import struct

INT24_MAX, INT24_MIN = 0x7FFFFF, -0x800000
INT32_MAX, INT32_MIN = 0x7FFFFFFF, -0x80000000


def load_protocol(path):
    spec = importlib.util.spec_from_file_location("argusis_reference_protocol", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ---------------------------------------------------------------- packet building

def pack_value(value, width, signed):
    if width == 3:
        if not (INT24_MIN <= value <= INT24_MAX) if signed else not (0 <= value < 1 << 24):
            raise ValueError("24-bit value out of range: %d" % value)
        return (value & 0xFFFFFF).to_bytes(3, "little")
    fmt = {1: "b", 2: "h", 4: "i"}[width]
    return struct.pack("<" + (fmt if signed else fmt.upper()), value)


def build_packet(stream, rows, width, signed, flags=0, seq=1, t_us=1_000_000, period_us=2000):
    """Header <BBHIIH (stream, flags, seq, t_us, period_us, frames) then rows of values."""
    header = struct.pack("<BBHIIH", stream, flags, seq, t_us, period_us, len(rows))
    payload = b"".join(pack_value(v, width, signed) for row in rows for v in row)
    return header + payload


def header(stream, frames, flags=0, seq=1, t_us=1_000_000, period_us=2000):
    return struct.pack("<BBHIIH", stream, flags, seq, t_us, period_us, frames)


def column(values):
    return [[v] for v in values]


INT24_EDGES = [0, 1, -1, 2, -2, INT24_MAX, INT24_MIN, INT24_MAX - 1, INT24_MIN + 1,
               0x400000, -0x400000, 0x123456, -0x123456, 0x7FFFFC, -0x7FFFFC]
INT16_EDGES = [0, 1, -1, 32767, -32768, 32766, -32767, 1000, -1000]


def valid_cases():
    """(name, stream, rows, width, signed, header overrides)."""
    eeg2 = [[INT24_EDGES[i], INT24_EDGES[-1 - i]] for i in range(len(INT24_EDGES))]
    ramp = [[(i * 110_377) % (1 << 23) - (1 << 22)] for i in range(76)]  # 14 + 76*3 = 242 bytes
    return [
        ("eeg_1ch_int24_boundaries", 0, column(INT24_EDGES), 3, True, {}),
        ("eeg_2ch_int24_boundaries", 0, eeg2, 3, True, {}),
        ("eeg_1ch_76_frames_near_max_mtu", 0, ramp, 3, True, {"period_us": 4000}),
        ("ppg_2ch_int24_boundaries", 1, eeg2, 3, True, {"period_us": 16000}),
        ("bioz_2ch_int24", 2, [[INT24_MAX, INT24_MIN], [-1, 1]], 3, True, {}),
        ("imu_6ch_int16_boundaries", 3,
         [INT16_EDGES[:6], INT16_EDGES[3:9], [-1] * 6], 2, True, {"period_us": 8333}),
        ("temp_3ch_int32_boundaries", 4,
         [[33_600_000, INT32_MIN, 30_000_000], [INT32_MAX, -1, 0], [1, INT32_MIN + 1, -40_000_000]],
         4, True, {"period_us": 1_000_000}),
        ("mic_1ch_int16_boundaries", 5, column(INT16_EDGES * 4), 2, True, {"period_us": 62}),
        ("battery_4ch_uint8", 6, [[1, 255, 3, 8], [0, 0, 0, 0], [255, 100, 1, 12]], 1, False,
         {"period_us": 10_000_000}),
        ("spectral_16ch_uint16_boundaries", 7,
         [[0, 1, 255, 256, 32767, 32768, 65534, 65535, 1000, 2000, 3000, 4000, 5000, 6000, 7, 0],
          [65535] * 16], 2, False, {"period_us": 500_000}),
        ("header_max_fields", 0, column([5, -5]), 3, True,
         {"flags": 0xFF, "seq": 0xFFFF, "t_us": 0xFFFFFFFF, "period_us": 0xFFFFFFFF}),
        ("header_zero_fields", 0, column([5, -5]), 3, True,
         {"flags": 0, "seq": 0, "t_us": 0, "period_us": 0}),
        ("dropped_flag_set", 3, [[1, 2, 3, 4, 5, 6]], 2, True, {"flags": 0x01, "seq": 42}),
    ]


def invalid_cases():
    """(name, bytes, reason). The reference decoder must reject every one."""
    return [
        ("empty", b"", "shorter than the 14-byte header"),
        ("header_13_bytes", header(0, 1)[:13], "shorter than the 14-byte header"),
        ("unknown_stream_8", header(8, 1) + b"\x00\x00\x00", "stream id not defined"),
        ("unknown_stream_255", header(255, 1) + b"\x00\x00\x00", "stream id not defined"),
        ("zero_frames", header(0, 0) + b"\x01\x02\x03", "frame count is zero"),
        ("payload_not_multiple_of_frames", header(0, 2) + bytes(7), "payload not a whole number of frames"),
        ("eeg_frame_not_multiple_of_width", header(0, 1) + bytes(4), "frame not a whole number of 3-byte values"),
        ("imu_frame_not_multiple_of_width", header(3, 1) + bytes(3), "frame not a whole number of 2-byte values"),
        ("temp_frame_not_multiple_of_width", header(4, 1) + bytes(6), "frame not a whole number of 4-byte values"),
        ("spectral_frame_not_multiple_of_width", header(7, 2) + bytes(6), "frame not a whole number of 2-byte values"),
    ]


# ---------------------------------------------------------------- Swift output

def swift_double(x):
    return repr(float(x))


def swift_ints(values):
    return "[" + ", ".join(str(v) for v in values) + "]"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--protocol", required=True, help="path to the kit's pc_app/argus/protocol.py")
    ap.add_argument("--out", required=True, help="Swift file to write")
    args = ap.parse_args()
    p = load_protocol(args.protocol)

    out = []
    w = out.append
    w("// GENERATED by Tools/make_reference_fixtures.py from the Argusis kit's protocol.py.")
    w("// Do not edit by hand; regenerate instead (see TEST_REPORT.md).")
    w("")
    w("enum ReferenceFixtures {")

    # Valid packets: the reference must decode each to exactly what was packed.
    w("    /// Packets the reference decoder accepts, with the values they were built from.")
    w("    static let validPackets: [PacketFixture] = [")
    for name, stream, rows, width, signed, hdr in valid_cases():
        data = build_packet(stream, rows, width, signed, **hdr)
        pkt = p.decode_packet(data)
        flat = [v for row in rows for v in row]
        if pkt is None or pkt.values != flat or pkt.channels != len(rows[0]) or pkt.frames != len(rows):
            raise SystemExit("reference decoder disagrees with fixture %s" % name)
        w('        PacketFixture(name: "%s", hex: "%s", stream: %d, flags: %d, seq: %d, tUs: %d, periodUs: %d,'
          % (name, data.hex(), pkt.stream, pkt.flags, pkt.seq, pkt.t_us, pkt.period_us))
        w("                      frames: %d, channels: %d, values: %s)," % (pkt.frames, pkt.channels, swift_ints(pkt.values)))
    w("    ]")
    w("")

    # Invalid packets: the reference must reject each.
    w("    /// Packets the reference decoder rejects.")
    w("    static let invalidPackets: [InvalidPacketFixture] = [")
    for name, data, reason in invalid_cases():
        if p.decode_packet(data) is not None:
            raise SystemExit("reference decoder accepts invalid fixture %s" % name)
        w('        InvalidPacketFixture(name: "%s", hex: "%s", reason: "%s"),' % (name, data.hex(), reason))
    w("    ]")
    w("")

    # EEG code -> microvolts at every gain either amplifier supports.
    gains = sorted(set(p.CH1_GAIN_CODES) | set(p.CH2_GAIN_CODES))
    codes = [0, 1, -1, 12_345, -54_321, 0x1FFFFF, -0x200000, INT24_MAX, INT24_MIN]
    w("    /// EEG ADC code to microvolts, `eeg_code_to_uv`; `lsb` is one code at that gain.")
    w("    static let eegConversions: [EEGConversionFixture] = [")
    for g in gains:
        lsb = p.eeg_code_to_uv(1, g)
        for c in codes:
            w("        EEGConversionFixture(code: %d, gain: %d, microvolts: %s, lsb: %s),"
              % (c, g, swift_double(p.eeg_code_to_uv(c, g)), swift_double(lsb)))
    w("    ]")
    w("")

    # Montages: wire bytes -> gains and microvolts per code, for every preset plus gain extremes.
    montages = [(x.key, x.montage) for x in p.PRESETS]
    montages.append(("two_channel_gain_12_and_2",
                     p.with_settings(p.PRESETS[2].montage, ch1_gain=12, ch2_gain=2)))
    montages.append(("one_channel_gain_3_1000hz_no_ppg",
                     p.with_settings(p.PRESETS[1].montage, ch1_gain=3, rate_hz=1000, ppg=False)))
    w("    /// Montage wire bytes with the reference's gains and microvolts per code.")
    w("    static let montages: [MontageFixture] = [")
    for name, m in montages:
        w('        MontageFixture(name: "%s", hex: "%s", gains: %s, uvPerCode: [%s]),'
          % (name, m.encode().hex(), swift_ints(m.gains()),
             ", ".join(swift_double(x) for x in m.uv_per_code())))
    w("    ]")
    w("")

    # TEMP micro-degrees C -> degrees C (nil = source unavailable).
    temps = [33_600_000, 0, 1, -1, -40_000_000, 125_000_000, INT32_MAX, INT32_MIN, INT32_MIN + 1]
    w("    /// TEMP value to degrees C, `decode_temps`; nil means the source is unavailable.")
    w("    static let temperatureConversions: [TemperatureConversionFixture] = [")
    for code, c in zip(temps, p.decode_temps(temps)):
        w("        TemperatureConversionFixture(code: %d, celsius: %s)," % (code, "nil" if c is None else swift_double(c)))
    w("    ]")
    w("")

    # AS7343 AGAIN code -> gain factor.
    w("    /// Spectral AGAIN code to gain factor, `spectral_gain`.")
    w("    static let spectralGains: [(code: Int, gain: Double)] = [")
    for code in range(p.SPECTRAL_GAIN_MAX + 1):
        w("        (%d, %s)," % (code, swift_double(p.spectral_gain(code))))
    w("    ]")
    w("}")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")
    print("wrote %s: %d valid, %d invalid packets" % (args.out, len(valid_cases()), len(invalid_cases())))


if __name__ == "__main__":
    main()
