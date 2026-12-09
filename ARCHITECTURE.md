# Architecture

How the Argusis BLE Manager app is put together: what each part does, how data moves from a patch to a file on the phone, and where to make changes. For what the app does from a user's point of view, see `README.md`. For test status, see `TEST_REPORT.md`.

## The big picture

The app has two parts:

- **The app target (`Argusis BLE Manager/`)** handles everything that touches iOS: Bluetooth, the screens, the Keychain and the file system.
- **The `ArgusisCore` package (`ArgusisCore/`)** is the patch layer's logic: decoding packets, putting them in order, counting what arrived, and the file formats. It has no Bluetooth, UI or file access, so it can be tested on a Mac in seconds (`cd ArgusisCore && swift test`).

The rule of thumb: **if it can be described as "bytes in, bytes or values out", it belongs in `ArgusisCore`.** If it needs CoreBluetooth, SwiftUI, the Keychain or the disk, it belongs in the app.

```
 ┌──────────────── App target (iOS) ─────────────────────────────────────┐
 │                                                                       │
 │  Screens (SwiftUI)        ContentView, PatchesView, RecordView,       │
 │                           ConfigurePatchView, BufferView, …           │
 │        │ observe                                                      │
 │        ▼                                                              │
 │  BLEManager ──────► PeripheralSession (one per connected patch)       │
 │   scan, pair,           GATT: discover, subscribe, read, write        │
 │   connect                     │ notifications                         │
 │                               ▼                                       │
 │                        ArgusisRecorder (one per patch)                │
 │                          commands, recording flow, live stats         │
 │                               │ raw bytes          │ sealed segments  │
 │                               ▼                    ▼                  │
 │                  ┌─────── ArgusisCore ───┐    LocalStorage            │
 │                  │ PatchPipeline         │     SegmentStore (files)   │
 │                  │  decode → count →     │     KeychainKeyStore (key) │
 │                  │  reorder → seal       │                            │
 │                  └───────────────────────┘                            │
 └───────────────────────────────────────────────────────────────────────┘
```

### How this maps to the blueprint

| Blueprint component | Where it lives |
|---|---|
| C-01 BLE Manager (pair, stream, decode) | `BLEManager.swift`, `ArgusisRecorder.swift`, and the decoding, ordering and counting in `ArgusisCore` |
| C-02 Local Buffer (encrypted until upload) | `SegmentCodec.swift` (format and encryption) in `ArgusisCore`; `LocalStorage.swift` (files and key) in the app |
| C-03 Sync Client | Not built yet |
| C-04 App UI | The SwiftUI views in the app target |

Functions F1.1 (decode), F1.2 (timestamp, order) and F1.3 (encrypt and buffer) run in that order inside `PatchPipeline`, apart from timestamping, which the recorder does for the live display.

## The app target

### Who owns what

`ContentView` (the home screen) creates the two long-lived objects, so connections and recordings survive navigating between screens:

- **`BLEManager`**: the phone's Bluetooth central. It scans, runs **Pair** (connect one patch per configured name), and keeps one `PeripheralSession` per patch.
- **`RecordingManager`**: keeps one `ArgusisRecorder` per connected patch.

When a patch's Argusis service is discovered, `BLEManager` calls `onArgusisServiceReady`. `ContentView` uses that to create the patch's recorder and start battery monitoring.

### Files

