import Foundation
import CoreBluetooth
import Observation
#if canImport(UIKit)
import UIKit
#endif

extension Argus {
    static let dataCBUUID = CBUUID(string: dataUUID)
    static let ctrlCBUUID = CBUUID(string: ctrlUUID)
}

/// One point of a live plot.
struct PlotSample: Identifiable {
    let id: Int
    let channel: String
    let t: Double       // seconds since the recording started (device clock)
    let value: Double
}

/// Per-stream statistics and recent data, published to the UI a few times a second.
struct StreamSnapshot: Identifiable {
    let stream: Argus.Stream
    var id: UInt8 { stream.rawValue }
    var packets: Int
    var frames: Int
    var channels: Int
    var seqGaps: Int
    var lostPackets: Int
    var droppedFlags: Int
    var timeGaps: Int
    var measuredRateHz: Double
    var nominalRateHz: Double?
    /// The most recent frame, raw values.
    var latest: [Int]
    var plot: [PlotSample]

    var hasGaps: Bool { seqGaps > 0 || droppedFlags > 0 || timeGaps > 0 }
}

enum RecorderError: LocalizedError {
    case missingCharacteristic(String)
    case timeout(String)
    case status(String, String)
    case write(String)
    case disconnected
    case busy
    case recording

    var errorDescription: String? {
        switch self {
        case .missingCharacteristic(let name): "\(name) characteristic not found"
        case .timeout(let what): "\(what) timed out"
        case .status(let cmd, let text): "\(cmd) failed: \(text)"
        case .write(let message): "Write failed: \(message)"
        case .disconnected: "Disconnected"
        case .busy: "Another command is in progress"
        case .recording: "Stop recording before changing the montage"
        }
    }
}

/// Streams from one Argusis patch following BLE_PROTOCOL.md's suggested app flow,
/// decodes every Data packet, and groups the recording into 30-second sleep epochs.
@MainActor
@Observable
final class ArgusRecorder {
    enum Phase: Equatable {
        case idle
        case starting(String)
        case streaming
        case stopping
        case failed(String)
    }

    let session: PeripheralSession
    private(set) var phase: Phase = .idle
    private(set) var montage: Argus.Montage?
    private(set) var streamDescs: [Argus.StreamDesc] = []
    /// Host microseconds minus device microseconds, from SET_TIME.
    private(set) var clockOffsetUs: Int64?
    private(set) var snapshots: [StreamSnapshot] = []
    private(set) var malformedPackets = 0
    /// When streaming began (host clock).
    private(set) var startedAt: Date?
    /// Finished epochs, oldest first.
    private(set) var epochs: [SleepEpoch] = []
    /// Latest BATTERY frame on this connection, recording or not.
    private(set) var latestBattery: Argus.BatteryReading?
    /// True while battery monitoring is being set up after connecting; Start waits for it.
    private(set) var isPreparing = false

    // Live plot settings.
    private let plotWindowS = 5.0
    private let maxPlotPoints = 400

    @ObservationIgnored private var states: [Argus.Stream: StreamState] = [:]
    @ObservationIgnored private var acceptingData = false
    @ObservationIgnored private var startDeviceUs: UInt64 = 0
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var malformedCount = 0
    @ObservationIgnored private var pendingCommand: PendingCommand?
    @ObservationIgnored private var pendingNotify: PendingNotify?
    @ObservationIgnored private var epochAccumulator = EpochAccumulator()
    @ObservationIgnored private var epochStart: Date?
    @ObservationIgnored private var monitoringStarted = false
    /// EEG gains from the montage read at Start, used for every sample.
    @ObservationIgnored private var gains: [Int] = [2]
    /// Set while the Record screen is showing; snapshots are only built then.
    @ObservationIgnored var isDisplayed = false {
        didSet {
            // Catch up straight away instead of waiting for the next publish tick.
            if isDisplayed && !oldValue && publishTask != nil { publish() }
        }
    }
    /// Streams the patch has on by default, which Start turns back on. Nil until battery
    /// monitoring has switched them off (or if that failed).
    @ObservationIgnored private var defaultStreamMask: UInt16?
    private static let batteryBit = UInt16(1) << UInt16(Argus.Stream.battery.rawValue)

    private struct PendingCommand {
        let opcode: UInt8
        let continuation: CheckedContinuation<Argus.ControlResponse, Error>
        let timer: Task<Void, Never>
    }

