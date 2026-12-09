import SwiftUI

/// Storage helpers for the device names treated as "Patches".
/// All four names are persisted in UserDefaults as one newline-separated string; the
/// patch count (set by the slider on the Connect a Patch screen) decides how many are in use.
enum PatchNames {
    static let storageKey = "patchNames"
    static let countKey = "patchCount"
    static let maxCount = 4
    static let defaultCount = 1
    /// Box 1 defaults to the firmware's advertised name, the others to "patch 2"…"patch 4".
    static let defaultNames = ["Argusis", "patch 2", "patch 3", "patch 4"]
    static let defaultStorage = encode(defaultNames)

    /// All four stored names. Older versions stored fewer, so missing ones get their default.
    static func decode(_ storage: String) -> [String] {
        var names = storage.isEmpty ? [] : storage
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        names = Array(names.prefix(maxCount))
        while names.count < maxCount {
            names.append(defaultNames[names.count])
        }
        return names
    }

    /// The names in use: the first `count` of them.
    static func active(_ storage: String, count: Int) -> [String] {
        Array(decode(storage).prefix(clampedCount(count)))
    }

    static func clampedCount(_ count: Int) -> Int {
        min(max(count, 1), maxCount)
    }

    static func encode(_ names: [String]) -> String {
        names.joined(separator: "\n")
    }

    /// True if `deviceName` matches any configured patch name (case-insensitive, trimmed).
    static func matches(_ deviceName: String, in names: [String]) -> Bool {
        let name = deviceName.trimmingCharacters(in: .whitespaces)
        return names.contains { candidate in
            let candidate = candidate.trimmingCharacters(in: .whitespaces)
            return !candidate.isEmpty && candidate.caseInsensitiveCompare(name) == .orderedSame
        }
    }
}

/// One name box per patch, as many as the patch-count slider is set to.
struct PatchSettingsView: View {
    @AppStorage(PatchNames.storageKey) private var storage = PatchNames.defaultStorage
    @AppStorage(PatchNames.countKey) private var patchCount = PatchNames.defaultCount
    @AppStorage(BLEManager.logReceivedDataKey) private var logReceivedData = false
    @AppStorage(StorageSettings.plainKey) private var plainTestStorage = false
    @AppStorage(StorageSettings.lossCheckKey) private var lossCheck = false
    @AppStorage(StorageSettings.rawCaptureKey) private var rawCapture = false
    @AppStorage(BufferScreen.enabledKey) private var showBufferScreen = false
    @Environment(\.dismiss) private var dismiss
    @State private var names = PatchNames.defaultNames

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(0..<PatchNames.clampedCount(patchCount), id: \.self) { i in
                        TextField("Patch \(i + 1) name", text: $names[i])
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Patch Device Names")
                } footer: {
                    Text("Pair connects one patch per name, strongest signal first. Set the number of patches on the Connect a Patch screen.")
                }

                Section {
                    Button("Reset to Default") {
                        names = PatchNames.defaultNames
                    }
                }

                Section {
                    Toggle("Log received data", isOn: $logReceivedData)
                    Toggle("Store without encryption", isOn: $plainTestStorage)
                    Toggle("Buffer screen", isOn: $showBufferScreen)
                    Toggle("Loss check", isOn: $lossCheck)
                    Toggle("Raw capture", isOn: $rawCapture)
                } header: {
                    Text("Debugging")
                } footer: {
                    Text("Log received data keeps every notification for the device's Advanced page. Test mode writes recordings unencrypted, so their files can be read directly. Buffer screen adds a Buffer link with verification. Loss check compares the saved data with what was received when a recording stops, and writes a report. Raw capture keeps every notification exactly as received, for comparison with the kit's decoder. Both apply from the next Start.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                names = PatchNames.decode(storage)
            }
            .onChange(of: names) { _, names in
                storage = PatchNames.encode(names)
            }
        }
    }
}

#Preview {
    PatchSettingsView()
}
