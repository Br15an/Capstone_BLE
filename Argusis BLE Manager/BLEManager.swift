import ArgusisCore
import Foundation
import CoreBluetooth
import Observation

/// A peripheral seen during scanning.
struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var lastSeen: Date
}

/// A single value received from a characteristic (via notify/indicate or read).
struct ReceivedValue: Identifiable {
    let id = UUID()
    let characteristic: CBUUID
    let data: Data
    let date: Date

    var hex: String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    var utf8: String? {
        String(data: data, encoding: .utf8)
    }
}

enum ConnectionState: String {
    case disconnected = "Disconnected"
    case connecting = "Connecting…"
    case connected = "Connected"
}

/// Owns the central role: scanning plus connecting to any number of peripherals.
/// Each connected peripheral gets its own `PeripheralSession`, which lives here
/// (not in a view) so navigating around the app never drops a connection.
@MainActor
@Observable
final class BLEManager: NSObject {
    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var isScanning = false
    private(set) var devices: [UUID: DiscoveredDevice] = [:]
    /// Sessions keyed by peripheral identifier. Kept after disconnect so the
    /// advanced view can still show the last error and received data.
    private(set) var sessions: [UUID: PeripheralSession] = [:]
    /// Name of a device that failed to connect; the UI shows an alert and clears it.
    var failedConnectionName: String?
    /// True while `pair(names:)` is scanning and connecting.
    private(set) var isPairing = false
    /// Result of a pairing that didn't find every patch; the UI shows an alert and clears it.
    var pairingMessage: String?
    /// Called once per connection when a session's Argusis Data and Control characteristics are found.
    @ObservationIgnored var onArgusisServiceReady: ((PeripheralSession) -> Void)?

    /// UserDefaults key for the "Log received data" setting.
    static let logReceivedDataKey = "logReceivedData"
    /// Whether sessions log every notification for the Advanced page. Off by default: while
    /// recording that is hundreds of log entries a second.
    @ObservationIgnored var logsReceivedData = false {
        didSet {
            for session in sessions.values { session.logsReceivedData = logsReceivedData }
        }
    }

    private var central: CBCentralManager!
    private let connectTimeout: Duration = .seconds(10)
    private let pairTimeout: Duration = .seconds(10)

    override init() {
        super.init()
        // nil queue = delegate callbacks are delivered on the main queue.
        central = CBCentralManager(delegate: self, queue: nil)
    }

    var sortedDevices: [DiscoveredDevice] {
        devices.values.sorted { $0.rssi > $1.rssi }
    }

    func state(for id: UUID) -> ConnectionState {
        sessions[id]?.state ?? .disconnected
    }

