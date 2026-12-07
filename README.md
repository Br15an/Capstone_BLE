# Argusis BLE Manager

An iPhone prototype app for the Argusis V1 patch. It finds nearby Bluetooth devices, connects to patches, shows their data and records it. Records are grouped into 30-second sleep epochs with a placeholder stage label.

This is a test and prototype app. The sleep stages are a placeholder, not a validated method.

## Requirements

- Xcode with the iOS 27 SDK (the project targets iOS 26.0 and later).
- A physical iPhone. The iOS Simulator has no Bluetooth, so the app cannot scan or connect there.
- An Apple ID added in Xcode for code signing. A free account is enough. Apps signed with a free account expire after 7 days and must be run from Xcode again.
- An Argusis patch, or an nRF54L15 DK running the emulator (see the protocol kit's `EMULATOR.md`).

## Running it

1. Open the project in Xcode.
2. Select the **MyApp** target, open **Signing & Capabilities**, and choose your team. Change the bundle identifier if Xcode asks you to.
3. Connect your iPhone, select it as the run destination, and press **⌘R**.
4. The first time, trust your developer certificate on the phone under **Settings → General → VPN & Device Management**.
5. Allow Bluetooth when the app asks.

Only one central can connect to a patch at a time. Close the PC app or any other phone before connecting.

## Using the app

### Home

The home page shows the app title and two buttons, **Patches** and **Record**. Below them is a row of icons, one per connected device. Patches get a bandage icon, and other devices get a radio-waves icon.

### Patches

- **Scan** starts and stops Bluetooth scanning. Devices appear sorted by signal strength.
- Devices whose name matches a patch name are listed under **Patches**. Everything else is listed under **Other Devices in Range**. The **Named devices only** toggle affects only the second list.
- **Settings** (gear icon) edits the patch names. The default is `Argusis`. You can have up to four names, and matching ignores case and extra spaces.
- Each device has two buttons:
  - **Connect** / **Disconnect** connects to the device and discovers its services, without subscribing to any data.
  - **Advanced** opens the device's detail page.
- A connection that doesn't succeed within 10 seconds is abandoned, and an alert reads "Unable to connect to [name]".
- Several devices can be connected at once. Navigating between pages does not disconnect anything.

### Advanced (device page)

Lists the device's services and characteristics. You can subscribe or unsubscribe where a characteristic supports it, read values where it supports reads, and see a log of received data as hex and, where it decodes, UTF-8 text.

### Record

Each connected patch gets its own section. Tap **Start** to:

1. Subscribe to the Control characteristic.
2. Send `SET_TIME` to match the device clock to the phone's clock.
3. Read the montage (`GET_MONTAGE`) and the stream list (`GET_STREAMS`).
4. Subscribe to the Data characteristic, which starts the sensors.

**Stop** unsubscribes from Data. The section shows:

- **Status** and the Start/Stop button.
- **Battery** on its own line, as a percentage with a battery icon, or **Battery NA** if the patch reports the level as unknown.
- **Started** time and elapsed duration.
- **Expand** reveals the details: the montage, per-stream cards with decoded values, gap counters, and live charts for EEG, PPG and the accelerometer.
- **Recent Epochs**: the five newest 30-second epochs, each with a stage (Awake, Light, Core or Deep). **View All** lists every epoch with per-stage totals and the features behind each stage.

Recordings exist only while the app is running. Nothing is saved to disk.

## How the sleep stages work (placeholder)

Each epoch lasts 30 seconds of phone time.

- **Head motion** (accelerometer): if the acceleration magnitude varies by more than 20 mg, the epoch is **Awake**.
- **EEG channel 1**: amplitude is measured over 1-second windows, so slow drift does not count. A rough dominant frequency comes from the mean absolute sample-to-sample change.
  - Above 13 Hz: **Awake**
  - Below 4 Hz and above 25 µV RMS: **Deep**
  - Below 8 Hz: **Core**
  - Otherwise: **Light**
- With no EEG in the epoch, the stage comes from motion alone.

The thresholds are hand-picked. Expect many false "Awake" results on real data, because mains pickup and muscle activity look like fast EEG.

## Project layout

| File | Purpose |
|------|---------|
| `MyApp.swift` | App entry point |
| `ContentView.swift` | Home page, navigation routes, connected-device icons, connection-failure alert |
| `BLEManager.swift` | Scanning, connecting, one `PeripheralSession` per device, GATT reads, writes and subscriptions |
| `PatchesView.swift` | Scan results, Connect/Disconnect and Advanced buttons |
| `PatchSettingsView.swift` | Patch-name storage (`PatchNames`), matching and the settings editor |
| `DeviceView.swift` | The Advanced page |
| `ArgusProtocol.swift` | Port of the protocol kit's `protocol.py`: packets, commands, status, link, charger, montage and presets |
| `ArgusRecorder.swift` | Recording flow (Start/Stop), packet decoding, gap detection, plot data, per-device `RecordingManager` |
| `RecordView.swift` | The Record screen |
| `EpochViews.swift` | Start-time line, Recent Epochs table and the View All page |
| `SleepEpochs.swift` | 30-second epoch accumulator and the placeholder classifier |
| `Info.plist` | Bluetooth usage description |

## Protocol notes

The app follows the Argusis BLE protocol (firmware 1.0.0, protocol version 1). The reference documents are `BLE_PROTOCOL.md`, `README.md` and `EMULATOR.md` in the protocol kit. Points that often trip people up:

- Negotiate a 247-byte MTU before subscribing to Data. The default 23-byte MTU drops larger frames. iOS negotiates the MTU itself.
- Channel counts come from each packet's length, not from fixed values.
- EEG values convert to microvolts with `code × 1.11 / 2²¹ / gain`, using the gain from the montage.
- Timestamps are 32-bit microseconds and wrap about every 71 minutes. The app extends them per stream.
- Gaps show up as sequence-number jumps, the dropped-frames flag, or timestamp jumps. The app counts them and does not join data across them.
- The montage is stored on the device and survives reboots. Streams and most other settings reset on every connection.

## Known limitations

- Recording stops when the app leaves the foreground or the phone locks. Overnight use is not yet supported.
- Recordings are not saved, and the app has no export. Closing the app loses them.
- The sleep stages are a placeholder.
- The app cannot change the montage. If a patch reports PPG off, there is no PPG data to show.
- EEG and PPG charts remove the mean of a 5-second window. This is a rough baseline correction, not a proper filter.
- The battery level only appears on patches that report it. The V1 hardware reports it as unknown, so most of the time the app shows "Battery NA".
- The app only uses the Argus Data and Control characteristics. Firmware update (SMP) is not implemented.

## Planned work

See `FEATURE_IDEAS.md` for the list of suggested features and their priorities.
