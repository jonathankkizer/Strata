import Foundation

/// How fast a transfer is going, measured over its last few seconds.
///
/// A window rather than an average since the start, so it follows a connection that
/// speeds up or stalls; and a few seconds long, because uploads report a block at a time
/// and anything shorter would jump about.
struct TransferRate {
    private static let window: TimeInterval = 8
    /// Less than this and the figure is mostly noise.
    private static let minimumSpan: TimeInterval = 1.5

    private var samples: [(time: Date, bytes: Int64)] = []

    mutating func record(_ bytes: Int64, at time: Date = Date()) {
        // Going backwards means a fresh attempt.
        if let last = samples.last, bytes < last.bytes { samples = [] }
        samples.append((time, bytes))
        // Keep one from before the window, so there's always a full window to measure.
        while samples.count > 2, time.timeIntervalSince(samples[1].time) >= Self.window { samples.removeFirst() }
    }

    mutating func reset() { samples = [] }

    /// Nil until there's enough to go on.
    func bytesPerSecond(at now: Date = Date()) -> Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let span = now.timeIntervalSince(first.time)
        guard span >= Self.minimumSpan, last.bytes > first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / span
    }

    /// "24.3 MB/s, about 2 minutes left", or nil until there's enough to go on.
    func summary(remaining: Int64, at now: Date = Date()) -> String? {
        guard let rate = bytesPerSecond(at: now), rate >= 1 else { return nil }
        let speed = ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/s"
        let seconds = Double(max(remaining, 0)) / rate
        // Past a day it's a guess about tomorrow's connection.
        guard seconds >= 1, seconds < 86_400 else { return speed }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.maximumUnitCount = 1
        guard let left = formatter.string(from: seconds) else { return speed }
        return String(localized: "\(speed), about \(left) left")
    }
}