    private struct PendingNotify {
        let uuid: CBUUID
        let enabled: Bool
        let continuation: CheckedContinuation<Void, Error>
        let timer: Task<Void, Never>
    }

    init(session: PeripheralSession) {
        self.session = session
        session.observer = self
    }

    /// True once the Argus Data and Control characteristics have been discovered.
    var hasArgusService: Bool {
        session.characteristic(Argus.dataCBUUID) != nil && session.characteristic(Argus.ctrlCBUUID) != nil
    }

    var isActive: Bool {
        switch phase {
        case .starting, .streaming, .stopping: true
        case .idle, .failed: false
        }
    }

    var canStart: Bool {
        session.state == .connected && hasArgusService && !isActive && !isPreparing
    }

    // MARK: - Battery monitoring

    /// Turns every stream except BATTERY off, so a connected patch reports its battery
    /// without streaming sensor data. Called once per connection, when the Argus service appears.
    func startMonitoring() {
        guard !monitoringStarted, hasArgusService, !isActive else { return }
        monitoringStarted = true
        isPreparing = true
        Task {
            defer { isPreparing = false }
            do {
                try await subscribeControl()
                guard let data = session.characteristic(Argus.dataCBUUID) else { return }
                // Subscribing to Data starts the patch's default streams; note which they
                // are so Start can turn them back on, then stop all but BATTERY.
                try await setNotify(true, for: data)
                let descs = Argus.decodeStreamDescs(try await send(.getStreams).payload)
                var mask: UInt16 = 0
                for desc in descs where desc.enabled && desc.stream < 16 {
                    mask |= 1 << UInt16(desc.stream)
                }
                defaultStreamMask = mask | Self.batteryBit
                if mask & Self.batteryBit == 0 {
                    try await sendStreamMask(.start, Self.batteryBit)
                }
                try await sendStreamMask(.stop, ~Self.batteryBit)
            } catch {
                // Not fatal: Start falls back to subscribing to Data as before.
                defaultStreamMask = nil
            }
        }
    }

    /// START or STOP with a u16 stream bitmask.
    private func sendStreamMask(_ cmd: Argus.Cmd, _ mask: UInt16) async throws {
        var payload = Data()
        payload.appendLE(mask)
        _ = try await send(cmd, payload: payload)
    }

    // MARK: - Start / stop

    func start() {
        guard canStart else { return }
        Task { await runStart() }
    }

    func stop() {
        guard phase == .streaming else { return }
        phase = .stopping
        acceptingData = false
        Task {
            if defaultStreamMask != nil {
                // Back to battery-only monitoring; unsubscribe only if that fails.
                do {
                    try await sendStreamMask(.stop, ~Self.batteryBit)
                } catch {
                    defaultStreamMask = nil
                }
            }
            if defaultStreamMask == nil, let data = session.characteristic(Argus.dataCBUUID) {
                try? await setNotify(false, for: data)
            }
            finishRecording()
            phase = .idle
        }
    }

    private func runStart() async {
        resetStatistics()
        do {
            guard let ctrl = session.characteristic(Argus.ctrlCBUUID) else {
                throw RecorderError.missingCharacteristic("Control")
            }
            guard let data = session.characteristic(Argus.dataCBUUID) else {
                throw RecorderError.missingCharacteristic("Data")
            }

            phase = .starting("Subscribing to Control…")
            try await setNotify(true, for: ctrl)

            // SET_TIME: the device echoes its own clock; use the midpoint of the round trip.
            phase = .starting("Syncing clock…")
            let hostBefore = Self.hostMicros()
            var payload = Data()
            payload.appendLE(hostBefore)
            let timeResponse = try await send(.setTime, payload: payload)
            let hostAfter = Self.hostMicros()
            var reader = ByteReader(timeResponse.payload)
            let deviceUs = try reader.read(UInt64.self)
            let hostMid = hostBefore / 2 + hostAfter / 2
            clockOffsetUs = Int64(bitPattern: hostMid) - Int64(bitPattern: deviceUs)
            startDeviceUs = deviceUs

            phase = .starting("Reading montage…")
            montage = try Argus.Montage.decode(try await send(.getMontage).payload)
            gains = montage?.gains() ?? [2]

            // Subscribing to Data is what starts the sensors sending. With battery monitoring
            // Data is already subscribed, so START turns the default streams back on instead.
            phase = .starting("Starting streams…")
            epochAccumulator = EpochAccumulator()
            epochStart = .now
            acceptingData = true
            try await setNotify(true, for: data)
            if let mask = defaultStreamMask {
                try await sendStreamMask(.start, mask)
            }

            phase = .starting("Reading streams…")
            streamDescs = Argus.decodeStreamDescs(try await send(.getStreams).payload)

            startedAt = epochStart
            phase = .streaming
            startPublishing()
        } catch {
            acceptingData = false
            finishRecording()
            phase = .failed(error.localizedDescription)
        }
    }

