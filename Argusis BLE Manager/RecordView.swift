import ArgusisCore
import SwiftUI
import Charts
import CoreBluetooth

/// Streams and decodes data from every connected patch.
struct RecordView: View {
    let ble: BLEManager
    let recordings: RecordingManager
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
                    description: Text("Connect a patch from the Patches screen to start recording."))
            } else {
                List {
                    ForEach(patchSessions, id: \.peripheral.identifier) { session in
                        PatchRecordSection(recorder: recordings.recorder(for: session))
                    }
                }
            }
        }
        .navigationTitle("Record")
        // Recorders only build stats and charts while this screen is showing.
        .onAppear { recordings.isRecordScreenVisible = true }
        .onDisappear { recordings.isRecordScreenVisible = false }
    }
}

private struct PatchRecordSection: View {
    let recorder: ArgusisRecorder
    /// Details (montage, stream cards, charts) are collapsed by default.
    @State private var isExpanded = false

    var body: some View {
        Section {
            HStack {
                statusText
                Spacer()
                if recorder.phase == .streaming {
                    Button("Stop", role: .destructive) { recorder.stop() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                } else {
                    Button("Start") { recorder.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!recorder.canStart)
                }
            }

            BatteryLine(reading: recorder.latestBattery)

            if let startedAt = recorder.startedAt {
                StartedLine(startedAt: startedAt, isRunning: recorder.phase == .streaming)
            }

            if recorder.storesPlain {
                Label("Test mode: recordings are stored unencrypted", systemImage: "lock.open")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if recorder.savedSegments > 0 {
                Text("Saved \(recorder.savedSegments) segment\(recorder.savedSegments == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if recorder.isCheckingLoss {
                Text("Checking saved data…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let report = recorder.lossReport {
                LossReportLine(report: report)
            }
            if let storageError = recorder.storageError {
                Text("Storage error: \(storageError)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !recorder.hasArgusisService {
                Text("Waiting for the Argusis service… (is this an Argusis device?)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if recorder.montage != nil || !recorder.snapshots.isEmpty {
                DisclosureGroup(isExpanded ? "Collapse" : "Expand", isExpanded: $isExpanded) {
                    details
                }
            }
        } header: {
            Text(recorder.session.name)
        }

        if recorder.phase == .streaming || !recorder.epochs.isEmpty {
            RecentEpochsSection(recorder: recorder)
        }
    }

    @ViewBuilder
    private var details: some View {
        if let montage = recorder.montage {
            VStack(alignment: .leading, spacing: 2) {
                Text("Montage").font(.caption.bold())
                Text(montage.describe()).font(.caption)
                if let preset = Argusis.presetMatching(montage) {
                    Text("Preset: \(preset.name)").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }

        if recorder.malformedPackets > 0 {
            Text("\(recorder.malformedPackets) malformed packets ignored")
                .font(.caption)
                .foregroundStyle(.orange)
        }

        // Battery has its own line above, so it isn't repeated with the sensor data.
        ForEach(recorder.snapshots.filter { $0.stream != .battery }) { snapshot in
            StreamCard(snapshot: snapshot, montage: recorder.montage)
        }
    }

    @ViewBuilder
    private var statusText: some View {
        switch recorder.phase {
        case .idle:
            Text("Idle").foregroundStyle(.secondary)
        case .starting(let step):
            HStack(spacing: 6) {
                ProgressView()
                Text(step)
            }
            .font(.caption)
        case .streaming:
            Label("Streaming", systemImage: "dot.radiowaves.left.and.right")
                .foregroundStyle(.green)
        case .stopping:
            Text("Stopping…").foregroundStyle(.secondary)
        case .failed(let message):
            Text(message).foregroundStyle(.red).font(.caption)
        }
    }
}

/// "Battery: 34% [bar]", or "Battery NA" when the level is unknown, followed by the
/// charger state from the same BATTERY frame.
private struct BatteryLine: View {
    let reading: Argusis.BatteryReading?

    private var percent: Int? { reading?.knownPercent }

    var body: some View {
        HStack(spacing: 12) {
            if let percent {
                HStack(spacing: 6) {
                    Text("Battery: \(percent)%")
                    Image(systemName: Argusis.BatteryReading.symbolName(percent: percent))
                        .foregroundStyle(percent <= 20 ? .red : .green)
                }
                .font(.subheadline.monospacedDigit())
            } else {
                Text("Battery: NA")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let reading {
                chargeLabel(reading)
                    .font(.caption)
            }
        }
    }

    /// Charging state: BATTERY byte 0 (status) and byte 2 bit 0 (charger input present).
    @ViewBuilder
    private func chargeLabel(_ reading: Argusis.BatteryReading) -> some View {
        switch reading.status {
        case 1:
            Label("Charging", systemImage: "bolt.fill")
                .foregroundStyle(.green)
        case 2:
            Label("Charged", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case 3:
            Label("Charge fault", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        default:
            if reading.chargerInput {
                // Plugged in but the charger is off, e.g. paused because the board is too warm or cold.
                Label("Plugged in, not charging", systemImage: "powerplug")
                    .foregroundStyle(.orange)
            } else {
                Label("Not charging", systemImage: "bolt.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension Argusis.BatteryReading {
    /// Level known from this frame: nil when the patch reports it as unknown.
    var knownPercent: Int? { levelUnknown ? nil : percent }

    /// True while the charger is actively charging (status byte 1).
    var isCharging: Bool { status == 1 }

    /// Nearest of the SF Symbols battery levels (0, 25, 50, 75, 100 %).
    static func symbolName(percent: Int) -> String {
        let step = min(max(Int((Double(percent) / 25).rounded()), 0), 4) * 25
        return "battery.\(step)percent"
    }
}

/// Live statistics, latest decoded values and (for EEG/PPG/IMU) a scrolling plot for one stream.
private struct StreamCard: View {
    let snapshot: StreamSnapshot
    let montage: Argusis.Montage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(snapshot.stream.name.uppercased()).font(.headline)
                Spacer()
                Text(rateText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text("\(snapshot.packets) packets · \(snapshot.frames) frames · \(snapshot.channels) ch")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if snapshot.reordered > 0 || snapshot.discarded > 0 {
                Text("Reordered \(snapshot.reordered) · discarded \(snapshot.discarded) duplicate or late")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if snapshot.hasGaps {
                Text("Gaps: \(snapshot.seqGaps) seq (\(snapshot.lostPackets) lost) · \(snapshot.droppedFlags) dropped · \(snapshot.timeGaps) time")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            ForEach(Array(valueLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced())
            }

            if !snapshot.plot.isEmpty {
                Chart(snapshot.plot) { sample in
                    LineMark(
                        x: .value("Time (s)", sample.t),
                        y: .value("Value", sample.value),
                        series: .value("Channel", sample.channel))
                    .foregroundStyle(by: .value("Channel", sample.channel))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                }
                .chartYScale(domain: .automatic(includesZero: false))
                // The default numeric scale includes zero, which stretches the axis back to
                // the start of the recording; pin it to the window actually being plotted.
                .chartXScale(domain: plotTimeRange)
                .chartXAxis(.hidden)
                .chartLegend(position: .bottom)
                .frame(height: 120)

                if let caption = plotCaption {
                    Text(caption).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var rateText: String {
        let measured = String(format: "%.1f Hz", snapshot.measuredRateHz)
        guard let nominal = snapshot.nominalRateHz else { return measured }
        return measured + " / " + String(format: "%g Hz", nominal)
    }

    /// Time span covered by the plotted samples (at most the last 5 s).
    private var plotTimeRange: ClosedRange<Double> {
        var lower = Double.infinity
        var upper = -Double.infinity
        for sample in snapshot.plot {
            lower = min(lower, sample.t)
            upper = max(upper, sample.t)
        }
        guard lower.isFinite, upper.isFinite else { return 0...1 }
        // A single point would give an empty range, which Charts can't scale to.
        return lower...max(upper, lower + 0.001)
    }

    private var plotCaption: String? {
        switch snapshot.stream {
        case .eeg: "µV at the electrodes, mean removed, last 5 s"
        case .ppg: "ADC codes, mean removed, last 5 s"
        case .imu: "Acceleration, milli-g, last 5 s"
        default: nil
        }
    }

    /// Human-readable decoding of the most recent frame.
    private var valueLines: [String] {
        let row = snapshot.latest
        guard !row.isEmpty else { return [] }
        switch snapshot.stream {
        case .eeg:
            let gains = montage?.gains() ?? [2]
            let labels = montage?.channelLabels() ?? []
            return row.enumerated().map { i, code in
                let uv = Argusis.eegCodeToUV(code, gain: Double(gains[min(i, gains.count - 1)]))
                let label = i < labels.count ? labels[i] : "CH\(i + 1)"
                return "\(label): \(String(format: "%.1f", uv)) µV (code \(code))"
            }
        case .ppg:
            return row.enumerated().map { i, code in
                let label = i < Argusis.ppgChannelLabels.count ? Argusis.ppgChannelLabels[i] : "PPG \(i + 1)"
                return "\(label): \(code)"
            }
        case .imu:
            var lines = ["accel: " + row.prefix(3).map { "\($0)" }.joined(separator: ", ") + " mg"]
            if row.count >= 6 {
                lines.append("gyro: " + row[3..<6].map { String(format: "%.1f", Double($0) / 10) }.joined(separator: ", ") + " °/s")
            }
            return lines
        case .temp:
            return Argusis.decodeTemps(row).enumerated().map { i, value in
                let label = i < Argusis.tempChannels.count ? Argusis.tempChannels[i] : "Source \(i + 1)"
                return "\(label): " + (value.map { String(format: "%.2f °C", $0) } ?? "unavailable")
            }
        case .battery:
            guard let battery = try? Argusis.decodeBattery(row) else { return [] }
            return [
                "Status: \(battery.statusDescription) · level: \(battery.percent.map { "\($0)%" } ?? "unknown")",
                "Charger input: \(battery.chargerInput ? "yes" : "no") · \(battery.chgDtlsText)",
            ]
        case .spectral:
            guard let reading = try? Argusis.decodeSpectral(row) else { return [] }
            var flags = [String(format: "gain %gx", reading.gain)]
            if reading.ledOn { flags.append("LED on") }
            if reading.fast { flags.append("fast mode") }
            if reading.saturated { flags.append("SATURATED") }
            let measured = Set(reading.measuredBands().map(\.name))
            let bands = reading.bands.filter { measured.contains($0.name) }.map { "\($0.name) \($0.counts)" }
            return [flags.joined(separator: " · "),
                    bands.joined(separator: "  "),
                    "VIS \(reading.vis)  FD \(reading.fd)"]
        case .mic:
            return ["Last sample: \(row[0])"]
        case .bioz:
            return ["I/Q: " + row.map(String.init).joined(separator: ", ")]
        }
    }
}

/// "Loss check: 0.0000% of 123,456 samples · passed" for the last recording (APP-3).
struct LossReportLine: View {
    let report: LossReport

    var body: some View {
        if let loss = report.lossPercent, let passed = report.passed {
            Label("Loss check: \(String(format: "%.4f", loss))% of \(report.receivedSamples.formatted()) samples · \(passed ? "passed" : "failed")",
                  systemImage: passed ? "checkmark.seal" : "xmark.seal")
                .font(.caption)
                .foregroundStyle(passed ? .green : .red)
        } else {
            Text("Loss check: no samples received")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
