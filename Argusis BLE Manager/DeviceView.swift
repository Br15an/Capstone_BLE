import SwiftUI
import CoreBluetooth

/// "Advanced" view for a single device: services, characteristics, subscriptions and received data.
struct DeviceView: View {
    let ble: BLEManager
    let device: DiscoveredDevice
    @AppStorage(BLEManager.logReceivedDataKey) private var logReceivedData = false

    private var session: PeripheralSession? {
        ble.sessions[device.id]
    }

    private var state: ConnectionState {
        ble.state(for: device.id)
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Status", value: state.rawValue)
                if state != .disconnected {
                    Button("Disconnect", role: .destructive) { ble.disconnect(device.id) }
                } else {
                    Button("Connect") { ble.connect(device) }
                }
                if let error = session?.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            }

            if let session {
                ForEach(session.services, id: \.uuid) { service in
                    Section(service.uuid.friendlyName) {
                        ForEach(session.characteristics[service.uuid] ?? [], id: \.uuid) { characteristic in
                            CharacteristicRow(session: session, characteristic: characteristic)
                        }
                    }
                }

                Section {
                    ForEach(session.log) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(entry.date.formatted(date: .omitted, time: .standard)) · \(entry.characteristic.friendlyName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(entry.hex).font(.caption.monospaced())
                            if let text = entry.utf8, !text.isEmpty {
                                Text("\"\(text)\"").font(.caption)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Received Data (\(session.log.count))")
                        Spacer()
                        Button("Clear") { session.clearLog() }
                            .font(.caption)
                    }
                } footer: {
                    if !logReceivedData {
                        Text("Only reads are shown. Turn on \"Log received data\" in Connect a Patch › Settings to also log notifications.")
                    }
                }
            }
        }
        .navigationTitle(device.name)
    }
}

struct CharacteristicRow: View {
    let session: PeripheralSession
    let characteristic: CBCharacteristic

    private var canSubscribe: Bool {
        characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(characteristic.uuid.friendlyName).font(.subheadline)
            Text(characteristic.properties.summary)
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let value = session.latestValues[characteristic.uuid] {
                Text(value.hex).font(.caption.monospaced())
            }

            HStack {
                if canSubscribe {
                    Button(session.subscribed.contains(characteristic.uuid) ? "Unsubscribe" : "Subscribe") {
                        session.toggleSubscription(characteristic)
                    }
                }
                if characteristic.properties.contains(.read) {
                    Button("Read") { session.read(characteristic) }
                }
            }
            .buttonStyle(.bordered)
            .font(.caption)
            .disabled(session.state != .connected)
        }
    }
}
