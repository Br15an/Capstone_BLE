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
}

/// Home page. Owns the single `BLEManager` so connections survive navigation.
struct ContentView: View {
    @State private var ble = BLEManager()
    @State private var recordings = RecordingManager()
    @State private var path: [Route] = []
    @AppStorage(PatchNames.storageKey) private var patchNamesStorage = PatchNames.defaultStorage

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
    }

    /// One icon per connected device; patches get a distinct icon.
    private var connectedDevices: some View {
        let sessions = ble.connectedSessions
        let patchNames = PatchNames.decode(patchNamesStorage)
        return VStack(spacing: 12) {
            Text(sessions.isEmpty ? "No devices connected" : "\(sessions.count) connected")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                ForEach(sessions, id: \.peripheral.identifier) { session in
                    let isPatch = PatchNames.matches(session.name, in: patchNames)
                    VStack(spacing: 4) {
                        Image(systemName: isPatch ? "bandage.fill" : "dot.radiowaves.left.and.right")
                            .font(.title)
                            .foregroundStyle(isPatch ? Color.accentColor : .secondary)
                        Text(session.name)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .frame(width: 64)
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