| File | What it does |
|---|---|
| `MyApp.swift` | App entry point |
| `ContentView.swift` | Home screen, navigation routes, connected-patch icons with battery, and the wiring between `BLEManager` and `RecordingManager` |
| `BLEManager.swift` | `BLEManager` (scan, Pair, connect, disconnect) and `PeripheralSession` (one connection: GATT discovery, subscriptions, reads and writes, optional debug log) |
| `ArgusisRecorder.swift` | `ArgusisRecorder`: battery monitoring, the Start/Stop flow, Control commands (`SET_TIME`, `GET_MONTAGE`, `START`/`STOP`, `SET_MONTAGE`…), feeding the pipeline, live stats and plots, sleep epochs, and the loss check. Also `RecordingManager` |
| `LocalStorage.swift` | Settings keys (`StorageSettings`), the Keychain key (`KeychainKeyStore`), segment, report and capture files (`SegmentStore`), and the Buffer screen's file inspection (`SegmentInspector`) |
| `PatchesView.swift` | Connect a Patch: Pair, the patch-count slider, and the advanced device lists |
| `PatchSettingsView.swift` | Patch names (`PatchNames`) and the Debugging toggles |
| `RecordView.swift` | The Record screen: per-patch status, battery and charging, stream cards, live charts, and storage and loss-check status |
| `ConfigurePatchView.swift` | The montage editor |
| `DeviceView.swift` | The Advanced page: raw GATT services, characteristics and the received-data log |
| `BufferView.swift` | The debug Buffer screen: loss reports and segment files |
| `EpochViews.swift`, `SleepEpochs.swift` | 30-second sleep epochs and the placeholder classifier |

## `ArgusisCore`

Everything here is a value type (`struct` or `enum`) with no global state, which keeps it predictable and easy to test.

| File | What it does |
|---|---|
| `ArgusisProtocol.swift` | The patch protocol: UUIDs, commands, packet decoding (`Argusis.decodePacket`), unit conversion, the montage model and presets. A Swift port of the kit's `protocol.py` |
| `PatchPipeline.swift` | The data path for one patch and one recording: validate and decode → count → reorder → tag with the patch ID → seal into segments |
| `PacketReorderer.swift` | Puts one stream's packets back in sequence order, with a 4-packet window |
| `LossLedger.swift` | Records what reached the app and checks saved data against it (`LossReport`) |
| `SegmentCodec.swift` | The segment file format, plain or AES-256-GCM, plus SHA-256 checksums |
| `RawCaptureFormat.swift` | The raw capture file format (check 7) |
| `PacketEncoder.swift` | Builds packets: the reverse of decoding |
| `SimulatedPatch.swift` | A software patch that streams known samples, with injectable faults (check 6) |

Everything the app uses from the package is `public`. If you add something the app needs to call, mark it `public`, and give structs a `public init`. The package uses Swift 6's stricter concurrency checks, so shared types are also `Sendable`.

## How data flows

### From connection to battery monitoring

1. **Pair** scans for up to 10 seconds and connects one patch per configured name, strongest signal first.
2. When the Argusis Data and Control characteristics are discovered, the recorder starts **battery monitoring**:
   - it subscribes to Control and Data
   - it notes which streams the patch turns on by default (`GET_STREAMS`)
   - it sends `STOP` for everything except BATTERY
3. From then on, only battery frames arrive until a recording starts. They update the home screen and Record screen.

### A recording

**Start** (`runStart` in the recorder):
1. Reads the Debugging settings and prepares storage: the cipher (Keychain key, or plain in test mode), the session name (`yyyyMMdd-HHmmss`), and a new `PatchPipeline`.
2. `SET_TIME` (clock sync), then `GET_MONTAGE` (gains and labels for the display).
3. `START` with the default streams, then `GET_STREAMS` for the nominal rates.

**While streaming**, each Data notification goes through:

```
notification bytes
   │   (raw capture, if on: appended exactly as received)
   ▼
PatchPipeline.receive
   ├─ decode + validate ── invalid ──► counted as malformed, dropped
   ├─ battery frame ─────────────────► shown only (not counted or stored)
   ├─ LossLedger.recordReceived        (independent count of what arrived)
   ├─ PacketReorderer                  (per stream; early packets wait, duplicates
   │                                    and late packets are dropped and counted)
   └─ in-order packets
        ├─► returned to the recorder ──► live stats, charts, epochs
        └─► pending ──► every 256 packets: sealed into a segment
                                     └─► recorder writes it via SegmentStore
```

