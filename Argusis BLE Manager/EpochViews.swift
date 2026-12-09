import SwiftUI
import CoreBluetooth

/// "Started 10:42:13 · 00:05:21", ticking every second while running.
struct StartedLine: View {
    let startedAt: Date
    let isRunning: Bool

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            let elapsed = (isRunning ? context.date : startedAt).timeIntervalSince(startedAt)
            Text("Started \(startedAt.formatted(date: .omitted, time: .standard)) · \(Duration.seconds(max(elapsed, 0)).formatted(.time(pattern: .hourMinuteSecond)))")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// The five most recent epochs, newest first, with a link to all of them.
struct RecentEpochsSection: View {
    let recorder: ArgusisRecorder

    var body: some View {
        Section {
            EpochHeaderRow()
            if recorder.epochs.isEmpty {
                Text("The first epoch completes \(Int(EpochAccumulator.lengthSeconds)) s after the start.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(recorder.epochs.suffix(5).reversed()) { epoch in
                EpochRow(epoch: epoch)
            }
            NavigationLink("View All", value: Route.epochs(recorder.session.peripheral.identifier))
                .disabled(recorder.epochs.isEmpty)
        } header: {
            Text("Recent Epochs · \(recorder.session.name)")
        }
    }
}

struct EpochHeaderRow: View {
    var body: some View {
        HStack {
            Text("Epoch").frame(maxWidth: .infinity, alignment: .leading)
            Text("Start").frame(maxWidth: .infinity, alignment: .leading)
            Text("Stage").frame(width: 70, alignment: .leading)
        }
        .font(.caption.bold())
        .foregroundStyle(.secondary)
    }
}

struct EpochRow: View {
    let epoch: SleepEpoch

    var body: some View {
        HStack {
            Text(epoch.name).frame(maxWidth: .infinity, alignment: .leading)
            Text(epoch.start.formatted(date: .omitted, time: .standard))
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            StageBadge(stage: epoch.stage).frame(width: 70, alignment: .leading)
        }
        .font(.subheadline)
    }
}

struct StageBadge: View {
    let stage: SleepStage

    var body: some View {
        Text(stage.rawValue)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(stage.color.opacity(0.2), in: Capsule())
            .foregroundStyle(stage.color)
    }
}

/// Every epoch of the recording, with a per-stage summary and the features behind each stage.
struct EpochListView: View {
    let recorder: ArgusisRecorder

    var body: some View {
        List {
            Section("Summary") {
                ForEach(SleepStage.allCases, id: \.self) { stage in
                    let count = recorder.epochs.filter { $0.stage == stage }.count
                    LabeledContent {
                        Text("\(count) epochs · \(Duration.seconds(Double(count) * EpochAccumulator.lengthSeconds).formatted(.time(pattern: .hourMinuteSecond)))")
                            .monospacedDigit()
                    } label: {
                        StageBadge(stage: stage)
                    }
                }
            }

            Section {
                EpochHeaderRow()
                ForEach(recorder.epochs.reversed()) { epoch in
                    VStack(alignment: .leading, spacing: 2) {
                        EpochRow(epoch: epoch)
                        Text(featureText(epoch))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("All Epochs (\(recorder.epochs.count))")
            } footer: {
                Text("Stages are a placeholder classification from EEG amplitude and frequency and head motion.")
            }
        }
        .navigationTitle("Epochs · \(recorder.session.name)")
    }

    private func featureText(_ epoch: SleepEpoch) -> String {
        let eeg = epoch.eegRMSuV.map { String(format: "EEG %.1f µV", $0) } ?? "EEG –"
        let freq = epoch.eegFrequencyHz.map { String(format: "~%.1f Hz", $0) } ?? "–"
        let motion = epoch.motionMg.map { String(format: "motion %.1f mg", $0) } ?? "motion –"
        return "\(eeg) · \(freq) · \(motion)"
    }
}