    /// Currently connected sessions, sorted by name.
    var connectedSessions: [PeripheralSession] {
        sessions.values
            .filter { $0.state == .connected }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Scanning

    func startScan() {
        guard bluetoothState == .poweredOn else { return }
        // Keep connected devices listed; they usually stop advertising once connected.
        devices = devices.filter { state(for: $0.key) != .disconnected }
        // Allow duplicates so RSSI updates live while scanning.
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanning = true
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
    }

    // MARK: - Connection

    /// Connects and discovers services/characteristics, but does not subscribe to anything.
    func connect(_ device: DiscoveredDevice) {
        guard state(for: device.id) == .disconnected else { return }
        let session = PeripheralSession(peripheral: device.peripheral, name: device.name)
        session.onArgusisReady = { [weak self] in self?.onArgusisServiceReady?($0) }
        session.logsReceivedData = logsReceivedData
        session.state = .connecting
        sessions[device.id] = session
        central.connect(device.peripheral)

        // CoreBluetooth retries pending connections forever, so give up after the timeout.
        session.timeoutTask = Task { [weak self, weak session] in
            guard let self else { return }
            try? await Task.sleep(for: connectTimeout)
            guard !Task.isCancelled, let session, session.state == .connecting else { return }
            central.cancelPeripheralConnection(session.peripheral)
            session.handleDisconnect(error: "Connection timed out")
            failedConnectionName = session.name
        }
    }

    func disconnect(_ id: UUID) {
        guard let session = sessions[id] else { return }
        if session.state == .connecting {
            // No disconnect callback fires for a pending connection, so update state here.
            session.handleDisconnect(error: nil)
        }
        central.cancelPeripheralConnection(session.peripheral)
    }

    // MARK: - Pairing

    /// Scans for up to 10 s and connects one patch per name, strongest signal first. Patches
    /// already connected count toward their name. Stops as soon as every name has a patch;
    /// otherwise sets `pairingMessage` with how many are missing.
    func pair(names: [String]) {
        guard bluetoothState == .poweredOn, !isPairing, !names.isEmpty else { return }
        isPairing = true
        pairingMessage = nil
        startScan()
        Task { [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now + pairTimeout
            var attempted: Set<UUID> = []
            var found = 0
            while true {
                let claimed = claimPatches(for: names, excludingFailed: attempted)
                found = claimed.count
                for device in claimed where state(for: device.id) == .disconnected {
                    attempted.insert(device.id)
                    connect(device)
                }
                if found == names.count || ContinuousClock.now >= deadline || bluetoothState != .poweredOn {
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            stopScan()
            isPairing = false
            if found < names.count {
                pairingMessage = "Missing \(names.count - found) of \(names.count) patches, "
                    + "configure names in settings and check other devices in range"
            }
        }
    }

    /// True when every name has its own connected patch (two "Argusis" names need two patches).
    func isFullyPaired(names: [String]) -> Bool {
        var used: Set<UUID> = []
        for name in names {
            guard let session = connectedSessions.first(where: {
                !used.contains($0.peripheral.identifier) && PatchNames.matches($0.name, in: [name])
            }) else { return false }
            used.insert(session.peripheral.identifier)
        }
        return !names.isEmpty
    }

    /// Gives each name the strongest unclaimed device advertising it. Connected (or connecting)
    /// devices go first so they keep their place; devices this pairing already tried and that
    /// are disconnected again (connection failed) are skipped.
    private func claimPatches(for names: [String], excludingFailed attempted: Set<UUID>) -> [DiscoveredDevice] {
        let candidates = sortedDevices
            .filter { !(attempted.contains($0.id) && state(for: $0.id) == .disconnected) }
            .sorted { a, b in
                let aLinked = state(for: a.id) != .disconnected
                let bLinked = state(for: b.id) != .disconnected
                return aLinked != bLinked ? aLinked : a.rssi > b.rssi
            }
        var claimed: [DiscoveredDevice] = []
        var used: Set<UUID> = []
        for name in names {
            if let match = candidates.first(where: { !used.contains($0.id) && PatchNames.matches($0.name, in: [name]) }) {
                used.insert(match.id)
                claimed.append(match)
            }
        }
        return claimed
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        MainActor.assumeIsolated {
            bluetoothState = state
            if state != .poweredOn {
                isScanning = false
                for session in sessions.values {
                    session.handleDisconnect(error: nil)
                }
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name ?? "Unknown"
        let rssi = RSSI.intValue
        MainActor.assumeIsolated {
            // 127 is a reserved "RSSI not available" value.
            guard rssi != 127 else { return }
            devices[peripheral.identifier] = DiscoveredDevice(
                id: peripheral.identifier,
                peripheral: peripheral,
                name: name,
                rssi: rssi,
                lastSeen: .now
            )
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            sessions[peripheral.identifier]?.handleConnect()
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let message = error?.localizedDescription ?? "Failed to connect"
        MainActor.assumeIsolated {
            guard let session = sessions[peripheral.identifier] else { return }
            session.handleDisconnect(error: message)
            failedConnectionName = session.name
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            sessions[peripheral.identifier]?.handleDisconnect(error: message)
        }
    }
}

// MARK: - PeripheralSession

/// Receives protocol-level events from a session (used by the Argusis recorder).
@MainActor
protocol PeripheralSessionObserver: AnyObject {
    func session(_ session: PeripheralSession, didReceive data: Data, from characteristic: CBUUID)
    func session(_ session: PeripheralSession, didUpdateNotifying isNotifying: Bool, for characteristic: CBUUID, error: String?)
    func session(_ session: PeripheralSession, didWriteTo characteristic: CBUUID, error: String?)
    func sessionDidDisconnect(_ session: PeripheralSession)
}

/// State and GATT operations for a single peripheral connection.
@MainActor
@Observable
final class PeripheralSession: NSObject {
    let peripheral: CBPeripheral
    let name: String
    @ObservationIgnored weak var observer: (any PeripheralSessionObserver)?
    fileprivate(set) var state: ConnectionState = .disconnected
    /// Cancels a pending connection attempt that takes too long.
    @ObservationIgnored fileprivate var timeoutTask: Task<Void, Never>?
    /// Called once, when both Argusis Data and Control characteristics have been discovered.
    @ObservationIgnored fileprivate var onArgusisReady: ((PeripheralSession) -> Void)?
    @ObservationIgnored private var reportedArgusisReady = false
    /// When false, notifications skip `latestValues` and `log`; explicit reads are still recorded.
    @ObservationIgnored var logsReceivedData = false
    private(set) var services: [CBService] = []
    /// Characteristics keyed by their parent service UUID.
    private(set) var characteristics: [CBUUID: [CBCharacteristic]] = [:]
    /// UUIDs of characteristics that are currently notifying.
    private(set) var subscribed: Set<CBUUID> = []
    /// Most recent value per characteristic.
    private(set) var latestValues: [CBUUID: ReceivedValue] = [:]
    /// Rolling log of received values (newest first).
    private(set) var log: [ReceivedValue] = []
    private(set) var lastError: String?

    private let maxLogEntries = 200

    init(peripheral: CBPeripheral, name: String) {
        self.peripheral = peripheral
        self.name = name
        super.init()
        peripheral.delegate = self
    }

    func toggleSubscription(_ characteristic: CBCharacteristic) {
        peripheral.setNotifyValue(!characteristic.isNotifying, for: characteristic)
    }

    func read(_ characteristic: CBCharacteristic) {
        peripheral.readValue(for: characteristic)
    }

    func clearLog() {
        log.removeAll()
    }

    /// Finds a discovered characteristic by UUID in any service.
    func characteristic(_ uuid: CBUUID) -> CBCharacteristic? {
        for list in characteristics.values {
            if let match = list.first(where: { $0.uuid == uuid }) { return match }
        }
        return nil
    }

    func setNotify(_ enabled: Bool, for characteristic: CBCharacteristic) {
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    func write(_ data: Data, to characteristic: CBCharacteristic) {
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }

    fileprivate func handleConnect() {
        timeoutTask?.cancel()
        state = .connected
        lastError = nil
        peripheral.discoverServices(nil)
    }

    fileprivate func handleDisconnect(error: String?) {
        timeoutTask?.cancel()
        state = .disconnected
        subscribed = []
        if let error { lastError = error }
        observer?.sessionDidDisconnect(self)
    }
}

// MARK: - CBPeripheralDelegate

extension PeripheralSession: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { lastError = message }
            services = peripheral.services ?? []
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { lastError = message }
            characteristics[service.uuid] = service.characteristics ?? []
            if !reportedArgusisReady, characteristic(Argusis.dataCBUUID) != nil,
               characteristic(Argusis.ctrlCBUUID) != nil {
                reportedArgusisReady = true
                onArgusisReady?(self)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { lastError = message }
            if characteristic.isNotifying {
                subscribed.insert(characteristic.uuid)
            } else {
                subscribed.remove(characteristic.uuid)
            }
            observer?.session(self, didUpdateNotifying: characteristic.isNotifying,
                              for: characteristic.uuid, error: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { lastError = message }
            observer?.session(self, didWriteTo: characteristic.uuid, error: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { lastError = message }
            guard let data = characteristic.value else { return }
            // Logging every notification is costly while streaming, so it's a setting.
            if logsReceivedData || !characteristic.isNotifying {
                let value = ReceivedValue(characteristic: characteristic.uuid, data: data, date: .now)
                latestValues[characteristic.uuid] = value
                log.insert(value, at: 0)
                if log.count > maxLogEntries {
                    log.removeLast(log.count - maxLogEntries)
                }
            }
            observer?.session(self, didReceive: data, from: characteristic.uuid)
        }
    }
}

// MARK: - Helpers

extension CBManagerState {
    var description: String {
        switch self {
        case .poweredOn: "Powered On"
        case .poweredOff: "Powered Off"
        case .unauthorized: "Unauthorized"
        case .unsupported: "Unsupported"
        case .resetting: "Resetting"
        case .unknown: "Unknown"
        @unknown default: "Unknown"
        }
    }
}

extension CBCharacteristicProperties {
    /// Short human-readable list of the characteristic's capabilities.
    var summary: String {
        var parts: [String] = []
        if contains(.read) { parts.append("Read") }
        if contains(.write) { parts.append("Write") }
        if contains(.writeWithoutResponse) { parts.append("WriteNR") }
        if contains(.notify) { parts.append("Notify") }
        if contains(.indicate) { parts.append("Indicate") }
        return parts.joined(separator: " · ")
    }
}

extension CBUUID {
    /// Friendly names for a few common Nordic / standard UUIDs.
    var friendlyName: String {
        switch uuidString.uppercased() {
        case "6E400001-B5A3-F393-E0A9-E50E24DCCA9E": "Nordic UART Service"
        case "6E400002-B5A3-F393-E0A9-E50E24DCCA9E": "NUS RX (write)"
        case "6E400003-B5A3-F393-E0A9-E50E24DCCA9E": "NUS TX (notify)"
        case "00001523-1212-EFDE-1523-785FEABCD123": "Nordic LED Button Service"
        case "00001524-1212-EFDE-1523-785FEABCD123": "LBS Button"
        case "00001525-1212-EFDE-1523-785FEABCD123": "LBS LED"
        default: description
        }
    }
}
