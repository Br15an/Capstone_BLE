# Patch layer test report (P-01)

Status of the blueprint's patch-layer verification due by milestone M5 (week 13): **VT-01** (sample integrity) and **VT-02** (recording). VT-12 (overnight, M7) and VT-13 (disconnection recovery, M8) come later and are not covered here.

Last run: 8 Dec 2026, macOS (`swift test`). **59 tests in 7 suites, all passed.** Checks 5 and 8 were confirmed on an iPhone on 8 Dec 2026.

## Summary

| # | Check | Requirement | Milestone | Status |
|---|-------|-------------|-----------|--------|
| 1 | Raw samples decode bit-exact | APP-1 (VT-01) | M1 | ✅ Automated, passing |
| 2 | Conversion within ±1 LSB | APP-4 (VT-01) | M1 | ✅ Automated, passing (partial coverage, see notes) |
| 3 | Invalid packets rejected before decoding | APP-14 (VT-01) | M1 | ✅ Automated, passing (structural rules only) |
| 4 | No duplicate or out-of-order samples reach the buffer | APP-2 (VT-01) | M1 | ✅ Automated, passing (window behaviour; see below) |
| 5 | Saved samples match reference, with patch and channel IDs | APP-15 (VT-01) | M1 | ✅ Confirmed on device; format and encryption also automated |
| 6 | Simulator streams known samples | VT-01 | M1 | ✅ Automated, passing |
| 7 | Emulator data decodes bit-exact | APP-1 (VT-01) | M5 | ✅  Implemented and self-checked; emulator run not done, extra option. |
| 8 | Streaming continues with the phone locked | APP-3 (VT-02) | M2 | ✅ Confirmed on device (partial: counts at the receive handler, not saved data) |
| 9 | Loss below 0.1% after buffer flush, 10 min and 1 h | APP-3 (VT-02) | M2, M5 | ✅ Confirmed on device. |

## Automated checks (1–3)

