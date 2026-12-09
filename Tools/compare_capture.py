#!/usr/bin/env python3
"""Check 7 (M5): compare the app's saved segments with an independent decode of the raw capture.

The raw capture (`<session>-raw.bin`) holds every notification exactly as it reached the app.
This script decodes each one with the Argusis kit's reference decoder (pc_app/argus/protocol.py),
reads the app's segments for the same recording, and compares them packet by packet.

Record with test mode on, so the segments are plain:

    python3 -I Tools/compare_capture.py \\
        --protocol ~/Downloads/Argusis_App_Developer_Kit/pc_app/argus/protocol.py \\
        --capture <folder>/<session>-raw.bin \\
        --segments <folder>/<session>-*.seg

Exit status 0 means every saved value matches the reference decode bit for bit, nothing was saved
that wasn't received, and every invalid notification was kept out of the segments.
"""
import argparse
import importlib.util
import struct
import sys

BATTERY = 6


def load_protocol(path):
    spec = importlib.util.spec_from_file_location("argusis_reference_protocol", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_capture(path):
    """Notifications in the order they arrived. Layout: b'ARGR', version 1, 3 reserved, then
    per notification a little-endian u16 length and the bytes."""
    data = open(path, "rb").read()
    if data[:4] != b"ARGR" or len(data) < 8:
        sys.exit("%s is not a raw capture" % path)
    if data[4] != 1:
        sys.exit("raw capture version %d not supported" % data[4])
    out, offset = [], 8
    while offset < len(data):
        (length,) = struct.unpack_from("<H", data, offset)
        offset += 2
        if offset + length > len(data):
            sys.exit("raw capture is truncated")
        out.append(data[offset:offset + length])
        offset += length
    return out


def read_segment(path):
    """Saved packets in file order. Layout: b'ARGS', version 1, format (0 plain, 1 encrypted),
    2 reserved, then per packet: id length u8 + id, stream u8, seq u16, t_us u32, period_us u32,
    frames u16, channels u8, value count u32, values i32."""
    data = open(path, "rb").read()
    if data[:4] != b"ARGS" or len(data) < 8:
        sys.exit("%s is not a segment" % path)
    if data[4] != 1:
        sys.exit("%s: segment version %d not supported" % (path, data[4]))
    if data[5] != 0:
        sys.exit("%s is encrypted: record with test mode on (Settings > Debugging)" % path)
    packets, offset = [], 8
    while offset < len(data):
        id_len = data[offset]
        patch_id = data[offset + 1:offset + 1 + id_len].decode()
        offset += 1 + id_len
        stream, seq, t_us, period_us, frames, channels, count = struct.unpack_from("<BHIIHBI", data, offset)
        offset += struct.calcsize("<BHIIHBI")
        values = list(struct.unpack_from("<%di" % count, data, offset))
        offset += 4 * count
        packets.append(dict(patch_id=patch_id, stream=stream, seq=seq, t_us=t_us, period_us=period_us,
                            frames=frames, channels=channels, values=values))
    return packets


class Unwrapper:
    """16-bit sequence numbers to a running count, each taken as the one nearest the last."""

    def __init__(self, anchor):
        self.last = anchor

    def __call__(self, seq):
        delta = (seq - self.last) & 0xFFFF
        if delta >= 0x8000:
            delta -= 0x10000
        self.last += delta
        return self.last


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--protocol", required=True, help="path to the kit's pc_app/argus/protocol.py")
    ap.add_argument("--capture", required=True, help="the recording's <session>-raw.bin")
    ap.add_argument("--segments", required=True, nargs="+", help="the recording's <session>-*.seg files")
    args = ap.parse_args()
    p = load_protocol(args.protocol)

    # Reference decode of everything that reached the app.
    captured, invalid, duplicates, battery = {}, 0, 0, 0
    anchors, unwrap_capture = {}, {}
    for raw in read_capture(args.capture):
        pkt = p.decode_packet(raw)
        if pkt is None:
            invalid += 1
            continue
        if pkt.stream == BATTERY:
            battery += 1
            continue
        if pkt.stream not in unwrap_capture:
            anchors[pkt.stream] = pkt.seq
            unwrap_capture[pkt.stream] = Unwrapper(pkt.seq)
        key = (pkt.stream, unwrap_capture[pkt.stream](pkt.seq))
        if key in captured:
            duplicates += 1
            continue
        captured[key] = pkt

    # The app's saved packets, in file order (segment names sort in write order).
    saved = [pkt for path in sorted(args.segments) for pkt in read_segment(path)]
    unwrap_saved = {s: Unwrapper(a) for s, a in anchors.items()}
    compared = mismatched_packets = mismatched_values = unexpected = 0
    saved_keys = set()
    for pkt in saved:
        if pkt["stream"] not in unwrap_saved:
            unexpected += 1
            continue
        key = (pkt["stream"], unwrap_saved[pkt["stream"]](pkt["seq"]))
        saved_keys.add(key)
        ref = captured.get(key)
        if ref is None:
            unexpected += 1
            continue
        compared += 1
        same_shape = (pkt["frames"], pkt["channels"], pkt["t_us"], pkt["period_us"]) == \
                     (ref.frames, ref.channels, ref.t_us, ref.period_us)
        bad = sum(1 for a, b in zip(pkt["values"], ref.values) if a != b) + abs(len(pkt["values"]) - len(ref.values))
        if bad or not same_shape:
            mismatched_packets += 1
            mismatched_values += bad
    not_saved = len(set(captured) - saved_keys)

    print("Raw capture:  %d valid sensor packets, %d invalid, %d duplicate deliveries, %d battery"
          % (len(captured), invalid, duplicates, battery))
    print("Segments:     %d packets in %d files" % (len(saved), len(args.segments)))
    print("Compared:     %d packets" % compared)
    print("Mismatched:   %d packets, %d values" % (mismatched_packets, mismatched_values))
    print("Unexpected:   %d saved packets not in the capture" % unexpected)
    print("Not saved:    %d captured packets (discarded late or lost by the app; see the loss check)" % not_saved)

    ok = compared > 0 and mismatched_packets == 0 and unexpected == 0
    print("RESULT:       %s" % ("PASS: saved data matches the reference decode bit for bit" if ok else "FAIL"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