    private func resetStatistics() {
        states = [:]
        snapshots = []
        malformedCount = 0
        malformedPackets = 0
        montage = nil
        streamDescs = []
        clockOffsetUs = nil
        startedAt = nil
        epochs = []
        epochStart = nil
    }

    /// Stops publishing. A partly filled epoch is discarded.
    private func finishRecording() {
        publishTask?.cancel()
        publishTask = nil
        publish()
        epochStart = nil
    }

    /// Closes the epoch in progress once it is 30 s old (host clock).
    private func rollEpochIfDue(now: Date) {
        guard let start = epochStart, now.timeIntervalSince(start) >= EpochAccumulator.lengthSeconds else { return }
        epochs.append(epochAccumulator.finish(number: epochs.count + 1, start: start))
        epochAccumulator = EpochAccumulator()
        epochStart = start.addingTimeInterval(EpochAccumulator.lengthSeconds)
    }

    // MARK: - Control commands

    /// Sends one command and waits for its response, matched by opcode.
    private func send(_ cmd: Argus.Cmd, payload: Data = Data(), timeout: Duration = .seconds(4)) async throws -> Argus.ControlResponse {
        guard let ctrl = session.characteristic(Argus.ctrlCBUUID) else {
            throw RecorderError.missingCharacteristic("Control")
        }
        guard pendingCommand == nil else { throw RecorderError.busy }
        let name = String(describing: cmd)

        // Register for the response before writing: it can arrive before the write is acknowledged.
        let response = try await withCheckedThrowingContinuation { continuation in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.finishCommand(.failure(RecorderError.timeout(name)))
            }
            pendingCommand = PendingCommand(opcode: cmd.rawValue, continuation: continuation, timer: timer)
            session.write(Argus.encodeCommand(cmd, payload: payload), to: ctrl)
        }
        guard response.status == Argus.Status.ok.rawValue else {
            var text = response.statusText
            // A rejected SET_MONTAGE carries the reason as its one payload byte.
            if cmd == .setMontage, let reason = response.payload.first {
                text += " (" + (Argus.MontageError(rawValue: Int(reason))?.text ?? "reason \(reason)") + ")"
            }
            throw RecorderError.status(name, text)
        }
        return response
    }

    // MARK: - Montage configuration

    /// Reads the montage in force on the device.
    func readMontage() async throws -> Argus.Montage {
        guard !isPreparing else { throw RecorderError.busy }
        try await subscribeControl()
        return try Argus.Montage.decode(try await send(.getMontage).payload)
    }

    /// Saves a montage on the device (kept in flash) and returns what the device then reports.
    /// Refused while recording: the recorder decodes EEG with the montage read at start.
    func writeMontage(_ montage: Argus.Montage) async throws -> Argus.Montage {
        guard !isActive else { throw RecorderError.recording }
        guard !isPreparing else { throw RecorderError.busy }
        try await subscribeControl()
        _ = try await send(.setMontage, payload: montage.encode(), timeout: .seconds(6))
        return try Argus.Montage.decode(try await send(.getMontage).payload)
    }

    /// Control responses only arrive once Control is notifying.
    private func subscribeControl() async throws {
        guard let ctrl = session.characteristic(Argus.ctrlCBUUID) else {
            throw RecorderError.missingCharacteristic("Control")
        }
        try await setNotify(true, for: ctrl)
    }

    private func finishCommand(_ result: Result<Argus.ControlResponse, Error>) {
        guard let pending = pendingCommand else { return }
        pendingCommand = nil
        pending.timer.cancel()
        pending.continuation.resume(with: result)
    }

    /// Enables or disables notifications and waits for the peripheral to confirm.
    private func setNotify(_ enabled: Bool, for characteristic: CBCharacteristic, timeout: Duration = .seconds(4)) async throws {
        if characteristic.isNotifying == enabled { return }
        let uuid = characteristic.uuid
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.finishNotify(.failure(RecorderError.timeout("Subscribing")))
            }
            pendingNotify = PendingNotify(uuid: uuid, enabled: enabled, continuation: continuation, timer: timer)
            session.setNotify(enabled, for: characteristic)
        }
    }

    private func finishNotify(_ result: Result<Void, Error>) {
        guard let pending = pendingNotify else { return }
        pendingNotify = nil
        pending.timer.cancel()
        pending.continuation.resume(with: result)
    }

    // MARK: - Data packets

    private func handleData(_ data: Data) {
        // Outside a recording only BATTERY frames matter; skip anything else before decoding
        // (byte 0 is the stream id).
        guard acceptingData || data.first == Argus.Stream.battery.rawValue else { return }
        guard let packet = Argus.decodePacket(data), let kind = packet.kind else {
            if acceptingData { malformedCount += 1 }
            return
        }
        if kind == .battery, packet.channels > 0,
           let reading = try? Argus.decodeBattery(packet.row(packet.frames - 1)),
           reading != latestBattery {
            latestBattery = reading
        }
        guard acceptingData else { return }
        // Also roll epochs here: in the background the app only runs when BLE data
        // wakes it, so the publish loop's timer can't be relied on.
        rollEpochIfDue(now: .now)
        let state = states[kind] ?? {
            let new = StreamState(stream: kind, baseUs: startDeviceUs)
            states[kind] = new
            return new
        }()

        let tDev = state.unwrapper(packet.tUs)
        // The header carries whole microseconds; snap the microphone to its real rate.
        let periodUs = kind == .mic
            ? 1e6 / Double(Argus.micRateHz(periodUs: packet.periodUs))
            : Double(packet.periodUs)

        // Gap detection, as "Finding gaps" in BLE_PROTOCOL.md describes.
        var gap = false
        if let lastSeq = state.lastSeq {
            let expected = lastSeq &+ 1
            if packet.seq != expected {
                state.seqGaps += 1
                state.lostPackets += Int(packet.seq &- expected)
                gap = true
            }
        }
        if packet.droppedBefore {
            state.droppedFlags += 1
            gap = true
        }
        if !gap, let expected = state.nextExpectedUs, periodUs > 0,
           Double(tDev) - Double(expected) > 3 * periodUs {
            state.timeGaps += 1
            gap = true
        }
        state.lastSeq = packet.seq
        state.nextExpectedUs = tDev + UInt64(Double(packet.frames) * periodUs)

        state.packets += 1
        state.frames += packet.frames
        state.channels = packet.channels
        guard packet.channels > 0 else { return }
        // A slice shares the packet's storage; it's only copied when published.
        state.latest = packet.row(packet.frames - 1)

        let rateHz = periodUs > 0 ? 1e6 / periodUs : 1
        let plotStep = max(1, Int(rateHz * plotWindowS / Double(maxPlotPoints)))
        let startS = Double(startDeviceUs) / 1e6
        let plotChannels = Self.plotChannelCount(kind, channels: packet.channels)
        if plotChannels > 0 {
            // Room for one plot window at this rate and decimation, plus a little slack.
            let capacity = min(Int((rateHz * plotWindowS / Double(plotStep)).rounded(.up)) + 2, 4 * maxPlotPoints)
            if state.plot.count != plotChannels || state.plot.first?.capacity != capacity {
                state.plot = Array(repeating: PlotRing(capacity: capacity), count: plotChannels)
            }
        }

        for f in 0..<packet.frames {
            let row = packet.row(f)

            // Live plot, decimated: count first, so skipped frames cost nothing.
            if plotChannels > 0 {
                state.plotCounter += 1
                if state.plotCounter >= plotStep {
                    state.plotCounter = 0
                    let t = (Double(tDev) + Double(f) * periodUs) / 1e6 - startS
                    appendPlotPoint(kind, row: row, t: t, to: state)
                }
            }

            // Epoch features.
            if kind == .eeg, let code = row.first {
                epochAccumulator.addEEG(Argus.eegCodeToUV(code, gain: Double(gains[0])), rateHz: rateHz)
            } else if kind == .imu, row.count >= 3 {
                let base = row.startIndex
                epochAccumulator.addAcceleration(x: Double(row[base]), y: Double(row[base + 1]), z: Double(row[base + 2]))
            }
        }

        // Keep only the plot window.
        if let lastT = state.plot.first?.last?.t {
            let cutoff = lastT - plotWindowS
            for i in state.plot.indices {
                state.plot[i].dropOlder(than: cutoff)
            }
        }
    }

    /// How many channels of a stream are plotted: EEG and PPG all, IMU the accelerometer only.
    private static func plotChannelCount(_ kind: Argus.Stream, channels: Int) -> Int {
        switch kind {
        case .eeg, .ppg: channels
        case .imu: min(channels, 3)     // accelerometer, milli-g
        default: 0
        }
    }

    /// Adds one frame's plotted values, converting EEG codes to microvolts.
    private func appendPlotPoint(_ kind: Argus.Stream, row: ArraySlice<Int>, t: Double, to state: StreamState) {
        for i in state.plot.indices {
            let code = row[row.startIndex + i]
            let value = kind == .eeg
                ? Argus.eegCodeToUV(code, gain: Double(gains[min(i, gains.count - 1)]))
                : Double(code)
            state.plot[i].append((t, value))
        }
    }

    func plotLabels(for kind: Argus.Stream, count: Int) -> [String] {
        let labels: [String]
        switch kind {
        case .eeg: labels = montage?.channelLabels() ?? []
        case .ppg: labels = ["IR", "Red"]
        case .imu: labels = ["ax", "ay", "az"]
        default: labels = []
        }
        return (0..<count).map { $0 < labels.count ? labels[$0] : "ch\($0 + 1)" }
    }

    // MARK: - Publishing

    private func startPublishing() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Snapshots (stats, charts) are only built while the Record screen is showing
                // and the app is in the foreground; epochs keep closing regardless.
                if isDisplayed && !Self.isInBackground {
                    publish()
                }
                rollEpochIfDue(now: .now)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func publish() {
        let now = Date()
        malformedPackets = malformedCount
        snapshots = states.values
            .sorted { $0.stream.rawValue < $1.stream.rawValue }
            .map { state in
                state.rateHistory.append((now, state.frames))
                while state.rateHistory.count > 1, now.timeIntervalSince(state.rateHistory[0].time) > 2 {
                    state.rateHistory.removeFirst()
                }
                let oldest = state.rateHistory[0]
                let dt = now.timeIntervalSince(oldest.time)
                let measured = dt > 0.5 ? Double(state.frames - oldest.frames) / dt : 0

                // EEG and PPG carry large DC offsets, so plot them with the window mean removed.
                let removeMean = state.stream == .eeg || state.stream == .ppg
                let labels = plotLabels(for: state.stream, count: state.plot.count)
                var samples: [PlotSample] = []
                samples.reserveCapacity(state.plot.reduce(0) { $0 + $1.count })
                for (i, ring) in state.plot.enumerated() {
                    var mean = 0.0
                    if removeMean && !ring.isEmpty {
                        var sum = 0.0
                        ring.forEach { sum += $0.v }
                        mean = sum / Double(ring.count)
                    }
                    ring.forEach { point in
                        samples.append(PlotSample(id: samples.count, channel: labels[i], t: point.t, value: point.v - mean))
                    }
                }

                return StreamSnapshot(
                    stream: state.stream,
                    packets: state.packets,
                    frames: state.frames,
                    channels: state.channels,
                    seqGaps: state.seqGaps,
                    lostPackets: state.lostPackets,
                    droppedFlags: state.droppedFlags,
                    timeGaps: state.timeGaps,
                    measuredRateHz: measured,
                    nominalRateHz: streamDescs.first { $0.stream == Int(state.stream.rawValue) }?.rateHz,
                    latest: Array(state.latest),
                    plot: samples)
            }
    }

    private static var isInBackground: Bool {
        #if canImport(UIKit)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    private static func hostMicros() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1e6)
    }
}

