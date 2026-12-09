import ArgusisCore
import SwiftUI

/// Debug screen for the Local Buffer. Shown only when the Debugging toggle is on.
enum BufferScreen {
    static let enabledKey = "showBufferScreen"
}

/// One row per segment file: where it came from, what it holds, and whether it reads back.
struct BufferView: View {
    @State private var rows: [SegmentRow] = []
    @State private var reports: [(name: String, report: LossReport)] = []

    var body: some View {
        List {
            if !reports.isEmpty {
                Section("Loss checks") {
                    ForEach(reports, id: \.name) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.name).font(.headline)
                            LabeledContent("Received", value: entry.report.receivedSamples.formatted())
                            LabeledContent("Missing", value: entry.report.missingSamples.formatted())
                            LossReportLine(report: entry.report)
                        }
                        .font(.caption)
                    }
                }
            }
            if rows.isEmpty {
                Text("No segments saved yet")
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.name).font(.headline)
                    LabeledContent("Patch", value: row.patchID)
                        .font(.caption2)
                    LabeledContent("Format", value: row.format)
                    LabeledContent("Channels", value: row.channels.isEmpty ? "–" : row.channels.joined(separator: ", "))
                    LabeledContent("Packets", value: row.packets.map(String.init) ?? "–")
                    LabeledContent("Checksum", value: row.checksumMatches ? "matches" : "does not match")
                        .foregroundStyle(row.checksumMatches ? Color.primary : Color.red)
                    LabeledContent("Decodes", value: row.decodeError ?? "yes")
                        .foregroundStyle(row.decodeError == nil ? Color.primary : Color.red)
                }
                .font(.caption)
            }
        }
        .navigationTitle("Buffer")
        .task { reload() }
        .refreshable { reload() }
    }

    private func reload() {
        rows = SegmentInspector.rows()
        reports = SegmentStore.reportURLs().compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let report = try? JSONDecoder().decode(LossReport.self, from: data) else { return nil }
            return (url.lastPathComponent, report)
        }
    }
}
