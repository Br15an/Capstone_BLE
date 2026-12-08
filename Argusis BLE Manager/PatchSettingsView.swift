import SwiftUI

/// Storage helpers for the list of device names treated as "Patches".
/// Names are persisted in UserDefaults as a single newline-separated string.
enum PatchNames {
    static let storageKey = "patchNames"
    static let defaultStorage = "Argusis"
    static let maxCount = 4

    static func decode(_ storage: String) -> [String] {
        guard !storage.isEmpty else { return [] }
        return storage
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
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

struct PatchSettingsView: View {
    @AppStorage(PatchNames.storageKey) private var storage = PatchNames.defaultStorage
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [Entry] = []

    /// Wraps each name with a stable identity so text fields keep focus while editing.
    struct Entry: Identifiable {
        let id = UUID()
        var name: String
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach($entries) { $entry in
                        TextField("Device name", text: $entry.name)
                            .autocorrectionDisabled()
                    }
                    .onDelete { entries.remove(atOffsets: $0) }

                    if entries.count < PatchNames.maxCount {
                        Button("Add Name") {
                            entries.append(Entry(name: ""))
                        }
                    }
                } header: {
                    Text("Patch Device Names")
                } footer: {
                    Text("Devices advertising one of these names (case-insensitive) are shown under Patches. Up to \(PatchNames.maxCount) names. Swipe to delete.")
                }

                Section {
                    Button("Reset to Default") {
                        entries = PatchNames.decode(PatchNames.defaultStorage).map { Entry(name: $0) }
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                entries = PatchNames.decode(storage).map { Entry(name: $0) }
            }
            .onChange(of: entries.map(\.name)) { _, names in
                storage = PatchNames.encode(names)
            }
        }
    }
}

#Preview {
    PatchSettingsView()
}
