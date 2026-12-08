import Foundation
import SwiftUI

enum SleepStage: String, CaseIterable {
    case awake = "Awake"
    case light = "Light"
    case core = "Core"
    case deep = "Deep"

    var color: Color {
        switch self {
        case .awake: .orange
        case .light: .cyan
        case .core: .blue
        case .deep: .indigo
        }
    }
}

/// One finished 30-second epoch and the features its stage was chosen from.
struct SleepEpoch: Identifiable {
    let number: Int             // 1-based
    let start: Date
    let stage: SleepStage
    let eegRMSuV: Double?       // EEG CH1 amplitude, drift removed
    let eegFrequencyHz: Double? // rough dominant EEG frequency
    let motionMg: Double?       // spread of the acceleration magnitude

    var id: Int { number }
    var name: String { "Epoch_\(number)" }
}

/// Accumulates simple features for the epoch in progress and classifies it.
///
/// PLACEHOLDER: a few hand-picked thresholds, not a validated sleep-staging method.
/// - Motion (IMU): a moving head means Awake.
/// - EEG CH1: amplitude per 1 s window (so slow drift and DC offset don't count), and a
///   rough dominant frequency from the mean absolute sample-to-sample difference: for a
///   sine wave, mean|diff| / RMS = 4·√2·f / fs.
///   Fast activity → Awake, slow high-amplitude waves → Deep, theta-ish → Core, else Light.
struct EpochAccumulator {
    static let lengthSeconds: TimeInterval = 30

    // EEG CH1, current 1-second window.
    private var windowSum = 0.0
    private var windowSumSq = 0.0
    private var windowCount = 0
    // EEG CH1, whole epoch.
    private var varianceSum = 0.0
    private var windows = 0
    private var absDiffSum = 0.0
    private var diffCount = 0
    private var lastEEG: Double?
    private var eegRateHz = 0.0

    // IMU acceleration magnitude, milli-g.
    private var motionSum = 0.0
    private var motionSumSq = 0.0
    private var motionCount = 0

    mutating func addEEG(_ microvolts: Double, rateHz: Double) {
        eegRateHz = rateHz
        if let last = lastEEG {
            absDiffSum += abs(microvolts - last)
            diffCount += 1
        }
        lastEEG = microvolts

        windowSum += microvolts
        windowSumSq += microvolts * microvolts
        windowCount += 1
        if Double(windowCount) >= max(rateHz, 1) {
            let mean = windowSum / Double(windowCount)
            varianceSum += max(windowSumSq / Double(windowCount) - mean * mean, 0)
            windows += 1
            windowSum = 0
            windowSumSq = 0
            windowCount = 0
        }
    }

    mutating func addAcceleration(x: Double, y: Double, z: Double) {
        let magnitude = (x * x + y * y + z * z).squareRoot()
        motionSum += magnitude
        motionSumSq += magnitude * magnitude
        motionCount += 1
    }

    func finish(number: Int, start: Date) -> SleepEpoch {
        var rms: Double?
        var frequency: Double?
        if windows > 0 {
            let r = (varianceSum / Double(windows)).squareRoot()
            rms = r
            if diffCount > 0, r > 0 {
                frequency = (absDiffSum / Double(diffCount)) / r * eegRateHz / (4 * 2.0.squareRoot())
            }
        }
        var motion: Double?
        if motionCount > 1 {
            let mean = motionSum / Double(motionCount)
            motion = max(motionSumSq / Double(motionCount) - mean * mean, 0).squareRoot()
        }
        return SleepEpoch(number: number, start: start,
                          stage: Self.classify(rms: rms, frequency: frequency, motion: motion),
                          eegRMSuV: rms, eegFrequencyHz: frequency, motionMg: motion)
    }

    private static func classify(rms: Double?, frequency: Double?, motion: Double?) -> SleepStage {
        if let motion, motion > 20 { return .awake }
        guard let rms, let frequency else {
            // No EEG this epoch: go by motion alone.
            return motion == nil ? .awake : .light
        }
        if frequency > 13 { return .awake }
        if frequency < 4 && rms > 25 { return .deep }
        if frequency < 8 { return .core }
        return .light
    }
}