**Stop** (or a disconnect):
1. `STOP` for everything except BATTERY, which returns the patch to battery-only monitoring.
2. `pipeline.finish()` releases what the reorder windows still hold and seals the last segment.
3. The raw capture buffer is written out, if raw capture is on.
4. If the loss check is on, a background task reads this recording's segments back, compares them with the ledger, shows the result, and writes `<session>-loss.json`.

### Files on the phone

All files are in the app's private `Application Support/Segments/<patch UUID>/` folder, and nothing is uploaded yet.

| File | Contents |
|---|---|
| `<session>-0001.seg`, `-0002.seg`, … | Segments: a header (`ARGS`, version, format), then packets. Plain in test mode, otherwise AES-256-GCM |
| `<session>-0001.seg.sha256` | The segment's SHA-256, for the upload check |
| `<session>-loss.json` | The loss check report, if the loss check was on |
| `<session>-raw.bin` | The raw capture, if raw capture was on |

**The encryption key** is created on first use and kept in the Keychain. It's available after the phone's first unlock, so recording works while locked, and it never leaves the device. Deleting the app deletes the key, so encrypted segments from before a reinstall can't be read.

**To look at the files:** turn on the Buffer screen in Debugging, or use Xcode's Devices window › Download Container.

## Threads

- **CoreBluetooth calls the app on the main thread** (`CBCentralManager(queue: nil)`). The delegate methods hop in with `MainActor.assumeIsolated`.
- **All app classes are `@MainActor`.** That includes `BLEManager`, `PeripheralSession`, `ArgusisRecorder` and the views, so there are no locks.
- **`ArgusisCore` types are plain values,** owned by the recorder on the main thread.
- **The one background job is the loss check's read-back,** which runs in `Task.detached` and passes the result back to the main thread.
- **The Record screen updates 4 times a second,** and only while it's visible and the app is in the foreground. Decoding, storage and epochs carry on regardless.

## Settings

All settings are stored in `UserDefaults` (`@AppStorage` in views). The Debugging settings marked "at Start" are read when a recording starts, so changing them mid-recording affects only the next one.

| Key | Set in | Effect |
|---|---|---|
| `patchNames`, `patchCount` | Connect a Patch › Settings, and the slider | Which devices count as patches, and how many Pair connects |
| `logReceivedData` | Debugging | Log every notification on the Advanced page (costly while recording) |
| `plainTestStorage` | Debugging (at Start) | Test mode: store segments unencrypted |
| `showBufferScreen` | Debugging | Show the Buffer link on the home screen |
| `lossCheckAfterRecording` | Debugging (at Start) | Run the loss check when a recording stops |
| `rawCapture` | Debugging (at Start) | Keep a raw capture of every notification |

## Testing

| Where | What | How to run |
|---|---|---|
| `ArgusisCore/Tests` | 59 automated tests: decoding against the kit's reference, conversions, invalid packets, the reorder window, segment format and encryption, the loss check, and the simulator | `cd ArgusisCore && swift test` (about 3 s) |
| `Tools/make_reference_fixtures.py` | Regenerates the expected values from the kit's `protocol.py` | See `TEST_REPORT.md` |
| `Tools/compare_capture.py` | Compares a raw capture from the phone with its saved segments (check 7) | See `TEST_REPORT.md` |
| On the phone | Locked-phone streaming, Local Buffer, loss check runs | Procedures in `TEST_REPORT.md` |

The app target has no tests of its own. Hosted unit tests failed to install on our iPhone, which is why the testable logic lives in `ArgusisCore`.



## TODO

- **Sync Client (C-03)** and upload: segments stay on the phone.
- **Bluetooth state restoration:** recording survives a locked phone, but not iOS ending the app.
- **Reconnecting mid-recording (VT-13):** a disconnect ends the recording.
- **Clinic app, multi-patch recording (four patches), expert app:** later prototypes in the blueprint.
- **Merge with UI**