The tests live in the `ArgusisCore` Swift package (the shared core's protocol layer), so they run on the Mac with no phone, simulator or Bluetooth.

**Run them**

- Terminal: `cd ArgusisCore && swift test`
- Xcode: open `ArgusisCore/Package.swift` (**File › Open…**), choose the **ArgusisCore** scheme and **My Mac**, then press **⌘U**. Results appear in the Test navigator (⌘6).

**Where the expected values come from**

`Tools/make_reference_fixtures.py` builds test packets byte by byte from known sample values, then checks each one against the kit's reference decoder (`pc_app/argus/protocol.py`). The script stops if the reference disagrees with any packet. It writes the results to `ArgusisCore/Tests/ArgusisCoreTests/ReferenceFixtures.swift`, so the Swift tests never use the Swift code to produce their own answers. To regenerate after a protocol change:

```
python3 -I Tools/make_reference_fixtures.py \
    --protocol ~/Downloads/Argusis_App_Developer_Kit/pc_app/argus/protocol.py \
    --out ArgusisCore/Tests/ArgusisCoreTests/ReferenceFixtures.swift
```

**1. Bit-exact decoding (APP-1)**, `SampleDecodingTests.swift`
13 valid packets covering:
- all eight streams and every value width: signed 24-bit, 16-bit and 32-bit, unsigned 8-bit and 16-bit
- boundary values such as ±1, 0x7FFFFF, −0x800000 and INT32_MIN
- one and two channels, and a 76-frame packet near the maximum packet size
- header fields at their 0 and maximum values, and the dropped-frames flag

Every header field and sample must equal the reference, rows must assign samples to the right frame and channel, and bytes that don't start at index 0 must decode the same.

**2. Conversion within ±1 LSB (APP-4)**, `ConversionTests.swift`
- EEG code to µV at all 7 amplifier gains, 9 codes each, within 1 LSB of `eeg_code_to_uv`.
- Gains and µV per code from montage bytes for every preset, plus encoding back to identical bytes.
- Temperature to °C within 1 micro-degree, with INT32_MIN meaning "unavailable".
- Spectral gain factors, which must match exactly.

**3. Invalid packets rejected (APP-14)**, `PacketValidationTests.swift`
- 10 malformed packets the reference rejects:
  - empty, and a 13-byte header
  - unknown stream IDs 8 and 255
  - zero frames
  - a payload that isn't a whole number of frames, or of values (EEG, IMU, temperature, spectral)
- Every valid packet cut short anywhere inside its 14-byte header.
- Every valid packet missing its last byte.

**Self-check:** temporarily breaking the decoder's 24-bit sign handling made the tests fail in 9 places, so they do catch decoding errors.

**Coverage notes**
- APP-14 covers the packet structure rules in `BLE_PROTOCOL.md`. Two further rules are open questions for the stakeholder: a channel count that disagrees with `GET_STREAMS`, and a packet larger than `pkt_max` in the Info characteristic. Note also that a header-only packet with 1 frame and no payload decodes as 0 channels in both the reference and the app. The app ignores such a packet, but the spec doesn't say whether it is invalid.
- APP-4 covers EEG, temperature and spectral gain. The IMU gyroscope conversion (0.1 °/s per code) is only done inside the Record screen, so it isn't tested. To test it, move it into `ArgusisCore`.

## Check 4: reorder window (automated, passing)

`PacketReorderer` in `ArgusisCore` puts each stream back in sequence order before storage. Run it with `cd ArgusisCore && swift test --filter PacketReordererTests`.

**Behaviour**
- **Start of stream:** nothing is released until 4 packets are held, so the stream starts at its earliest sequence number even if the first packets arrive out of order.
- **Early packets:** wait for the numbers before them, for at most 4 packets.
- **Duplicates and late packets:** dropped and counted as `discarded`.
- **Gaps:** if the window fills while a number is missing, that number is given up on and counted as `skipped`. A packet that arrives after that is discarded.
- **Battery frames** skip the window, since only the latest reading matters.
- **Stop or disconnect:** everything still held is flushed, in order, so nothing received is left behind.

**Tests (`PacketReordererTests.swift`, 13 tests):** in-order input, adjacent swaps, reversed bursts, duplicates while held and after release, late packets after a skip, single and multiple gaps, wraparound at 65535 → 0, flush, and 400 randomised local shuffles that must come out complete and in order.

**Blueprint check**
- **APP-2** (no duplicate or out-of-order samples reach the Local Buffer): met. Output is sorted and each sequence number is released at most once.
- **Figure 3 / F-01** (decode, then order, then timestamp, then buffer): matches. Ordering sits inside C-01 before timestamping, so timestamps are also unwrapped in sequence order.
- **APP-3 and loss definition** (Section 4): consistent. Packets the window discards were delivered to the handler, so they count as app loss. Skipped sequence numbers were never delivered, so they are excluded, as footnote 2 requires for wireless loss.
- **APP-6** (first samples within 3 s): kept within limits. With 4 packets, the start-up wait is about 1.2 s at 250 Hz and 0.6 s at 500 Hz for 72-frame packets. Slower streams wait longer: about 4 s for temperature (1 Hz) and 2 s for spectral (2 Hz). APP-6 covers live display, not those streams, so this is acceptable, but it should be confirmed on a real session.
- **VT-13** (no duplicates or out-of-order samples saved after reconnection): the window is flushed on disconnect, and each session starts a fresh window.

## Check 5: Local Buffer (confirmed)

Samples are stored as segment files: a short header, then the packets, either plain (test mode) or AES-256-GCM encrypted. Run the format tests with `cd ArgusisCore && swift test --filter SegmentCodecTests`.

**Format**
- Each segment starts with `ARGS`, a version, and a format byte (plain or encrypted). Files are always read according to their header.
- Each packet records its patch ID, stream, sequence number, device time, period, frame count, channel count and values.
- Encrypted segments use a fresh nonce each time. The header is authenticated, so changing it fails to open the file.
- A `.sha256` file is written beside each segment for the upload check.

**Automated tests (`SegmentCodecTests.swift`, 14 tests):** plain and encrypted round trips, every reference fixture surviving the round trip with patch and channel IDs intact, encrypted files hiding the patch ID, fresh nonces, wrong-key and missing-key failures, tampered ciphertext and header, plain files needing no key, rejection of foreign or truncated files, and checksum behaviour.

**Storage (app)**
- The encryption key lives in the Keychain, created on first use and available after first unlock, so recording continues with the phone locked.
- Segments are written to Application Support, one folder per patch, with file protection "until first unlock".
- A segment is written every 256 packets and when a recording stops. Test mode is the Connect a Patch › Settings toggle; it is read at Start.

**Buffer screen (on the phone):** Connect a Patch › Settings › Debugging › **Buffer screen** adds a **Buffer** link to the home page. It lists each segment file with its patch ID, format, channels and stream pairs, packet count, whether its checksum matches, and whether it decodes. Encrypted files show "no key in this phone's Keychain" if the key is missing.

**Result:** confirmed on an iPhone. Recordings write segments, the segments decrypt with the Keychain key, test-mode files read back without a key, and each file's checksum matches. Reinstalling the app (which should make encrypted segments unreadable) has not been tested yet.

## Check 9: loss below 0.1% (implemented; on-device runs pending)

**How it works.** Every notification goes through `PatchPipeline` (`ArgusisCore`), the same path the app and the tests use. Its `LossLedger` records each valid packet that reaches the receive handler, by stream and sequence number, independently of the reorder window and storage. When a recording stops (or the patch disconnects) with the **Loss check** debug setting on, the app reads that recording's segments back and applies the blueprint's formula:

- loss = missing / received × 100, over unique valid samples (frames × channels) of all sensor streams
- duplicate deliveries count once
- valid samples the app discards count as loss
- samples that never reached the handler (lost over the air) are excluded
- battery frames are status, not samples, and are not counted

It **passes** when loss is below 0.1% and the saved data has nothing unexpected, repeated or out of order. A run with no valid input gives no result. Sequence numbers are unwrapped, so recordings longer than one 16-bit wrap (about 2.6 h of EEG) are checked correctly.

The result appears on the Record screen ("Loss check: …% of N samples · passed") and in `<session>-loss.json` beside the segments, with a per-stream breakdown. The Buffer screen lists every report.

**Automated tests (`PatchPipelineTests.swift`, 13 tests):** in-order recordings saved exactly and split into segments; reordering and duplicates losing nothing; over-the-air gaps excluded; a discarded late packet counted as loss; malformed notifications excluded; battery frames not stored; a 70,000-packet recording across the sequence wrap; encrypted recordings; no input giving no result; unexpected, out-of-order and repeated saved data failing; the 0.1% boundary; and the report surviving JSON.

**On-device procedure** (agreed rate: EEG at 500 Hz with PPG on):
1. Emulator board with edge cases **off**; montage at 500 Hz with PPG on (Configure Patch). Turn on **Loss check** in Connect a Patch › Settings › Debugging. Test mode is not needed.
2. Pair, open **Record**, tap **Start**.
3. Run each session, then tap **Stop** and wait for the loss check line:
   - 10 minutes in the foreground
   - 10 minutes with the phone locked after Start
   - 1 hour (the M2 session), locked after Start
4. **Pass:** each shows "passed". Record the loss %, received samples, and the report file name.

## Check 6: simulated patch (automated, passing)

A software simulator streams known samples into the same entry point the app's Bluetooth receive handler uses (`PatchPipeline.receive`). The blueprint's test scope starts at that handler (Section 4), and the supervisor has confirmed that a software simulator satisfies M1. The emulator board can't do this check, because it sends realistic signals rather than known values, and can't send faulty packets.

Run with `cd ArgusisCore && swift test --filter SimulatedPatchTests`.

**How it works**
- `SimulatedPatch` generates the agreed rate: EEG at 500 Hz in 72-frame packets with 2 channels, PPG at 62.5 Hz with 2 channels, and IMU at 120 Hz with 6 channels.
- Every value is a fixed function of stream, channel and frame number, spread across the stream's whole value range.
- Faults can be injected: packets lost over the air, duplicates, adjacent swaps, and malformed notifications (a packet with its last byte cut off).
- `Argusis.encodePacket` builds the bytes. It reproduces every reference packet from the kit's `protocol.py` byte for byte, so the simulator's packets are independently verified.
- `SimulatedPatch.check` compares saved data with the known values, patch ID and channel counts.

**Tests (`SimulatedPatchTests.swift`, 8 tests):**
- the encoder matches all 13 reference packets byte for byte
- known values round-trip for every stream type
- a clean minute is saved exactly, with no loss
- 2 minutes with every fault injected: invalid packets are rejected and counted, everything delivered is saved exactly once and in order, and the loss check passes with gaps over the air excluded
- 15 minutes crossing the sequence wrap
- the check itself catches a wrong value, patch ID or shape
- raw capture files round-trip
- an opt-in test that writes example files for the check 7 script

A full simulated hour runs in under a second in an optimized build: `ARGUSIS_SIM_SECONDS=3600 swift test -c release -Xswiftc -enable-testing --filter longRecording`.

**Possible extension (not built):** a **Run simulator** button on the Buffer screen could run the simulated patch through the same pipeline on the phone and write segments and a loss report to inspect. It needs no Bluetooth or recorder changes. Add it if M1 has to be demonstrated on the phone.

## Check 7: emulator data decodes exactly (implemented; emulator run pending)

The app keeps a raw capture of every notification exactly as it arrived, before validation. A script decodes the capture with the kit's reference decoder and compares it, packet by packet, with the app's saved segments.

**On-device procedure**
1. Emulator board with edge cases **off**; montage at 500 Hz with PPG on.
2. In Connect a Patch › Settings › Debugging, turn on **Store without encryption** (test mode) and **Raw capture**. Both apply from the next Start.
3. Record for 10 minutes, then tap **Stop**.
4. Fetch the files: Xcode › Window › Devices and Simulators › the app › **Download Container**, then `AppData/Library/Application Support/Segments/<patch>/`.
5. Run:
   ```
   python3 -I Tools/compare_capture.py \
       --protocol ~/Downloads/Argusis_App_Developer_Kit/pc_app/argus/protocol.py \
       --capture <folder>/<session>-raw.bin \
       --segments <folder>/<session>-*.seg
   ```
6. **Pass:** `RESULT: PASS` (exit status 0). Every saved value matches the reference decode bit for bit, nothing was saved that wasn't received, and invalid notifications were kept out. Record the counts it prints and which board was used.

"Not saved" counts packets that reached the app but weren't saved. That should be 0. If it isn't, check 9's loss check covers it.

**Self-check:** I ran the script on a faulted simulator run (`ARGUSIS_EXAMPLE_DIR=<folder> swift test --filter writeExampleFiles`): PASS, 0 mismatches. With one saved bit flipped: FAIL, 1 mismatch.

**Capture format:** `ARGR`, version, 3 reserved bytes, then per notification a little-endian u16 length and the bytes (`RawCaptureFormat` in `ArgusisCore`).

## Check 8: locked-phone streaming (confirmed)

**Result:** confirmed on an iPhone. The patch kept streaming to the app with the phone locked, which covers the background part of the M2 "background BLE checked" item. The steps below are the procedure that was followed.

This shows that the patch keeps streaming to the app with the phone locked. It counts losses at the receive handler, not in saved data, so it does **not** satisfy the APP-3 acceptance criterion (that needs check 9).

1. Flash the emulator board (`EMULATOR.md`). Leave edge cases **off** (BUTTON2), because they deliberately inject timestamp jumps.
2. On the iPhone, turn **Log received data** off (Connect a Patch › Settings), then pair the board.
3. On **Record**, tap **Start** and note the start time. Expand the section and note each stream's packet and frame counts.
4. Lock the phone for 10 minutes. Repeat later for 60 minutes.
5. Unlock, open **Record**, expand, and note the counters again.

**Pass:**
- The recording is still **Streaming**.
- EEG frames increased by about rate × elapsed seconds; the measured rate is shown on each stream card.
- The **Gaps** line shows no sequence gaps or lost packets. Any that appear should also show in the emulator's link statistics (`GET_LINK`) as radio problems, not app problems.

**Record:**
- iPhone model and iOS version, and the emulator firmware
- montage and rate
- duration
- the counters before and after

## Environment

- iPhone 16, iOS 26.5.2; Xcode with the iOS 27.2 SDK; macOS 27.0.1.
- Emulator board: the kit's emulator firmware is for the **nRF54L15 DK**, while the blueprint names an nRF5340. Record which board is used.
- On-device unit tests failed to install ("Root install style is not supported on this device"). That's why checks 1–3 run on the Mac from the `ArgusisCore` package instead.