// MARK: - PeripheralSessionObserver

extension ArgusRecorder: PeripheralSessionObserver {
    func session(_ session: PeripheralSession, didReceive data: Data, from characteristic: CBUUID) {
        if characteristic == Argus.dataCBUUID {
            handleData(data)
        } else if characteristic == Argus.ctrlCBUUID,
                  let response = Argus.decodeControlResponse(data),
                  response.opcode == pendingCommand?.opcode {
            finishCommand(.success(response))
        }
    }

    func session(_ session: PeripheralSession, didUpdateNotifying isNotifying: Bool, for characteristic: CBUUID, error: String?) {
        guard let pending = pendingNotify, pending.uuid == characteristic else { return }
        if let error {
            finishNotify(.failure(RecorderError.write(error)))
        } else if isNotifying == pending.enabled {
            finishNotify(.success(()))
        }
    }

    func session(_ session: PeripheralSession, didWriteTo characteristic: CBUUID, error: String?) {
        if characteristic == Argus.ctrlCBUUID, let error {
            finishCommand(.failure(RecorderError.write(error)))
        }
    }

    func sessionDidDisconnect(_ session: PeripheralSession) {
        finishCommand(.failure(RecorderError.disconnected))
        finishNotify(.failure(RecorderError.disconnected))
        if phase == .streaming || phase == .stopping {
            acceptingData = false
            finishRecording()
            phase = .failed("Disconnected while streaming")
        }
    }
}

