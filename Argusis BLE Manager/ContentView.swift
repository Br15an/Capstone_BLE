import ArgusisCore
import SwiftUI
import CoreBluetooth

/// Screens reachable from the home page.
enum Route: Hashable {
    case patches
    case record
    case configure
    case device(UUID)
    case epochs(UUID)
    case montage(UUID)
    case buffer
}

/// Home page. Owns the single `BLEManager` so connections survive navigation.
struct ContentView: View {
    @State private var ble = BLEManager()
    @State private var recordings = RecordingManager()
    @State private var path: [Route] = []
    @AppStorage(PatchNames.storageKey) private var patchNamesStorage = PatchNames.defaultStorage
    @AppStorage(PatchNames.countKey) private var patchCount = PatchNames.defaultCount
    @AppStorage(BLEManager.logReceivedDataKey) private var logReceivedData = false
    @AppStorage(BufferScreen.enabledKey) private var showBuffer = false

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 24) {
                Spacer()
                Text("Argusis BLE")
                    .font(.largeTitle.bold())
                connectedDevices
                Spacer()
                VStack(spacing: 16) {
                    NavigationLink("Patches", value: Route.patches)
                    NavigationLink("Record", value: Route.record)
                    NavigationLink("Configure Patch", value: Route.configure)
                    if showBuffer {
                        NavigationLink("Buffer", value: Route.buffer)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Spacer()
            }
            .padding()
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .patches:
                    PatchesView(ble: ble, path: $path)
                case .record:
                    RecordView(ble: ble, recordings: recordings)
                case .configure:
                    ConfigurePatchView(ble: ble)
                case .buffer:
                    BufferView()
                case .device(let id):
                    if let device = ble.devices[id] {
                        DeviceView(ble: ble, device: device)
                    } else {
                        ContentUnavailableView("Device Not Found", systemImage: "antenna.radiowaves.left.and.right.slash")
                    }
                case .epochs(let id):
                    if let recorder = recordings.existingRecorder(for: id) {
                        EpochListView(recorder: recorder)
                    } else {
                        ContentUnavailableView("No Recording", systemImage: "waveform.slash")
                    }
                case .montage(let id):
                    // The recorder owns the patch's Control channel, so montage commands go through it.
                    if let session = ble.sessions[id], session.state == .connected {
                        MontageEditorView(recorder: recordings.recorder(for: session))
                    } else {
                        ContentUnavailableView("Patch Not Connected", systemImage: "bandage")
                    }
                }
            }
        }
        .alert(
            "Unable to connect to \(ble.failedConnectionName ?? "device")",
            isPresented: Binding(
                get: { ble.failedConnectionName != nil },
                set: { if !$0 { ble.failedConnectionName = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: logReceivedData, initial: true) { _, enabled in
            ble.logsReceivedData = enabled
        }
        .task {
            // Every connected Argusis patch reports its battery, recording or not.
            ble.onArgusisServiceReady = { [recordings] session in
                recordings.recorder(for: session).startMonitoring()
            }
        }
    }

    /// One icon per connected device; patches get a distinct icon.
    private var connectedDevices: some View {
        let sessions = ble.connectedSessions
        let patchNames = PatchNames.active(patchNamesStorage, count: patchCount)
        return VStack(spacing: 12) {
            Text(sessions.isEmpty ? "No devices connected" : "\(sessions.count) connected")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                ForEach(sessions, id: \.peripheral.identifier) { session in
                    let isPatch = PatchNames.matches(session.name, in: patchNames)
                    VStack(spacing: 4) {
                        Image(systemName: isPatch ? "bandage.fill" : "dot.radiowaves.left.and.right")
                            .font(isPatch ? .system(size: 48) : .title)
                            .foregroundStyle(isPatch ? Color.accentColor : .secondary)
                        HStack(spacing: 4) {
                            Text(session.name)
                                .lineLimit(1)
                            if isPatch {
                                HomeBatteryBadge(reading: battery(for: session))
                            }
                        }
                        .font(.caption2)
                        // Take the full width the name and battery need instead of truncating.
                        .fixedSize()
                    }
                    .frame(minWidth: isPatch ? 80 : 64)
                }
            }
        }
    }

    /// Latest battery frame for this connection; a recorder from an earlier connection doesn't count.
    private func battery(for session: PeripheralSession) -> Argusis.BatteryReading? {
        guard let recorder = recordings.existingRecorder(for: session.peripheral.identifier),
              recorder.session === session else { return nil }
        return recorder.latestBattery
    }
}

/// Battery level and a small charging bolt from a patch's latest BATTERY frame.
/// Shows nothing until a frame arrives, or when it has neither a known level nor charging.
private struct HomeBatteryBadge: View {
    let reading: Argusis.BatteryReading?

    var body: some View {
        if let reading, reading.knownPercent != nil || reading.isCharging {
            HStack(spacing: 2) {
                if let percent = reading.knownPercent {
                    Image(systemName: Argusis.BatteryReading.symbolName(percent: percent))
                        .foregroundStyle(percent <= 20 ? .red : .green)
                    Text("\(percent)%")
                        .monospacedDigit()
                }
                if reading.isCharging {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("Charging")
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
