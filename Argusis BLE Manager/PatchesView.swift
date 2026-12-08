import SwiftUI
import CoreBluetooth

/// Instant connect (patch count + Pair) on top; below it the advanced flow: matched patches with
/// manual Connect/Advanced buttons, and a collapsed list of every other device in range.
struct PatchesView: View {
    let ble: BLEManager
    @Binding var path: [Route]

    @State private var namedOnly = true
    @State private var showingSettings = false
    @State private var showingOthers = false
    @AppStorage(PatchNames.storageKey) private var patchNamesStorage = PatchNames.defaultStorage
    @AppStorage(PatchNames.countKey) private var patchCount = PatchNames.defaultCount

    var body: some View {
        List {
            Section {
                LabeledContent("Bluetooth", value: ble.bluetoothState.description)

                VStack(alignment: .leading) {
                    LabeledContent("Number of patches", value: "\(PatchNames.clampedCount(patchCount))")
                    Slider(value: patchCountValue, in: 1...Double(PatchNames.maxCount), step: 1)
                        .disabled(ble.isPairing)
                }

                VStack(spacing: 12) {
                    Text("Configure patch names in settings")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    let isPaired = ble.isFullyPaired(names: patchNames)
                    Button {
                        ble.pair(names: patchNames)
                    } label: {
                        HStack(spacing: 8) {
                            if ble.isPairing {
                                ProgressView()
                                Text("Pairing…")
                            } else if isPaired {
                                Text("Paired")
                                    .foregroundStyle(.green)
                            } else {
                                Text("Pair")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isPaired || ble.isPairing || ble.bluetoothState != .poweredOn)
                }
                .frame(maxWidth: .infinity)
            }

            Section {
                if patches.isEmpty {
                    Text("No patches in range")
                        .foregroundStyle(.secondary)
                }
                ForEach(patches) { device in
                    deviceRow(device)
                }
            } header: {
                HStack {
                    Text("Patches")
                    Spacer()
                    // Manual scan for the advanced flow: lists devices without connecting.
                    Button(ble.isScanning && !ble.isPairing ? "Stop Scan" : "Scan") {
                        ble.isScanning ? ble.stopScan() : ble.startScan()
                    }
                    .font(.caption)
                    .textCase(nil)
                    .disabled(ble.isPairing || ble.bluetoothState != .poweredOn)
                }
            }

            Section {
                DisclosureGroup("Other Devices in Range (\(otherDevices.count))", isExpanded: $showingOthers) {
                    Toggle("Named devices only", isOn: $namedOnly)
                    ForEach(otherDevices) { device in
                        deviceRow(device)
                    }
                }
            }
        }
        .navigationTitle("Connect a patch")
        .toolbar {
            ToolbarItem {
                Button("Settings", systemImage: "gear") {
                    showingSettings = true
                }
            }
        }
        .sheet(isPresented: $showingSettings) {
            PatchSettingsView()
        }
        .alert(
            "Pairing incomplete",
            isPresented: Binding(
                get: { ble.pairingMessage != nil },
                set: { if !$0 { ble.pairingMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(ble.pairingMessage ?? "")
        }
    }

    /// The slider works in Doubles; the setting is a whole number of patches.
    private var patchCountValue: Binding<Double> {
        Binding(
            get: { Double(PatchNames.clampedCount(patchCount)) },
            set: { patchCount = PatchNames.clampedCount(Int($0.rounded())) })
    }

    private func deviceRow(_ device: DiscoveredDevice) -> some View {
        DeviceRow(device: device, state: ble.state(for: device.id)) {
            if ble.state(for: device.id) == .disconnected {
                ble.connect(device)
            } else {
                ble.disconnect(device.id)
            }
        } onAdvanced: {
            path.append(.device(device.id))
        }
    }

    private var patchNames: [String] {
        PatchNames.active(patchNamesStorage, count: patchCount)
    }

    /// Devices whose name matches a configured patch name, strongest signal first.
    private var patches: [DiscoveredDevice] {
        ble.sortedDevices.filter { PatchNames.matches($0.name, in: patchNames) }
    }

    /// Everything that isn't a patch, optionally hiding unnamed devices.
    private var otherDevices: [DiscoveredDevice] {
        ble.sortedDevices.filter { device in
            !PatchNames.matches(device.name, in: patchNames)
                && (!namedOnly || device.name != "Unknown")
        }
    }
}

struct DeviceRow: View {
    let device: DiscoveredDevice
    let state: ConnectionState
    let onConnectToggle: () -> Void
    let onAdvanced: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading) {
                    Text(device.name).font(.headline)
                    Text(device.id.uuidString)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing) {
                    Text("\(device.rssi) dBm")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if state != .disconnected {
                        Text(state.rawValue)
                            .font(.caption)
                            .foregroundStyle(state == .connected ? .green : .orange)
                    }
                }
            }

            // Bordered buttons are individually tappable inside a List row.
            HStack {
                Button(state == .disconnected ? "Connect" : "Disconnect", action: onConnectToggle)
                    .tint(state == .disconnected ? .accentColor : .red)
                Button("Advanced", action: onAdvanced)
            }
            .buttonStyle(.bordered)
            .font(.caption)
        }
    }
}