// MARK: - Internal state

/// Mutable per-stream state. Not observed directly; `publish()` copies it into snapshots.
private final class StreamState {
    let stream: Argus.Stream
    /// One unwrapper per stream: each stream's timestamps are monotonic on their own,
    /// while streams interleave slightly out of order.
    var unwrapper: Argus.TimeUnwrapper
    var packets = 0
    var frames = 0
    var channels = 0
    var seqGaps = 0
    var lostPackets = 0
    var droppedFlags = 0
    var timeGaps = 0
    var lastSeq: UInt16?
    var nextExpectedUs: UInt64?
    var latest: ArraySlice<Int> = []
    var plot: [PlotRing] = []
    var plotCounter = 0
    var rateHistory: [(time: Date, frames: Int)] = []

    init(stream: Argus.Stream, baseUs: UInt64) {
        self.stream = stream
        self.unwrapper = Argus.TimeUnwrapper(baseUs: baseUs)
    }
}

/// Fixed-capacity FIFO of plot points for one channel. Dropping old points moves an index
/// instead of shifting the array, so trimming the plot window is cheap on every packet.
private struct PlotRing {
    typealias Point = (t: Double, v: Double)

    private var storage: [Point]
    private var head = 0            // index of the oldest point
    private(set) var count = 0

    init(capacity: Int) {
        storage = Array(repeating: (t: 0, v: 0), count: max(capacity, 1))
    }

