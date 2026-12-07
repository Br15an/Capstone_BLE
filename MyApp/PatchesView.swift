import SwiftUI
import CoreBluetooth

/// Scan results split into configured patches and everything else.
struct PatchesView: View {
    let ble: BLEManager
    @Binding var path: [Route]

    @State private var namedOnly = true
    @State private var showingSettings = false
    @AppStorage(PatchNames.storageKey) private var patchNamesStorage = PatchNames.defaultStorage

    var body: some View {
        List {
            Section {
                LabeledContent("Bluetooth", value: ble.bluetoothState.description)
                Toggle("Named devices only", isOn: $namedOnly)
            }

            Section("Patches") {
                if patches.isEmpty {
                    Text("No patches in range")
                        .foregroundStyle(.secondary)
                }
                ForEach(patches) { device in
                    deviceRow(device)
                }
            }

            Section("Other Devices in Range") {
                ForEach(otherDevices) { device in
                    deviceRow(device)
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
            ToolbarItem {
                Button(ble.isScanning ? "Stop" : "Scan") {
                    ble.isScanning ? ble.stopScan() : ble.startScan()
                }
                .disabled(ble.bluetoothState != .poweredOn)
            }
        }
        .sheet(isPresented: $showingSettings) {
            PatchSettingsView()
        }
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
        PatchNames.decode(patchNamesStorage)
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
