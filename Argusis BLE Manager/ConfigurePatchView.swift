import ArgusisCore
import SwiftUI
import CoreBluetooth

/// Lists connected patches; each opens a montage editor.
struct ConfigurePatchView: View {
    let ble: BLEManager
    @AppStorage(PatchNames.storageKey) private var patchNamesStorage = PatchNames.defaultStorage
    @AppStorage(PatchNames.countKey) private var patchCount = PatchNames.defaultCount

    private var patchSessions: [PeripheralSession] {
        let names = PatchNames.active(patchNamesStorage, count: patchCount)
        return ble.connectedSessions.filter { PatchNames.matches($0.name, in: names) }
    }

    var body: some View {
        Group {
            if patchSessions.isEmpty {
                ContentUnavailableView(
                    "No Patches Connected",
                    systemImage: "bandage",
                    description: Text("Connect a patch from the Patches screen to configure it."))
            } else {
                List {
                    Section("Montage") {
                        ForEach(patchSessions, id: \.peripheral.identifier) { session in
                            NavigationLink(value: Route.montage(session.peripheral.identifier)) {
                                Label(session.name, systemImage: "bandage.fill")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Configure Patch")
    }
}

/// Reads the patch's montage, edits it against the firmware's rules and saves it back.
/// Mirrors the montage model in `pc_app/argus/protocol.py`.
struct MontageEditorView: View {
    let recorder: ArgusisRecorder

    /// What the device last reported; nil until the first read succeeds.
    @State private var deviceMontage: Argusis.Montage?
    @State private var draft = Argusis.Montage()
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var savedMessage: String?

    private var validation: Argusis.MontageError { draft.validate() }
    private var hasChanges: Bool { deviceMontage != nil && draft != deviceMontage }

    private var canApply: Bool {
        hasChanges && validation == .ok && !isWorking && !recorder.isActive
            && recorder.session.state == .connected
    }

    var body: some View {
        Form {
            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }

            if deviceMontage == nil {
                Section {
                    if isWorking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Reading montage…")
                        }
                    } else {
                        Button("Read Montage") { Task { await load() } }
                            .disabled(!recorder.hasArgusisService)
                    }
                }
            } else {
                editor
            }
        }
        .navigationTitle(recorder.session.name)
        .toolbar {
            ToolbarItem {
                Button("Reload", systemImage: "arrow.clockwise") { Task { await load() } }
                    .disabled(isWorking || !recorder.hasArgusisService)
            }
        }
        // Re-runs when battery-monitoring setup finishes, so a patch that just connected loads too.
        .task(id: recorder.isPreparing) {
            if deviceMontage == nil && !recorder.isPreparing { await load() }
        }
    }

    // MARK: - Editor

    @ViewBuilder
    private var editor: some View {
        Section {
            Picker("Preset", selection: presetSelection) {
                Text("Custom").tag("")
                ForEach(Argusis.presets, id: \.key) { preset in
                    Text(preset.name).tag(preset.key)
                }
            }
        } header: {
            Text("Electrode Scenario")
        } footer: {
            if let preset = Argusis.presetMatching(draft) {
                Text(preset.summary)
            } else {
                Text("Presets set the electrode routing; gain, rate and PPG are kept.")
            }
        }

        Section("Channels") {
            Picker("EEG channels", selection: $draft.channels) {
                Text("1").tag(1)
                Text("2").tag(2)
            }
            .pickerStyle(.segmented)
        }

        Section("Channel 1") {
            electrodePicker("+ electrode", selection: $draft.ch1Pos)
            electrodePicker("− electrode", selection: $draft.ch1Neg)
            gainPicker(selection: $draft.ch1Gain, gains: Argusis.ch1GainCodes.keys.sorted())
        }

        if draft.channels == 2 {
            Section {
                electrodePicker("+ electrode", selection: $draft.ch2Pos)
                electrodePicker("− electrode", selection: $draft.ch2Neg)
                gainPicker(selection: $draft.ch2Gain, gains: Argusis.ch2GainCodes.keys.sorted())
            } header: {
                Text("Channel 2")
            } footer: {
                Text("Channel 2 uses the AFE's Bio-Z amplifier, which has its own set of gains.")
            }
        }

        Section {
            Picker("Bias", selection: $draft.bias) {
                Text("Internal resistors").tag(Argusis.biasInternal)
                ForEach(Argusis.electrodes, id: \.self) { el in
                    Text("RLD on E\(el)").tag(el)
                }
            }
            if draft.bias == Argusis.biasInternal {
                resistorPicker("Bias resistor", selection: $draft.rbiasCode)
            }
        } header: {
            Text("Bias")
        } footer: {
            Text("The RLD electrode cannot also be a sensing electrode.")
        }

        Section {
            Picker("Sample rate", selection: $draft.rateHz) {
                ForEach(Argusis.supportedRates, id: \.self) { rate in
                    Text("\(rate) Hz").tag(rate)
                }
            }
            Toggle("PPG", isOn: $draft.ppg)
        } header: {
            Text("Sampling")
        } footer: {
            if let maxRate = draft.maxRateHz() {
                Text("Up to \(maxRate) Hz with this channel count and PPG setting.")
            }
        }

        edaSection

        Section("Electrodes") {
            ForEach(draft.roles(), id: \.electrode) { item in
                LabeledContent {
                    Text(item.role)
                        .foregroundStyle(item.role == "free" ? .secondary : .primary)
                } label: {
                    Text("E\(item.electrode)")
                    Text(Argusis.electrodeConnectors[item.electrode] ?? "")
                }
            }
        }

        Section {
            if validation != .ok {
                Label(validation.text, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            if recorder.isActive {
                Label("Stop recording before changing the montage.", systemImage: "record.circle")
                    .foregroundStyle(.orange)
            }
            if let savedMessage, !hasChanges {
                Label(savedMessage, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            Button {
                Task { await apply() }
            } label: {
                HStack {
                    Text("Apply to Patch")
                    if isWorking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!canApply)
            Button("Revert Changes", role: .destructive) {
                if let deviceMontage { draft = deviceMontage }
            }
            .disabled(!hasChanges || isWorking)
        } footer: {
            Text("The montage is saved on the patch and kept across connections and restarts.")
        }
    }

    @ViewBuilder
    private var edaSection: some View {
        Section {
            Picker("EDA carrier", selection: $draft.eda) {
                Text("Off").tag(Argusis.edaOff)
                Text("On CH1").tag(Argusis.edaCH1)
                if draft.channels == 2 || draft.eda == Argusis.edaCH2 {
                    Text("On CH2").tag(Argusis.edaCH2)
                }
            }
            if draft.eda != Argusis.edaOff {
                Picker("Carrier", selection: $draft.edaFreq) {
                    ForEach(Argusis.edaDividers.indices, id: \.self) { i in
                        let hz = Double(draft.rateHz) / Double(Argusis.edaDividers[i])
                        Text("\(String(format: "%g", hz)) Hz (rate / \(Argusis.edaDividers[i]))").tag(i)
                    }
                }
                resistorPicker("EDA bias resistor", selection: $draft.edaRbiasCode)
                ForEach(draft.edaWarnings(), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("EDA")
        } footer: {
            Text("EDA on CH2 needs CH2 on E1 and E2; with internal bias, CH1 must then stay off E1 and E2.")
        }
    }

    // MARK: - Pickers

    private func electrodePicker(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Argusis.electrodes, id: \.self) { el in
                Text("E\(el)").tag(el)
            }
        }
    }

    private func gainPicker(selection: Binding<Int>, gains: [Int]) -> some View {
        Picker("Gain", selection: selection) {
            ForEach(gains, id: \.self) { gain in
                Text("×\(gain)").tag(gain)
            }
        }
    }

    private func resistorPicker(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Argusis.rbiasMOhm.keys.sorted(), id: \.self) { code in
                Text("\(String(format: "%g", Argusis.rbiasMOhm[code] ?? 0)) MΩ").tag(code)
            }
        }
    }

    /// Choosing a preset copies its routing (channels, electrodes, bias, EDA) but keeps
    /// the gain, rate and PPG settings already chosen.
    private var presetSelection: Binding<String> {
        Binding(
            get: { Argusis.presetMatching(draft)?.key ?? "" },
            set: { key in
                guard var montage = Argusis.presets.first(where: { $0.key == key })?.montage else { return }
                montage.ch1Gain = draft.ch1Gain
                montage.ch2Gain = draft.ch2Gain
                montage.rateHz = draft.rateHz
                montage.ppg = draft.ppg
                draft = montage
            })
    }

    // MARK: - Device I/O

    private func load() async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let montage = try await recorder.readMontage()
            deviceMontage = montage
            draft = montage
            savedMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func apply() async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            let montage = try await recorder.writeMontage(draft)
            deviceMontage = montage
            draft = montage
            savedMessage = "Saved to the patch"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