    var capacity: Int { storage.count }
    var isEmpty: Bool { count == 0 }
    var last: Point? { count > 0 ? storage[(head + count - 1) % storage.count] : nil }

    /// Appends a point, overwriting the oldest when full.
    mutating func append(_ point: Point) {
        if count == storage.count {
            storage[head] = point
            head = (head + 1) % storage.count
        } else {
            storage[(head + count) % storage.count] = point
            count += 1
        }
    }

    /// Drops points older than `cutoff`. Points arrive in time order, so they're all at the front.
    mutating func dropOlder(than cutoff: Double) {
        while count > 0 && storage[head].t < cutoff {
            head = (head + 1) % storage.count
            count -= 1
        }
    }

    /// Visits the points oldest first.
    func forEach(_ body: (Point) -> Void) {
        for i in 0..<count {
            body(storage[(head + i) % storage.count])
        }
    }
}

/// Keeps one recorder per connected patch, outside the view hierarchy so recording
/// continues while navigating. Observable so the home screen notices new recorders.
@MainActor
@Observable
final class RecordingManager {
    private var recorders: [UUID: ArgusRecorder] = [:]

    /// Set by the Record screen while it's showing; recorders only build snapshots then.
    @ObservationIgnored var isRecordScreenVisible = false {
        didSet {
            for recorder in recorders.values { recorder.isDisplayed = isRecordScreenVisible }
        }
    }

    /// The recorder last used for a device, even if it has since disconnected.
    func existingRecorder(for id: UUID) -> ArgusRecorder? {
        recorders[id]
    }

    func recorder(for session: PeripheralSession) -> ArgusRecorder {
        let id = session.peripheral.identifier
        if let existing = recorders[id], existing.session === session {
            return existing
        }
        // New connection (or first use): start fresh.
        let recorder = ArgusRecorder(session: session)
        recorder.isDisplayed = isRecordScreenVisible
        recorders[id] = recorder
        return recorder
    }
}
