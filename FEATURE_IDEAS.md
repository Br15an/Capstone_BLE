# Feature ideas

Suggested features for the Argusis BLE app, most useful first. Finished items are listed under **Done** at the end.

## Overnight sleep recording

1. **Epoch quality flags.** The protocol asks apps to show gaps rather than join data across them. An epoch that overlaps a sequence jump, dropped frames or a disconnect could be marked "Unscored" instead of being given a stage.
2. **Ground-truth testing with the emulator.** The emulator runs scripted scenarios (eyes closed, talking, walking and so on) and logs when each one starts. Compare the classifier's output against those labels to measure how far off it is.
3. **Bluetooth state restoration.** Background recording now survives a locked phone, but not iOS ending the app for memory during a long night. Opt in to CoreBluetooth state restoration (`CBCentralManagerOptionRestoreIdentifierKey`) so iOS relaunches the app, hands back the connected patches, and recording can resume. Pairs well with saved sessions (item 10), since anything only in memory is still lost.

## Device health and diagnostics

These all decode from data the app already has in `ArgusisProtocol.swift`.

4. **Status screen** from `GET_STATUS`: which sensors work, the reset cause, the IMU chip, which temperature sources exist, and PMIC shutdown reasons.
5. **Link screen** from `GET_LINK` and `GET_STATS`: signal strength, connection interval, MTU, PHY, lost packets and the last disconnect reason. This shows whether a drop was a supervision timeout (a radio problem).
6. **Charger control** with `GET_CHARGER` and `SET_CHARGER`: turn charging on or off, set the charge current and voltage, and show why charging is paused and the board temperature behind that. The home and Record screens already show the basic charging state from the BATTERY stream, which the app keeps on while connected. This would fit on the Configure Patch screen next to the montage editor.

## Stream and sensor controls

7. **Stream toggles and rates** for IMU, temperature, spectral and microphone (`START`, `STOP`, `SET_RATE`). The microphone is the heaviest stream, so this matters for battery use and link load. Configure Patch is a natural home for it.
8. **Spectral settings** (mode, gain and the D3 LED) for testing the spectral sensor.

## Later

9. **Better sleep staging.** Band-power features with proper filtering, checked against the emulator labels from item 2.
10. **Saved sessions.** Keep recordings and epochs on the phone so past nights can be reviewed. This need not be the file export that was removed earlier.
11. **Firmware update** over the SMP service, using a standard MCUmgr client library, as `BLE_PROTOCOL.md` recommends.

## Known issues to fix alongside these

- The EEG and PPG display uses a crude mean removal over a 5-second window. A proper high-pass filter would be better (see the Known limitations section of `README.md`).
- **Scanning load.** Scanning reports every advertisement and updates the device list for each one. In a room full of Bluetooth devices that can mean hundreds of screen updates a second. Batching them to a few per second would cut most of the work.
- **Chart load.** Charts now redraw 4 times a second, and only while the Record screen is showing. If scrolling still stutters with several patches expanded, send each chart fewer points.
- **Main-thread decoding.** CoreBluetooth calls the app on the main queue, so packet decoding shares the main thread with the UI. Move it to a background queue if profiling with 2–4 patches shows the main thread is busy.

## Done

- **Keep recording with the screen locked.** The app has the `bluetooth-central` background mode. Epochs close as data arrives, so they stay on time in the background, and chart building is skipped while the app isn't visible. Turning off auto-lock was not needed. Item 3 covers what is still missing.
- **Montage editor.** The **Configure Patch** screen reads the montage, edits it with presets and the firmware's validation rules, and saves it with `SET_MONTAGE`. This also lets you turn PPG back on.
- **Charging indicator.** The Record screen's battery line shows Charging, Charged, Charge fault, Plugged in or Not charging, from the BATTERY stream.
- **Instant connect.** A patch-count slider and a **Pair** button connect the configured patches automatically. Connected patches stream only BATTERY until a recording starts, so the battery and charging state show on the home screen.
- **Sliding chart time axis.** Live charts show only the last 5 seconds instead of stretching back to the start of the recording.
