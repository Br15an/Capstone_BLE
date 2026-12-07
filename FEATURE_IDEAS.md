# Feature ideas

Suggested features for the Argusis BLE app, most useful first. None of these are built yet.

## Overnight sleep recording

1. **Keep recording with the screen locked.** Recording currently stops when the phone locks or the app goes to the background. Add the iOS Bluetooth background mode, and turn off auto-lock while a recording is running. This is probably the biggest gap for sleep use.
2. **Epoch quality flags.** The protocol asks apps to show gaps rather than join data across them. An epoch that overlaps a sequence jump, dropped frames or a disconnect could be marked "Unscored" instead of being given a stage.
3. **Ground-truth testing with the emulator.** The emulator runs scripted scenarios (eyes closed, talking, walking and so on) and logs when each one starts. Compare the classifier's output against those labels to measure how far off it is.
4. **Montage editor.** Send `SET_MONTAGE` from the app to change the electrode setup, for example to turn PPG back on or try a preset. Reuse the validation rules already in `ArgusProtocol.swift`. This also fixes the "PPG off" problem.

## Device health and diagnostics

These all decode from data the app already has in `ArgusProtocol.swift`.

5. **Status screen** from `GET_STATUS`: which sensors work, the reset cause, the IMU chip, which temperature sources exist, and PMIC shutdown reasons.
6. **Link screen** from `GET_LINK` and `GET_STATS`: signal strength, connection interval, MTU, PHY, lost packets and the last disconnect reason. This shows whether a drop was a supervision timeout (a radio problem).
7. **Charger control** with `GET_CHARGER` and `SET_CHARGER`: charging status, input presence and any reason charging is paused.

## Stream and sensor controls

8. **Stream toggles and rates** for IMU, temperature, spectral and microphone (`START`, `STOP`, `SET_RATE`). The microphone is the heaviest stream, so this matters for battery use and link load.
9. **Spectral settings** (mode, gain and the D3 LED) for testing the spectral sensor.

## Later

10. **Saved sessions.** Keep recordings and epochs on the phone so past nights can be reviewed. This need not be the file export that was removed earlier.
11. **Better sleep staging.** Band-power features with proper filtering, checked against the emulator labels from item 3.
12. **Firmware update** over the SMP service, using a standard MCUmgr client library, as `BLE_PROTOCOL.md` recommends.

## Known issues to fix alongside these

- The EEG and PPG display uses a crude mean removal over a 5-second window. A proper high-pass filter would be better (see the Known limitations section of `README.md`).
