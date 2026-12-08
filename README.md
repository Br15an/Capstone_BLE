# Argusis BLE Manager

An iPhone prototype app for the Argusis V1 patch. It finds nearby Bluetooth devices, connects to patches, shows their data, records it (including with the phone locked) and edits the patch's electrode montage. Records are grouped into 30-second sleep epochs with a placeholder stage label.

This is a test and prototype app. The sleep stages are a placeholder, not a validated method.

## Requirements

- Xcode with the iOS 27 SDK (the project targets iOS 26.0 and later).
- A physical iPhone. The iOS Simulator has no Bluetooth, so the app cannot scan or connect there.
- An Apple ID added in Xcode for code signing. A free account is enough. Apps signed with a free account expire after 7 days and must be run from Xcode again.
- An Argusis patch, or an nRF54L15 DK running the emulator (see the protocol kit's `EMULATOR.md`).

## Running it

1. Open the project in Xcode.
2. Select the **Argusis BLE Manager** target, open **Signing & Capabilities**, and choose your team. Change the bundle identifier if Xcode asks you to.
3. Connect your iPhone, select it as the run destination, and press **⌘R**.
4. The first time, trust your developer certificate on the phone under **Settings → General → VPN & Device Management**.
5. Allow Bluetooth when the app asks.

Running from Xcode attaches the debugger, which can freeze the app for 10–20 seconds once, shortly after launch, while it loads symbols. This happens most over wireless debugging. Launching the app from the home screen avoids it.

Only one central can connect to a patch at a time. Close the PC app or any other phone before connecting.

## Using the app

### Home

The home page shows the app title and three buttons, **Patches**, **Record** and **Configure Patch**. Below them is a row of icons, one per connected device. Patches get a large bandage icon, and other devices get a smaller radio-waves icon. Next to a patch's name is its battery level and a small green bolt while it charges, from the latest BATTERY frame of the current connection. Nothing is shown until the first frame arrives shortly after connecting, and the level is left out when the patch reports it as unknown.

### Patches (Connect a patch)

**Instant connect** is at the top:

- **Number of patches** (slider, 1–4) sets how many patches to connect. It also sets how many name boxes Settings shows.
- **Pair** scans for up to 10 seconds and connects automatically. Each configured name claims one patch, the strongest signal first, so two patches both named `Argusis` need `Argusis` in two boxes. Patches already connected count toward their name. Scanning stops as soon as every name has a patch. While every name has its own connected patch, the button is greyed out and reads **Paired** in green. It becomes **Pair** again if a patch disconnects or the number of patches goes up.
- If some are not found, the ones that were are connected, and an alert reads "Missing X of Y patches, configure names in settings and check other devices in range".
- **Settings** (gear icon) has one name box per patch. Box 1 defaults to `Argusis`, and boxes 2–4 to `patch 2`, `patch 3` and `patch 4`. **Reset to Default** restores those names without changing the number of patches. Matching ignores case and extra spaces.

The **advanced flow** is below it:

- **Patches** lists devices matching the names in use. **Scan** in its header scans manually without connecting to anything.
- **Other Devices in Range** is collapsed by default and shows a count. Expand it to see everything else, with the **Named devices only** toggle.
- Each device has two buttons:
  - **Connect** / **Disconnect** connects to the device and discovers its services.
  - **Advanced** opens the device's detail page.
- A connection that doesn't succeed within 10 seconds is abandoned, and an alert reads "Unable to connect to [name]".
- Several devices can be connected at once. Navigating between pages does not disconnect anything.

**Battery monitoring.** When a patch's Argus service is found after connecting, the app subscribes to Control and Data, notes which streams the patch turns on by default, and stops all of them except BATTERY. The patch then sends only battery frames until a recording starts. Only battery frames are decoded outside a recording.

### Advanced (device page)

Lists the device's services and characteristics. You can subscribe or unsubscribe where a characteristic supports it, read values where it supports reads, and see a log of received data as hex and, where it decodes, UTF-8 text.

Reads are always logged. Notifications are only logged with **Log received data** turned on in Connect a Patch › Settings. It is off by default because logging every packet while recording costs processing.

### Record

Each connected patch gets its own section. Tap **Start** to:

1. Subscribe to the Control characteristic.
2. Send `SET_TIME` to match the device clock to the phone's clock.
3. Read the montage (`GET_MONTAGE`).
4. Turn the patch's default streams back on with `START`. If battery monitoring couldn't be set up, it subscribes to Data instead, which starts the sensors.
5. Read the stream list (`GET_STREAMS`).

**Start** waits until battery monitoring has finished setting up after a connection. **Stop** sends `STOP` for everything except BATTERY, returning the patch to battery-only monitoring. Without monitoring it unsubscribes from Data. The section shows:

- **Status** and the Start/Stop button.
- **Battery** on its own line, as a percentage with a battery icon, or **Battery NA** if the patch reports the level as unknown. Next to it is the charger state from the same BATTERY frame: **Charging**, **Charged**, **Charge fault**, **Plugged in, not charging** (charger present but paused, for example because the board is too warm or cold) or **Not charging**. It updates whenever the patch is connected, recording or not.
- **Started** time and elapsed duration.
- **Expand** reveals the details: the montage, per-stream cards with decoded values, gap counters, and live charts for EEG, PPG and the accelerometer. Each chart's time axis covers only the last 5 seconds it plots and scrolls with the data.
- **Recent Epochs**: the five newest 30-second epochs, each with a stage (Awake, Light, Core or Deep). **View All** lists every epoch with per-stage totals and the features behind each stage.

The stream cards and charts update 4 times a second, and only while the Record screen is showing and the app is in the foreground. Elsewhere, the app keeps decoding data and closing epochs. The cards and charts catch up as soon as the Record screen is shown again.

Recording continues with the app in the background or the phone locked (the `bluetooth-central` background mode).

Recordings exist only while the app is running. Nothing is saved to disk.

### Configure Patch

Lists the connected patches. Tapping one reads its montage (`GET_MONTAGE`) and opens the montage editor:

- **Preset** applies one of the seven electrode scenarios from the protocol kit. Presets set the routing (channels, electrodes, bias, EDA) and keep the chosen gain, rate and PPG setting. The matching preset's description is shown, or **Custom** if none matches.
- **Channels**, **Channel 1** and **Channel 2**: channel count, each channel's + and − electrodes, and gain. Channel 2 offers only the Bio-Z amplifier's gains.
- **Bias**: internal resistors (with the resistor value) or right-leg drive on an electrode.
- **Sampling**: sample rate and PPG on or off, with the highest rate the current settings allow.
- **EDA**: carrier channel, frequency and bias resistor, with warnings when the carrier falls in the EEG band, near a mains harmonic, or above the amplifier's low-pass.
- **Electrodes**: what each of E1–E4 does, with its connector.

The montage is checked against the firmware's rules as you edit, and any problem appears in red. **Apply to Patch** sends `SET_MONTAGE` and reads the montage back, so the editor always shows what the patch actually stored. A rejected montage shows the reason the patch gives. **Revert Changes** discards edits, and **Reload** reads the montage again.

Applying is disabled while that patch is recording, because the recorder converts EEG with the montage it read at Start. The montage is saved on the patch and kept across connections and restarts.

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
| `ArgusRecorder.swift` | Recording flow (Start/Stop), packet decoding, gap detection, plot data, montage read/write, per-device `RecordingManager` |
| `RecordView.swift` | The Record screen |
| `ConfigurePatchView.swift` | The Configure Patch list and the montage editor |
| `EpochViews.swift` | Start-time line, Recent Epochs table and the View All page |
| `SleepEpochs.swift` | 30-second epoch accumulator and the placeholder classifier |
| `Info.plist` | `bluetooth-central` background mode (the Bluetooth usage description is a build setting) |

## Protocol notes

The app follows the Argusis BLE protocol (firmware 1.0.0, protocol version 1). The reference documents are `BLE_PROTOCOL.md`, `README.md` and `EMULATOR.md` in the protocol kit. Points that often trip people up:

- Negotiate a 247-byte MTU before subscribing to Data. The default 23-byte MTU drops larger frames. iOS negotiates the MTU itself.
- Channel counts come from each packet's length, not from fixed values.
- EEG values convert to microvolts with `code × 1.11 / 2²¹ / gain`, using the gain from the montage.
- Timestamps are 32-bit microseconds and wrap about every 71 minutes. The app extends them per stream.
- Gaps show up as sequence-number jumps, the dropped-frames flag, or timestamp jumps. The app counts them and does not join data across them.
- The montage is stored on the device and survives reboots. Streams and most other settings reset on every connection.

## Known limitations

- Background recording survives locking the phone, but not the app being swiped away or iOS ending it for memory. Bluetooth state restoration is not implemented, so the app does not relaunch and reconnect.
- Recordings are not saved, and the app has no export. Closing the app loses them.
- The sleep stages are a placeholder.
- The montage cannot be changed while that patch is recording.
- EEG and PPG charts remove the mean of a 5-second window. This is a rough baseline correction, not a proper filter.
- The battery level only appears on patches that report it. The V1 hardware reports it as unknown, so most of the time the app shows "Battery NA". The charging indicator works regardless.
- The app only uses the Argus Data and Control characteristics. Firmware update (SMP) is not implemented.

## Planned work

See `FEATURE_IDEAS.md` for the list of suggested features and their priorities.
