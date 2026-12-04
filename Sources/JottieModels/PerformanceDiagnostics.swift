import Foundation
import os

public struct WorkQueueMetrics: Codable, Sendable {
    public var sampledJobs: Int
    public var states: [String: Int]
    public var phases: [String: Int]
    public var failures: [String: Int]
    public var expiredLeases: Int
    public var durationMilliseconds: [String: [Double]]
    public var validationRejections: [String: Int]
    public init(sampledJobs: Int, states: [String: Int], phases: [String: Int], failures: [String: Int], expiredLeases: Int, durationMilliseconds: [String: [Double]], validationRejections: [String: Int] = [:]) {
        self.sampledJobs = sampledJobs; self.states = states; self.phases = phases; self.failures = failures
        self.expiredLeases = expiredLeases; self.durationMilliseconds = durationMilliseconds
        self.validationRejections = validationRejections
    }
}

/// Local, bounded, content-free measurements. No upload or permanent identifier.
public final class PerformanceDiagnostics: @unchecked Sendable {
    public enum Operation: String, Codable, Sendable, CaseIterable {
        case meetingRead, meetingScan, projectionReconcile, projectionRebuild, browse, searchFallback
        case lockWait, lockHeld, voiceReevaluation, voiceCacheHit, directoryOpen, directorySnapshot
        case canonicalCommit, projectionWrite, overviewDecode, catalogQuery, voiceScoring
        case overviewReload, speakerAssignment, detailLoad, projectionUnavailable, projectionStale, projectionSQLFailure
        case modelValidationFailure, identityInference, transcriptPreparation, summaryGeneration
    }
    public struct Sample: Codable, Sendable {
        public var operation: Operation
        public var milliseconds: Double
        public var count: Int
    }
    public struct Metric: Codable, Sendable {
        public var count: Int
        public var totalMilliseconds: Double
        public var maximumMilliseconds: Double
        public var recentP50: Double
        public var recentP95: Double
        public var recentP99: Double
    }
    public struct Snapshot: Codable, Sendable {
        public var schemaVersion = 1
        public var operatingSystem: String
        public var appVersion: String
        public var build: String
        public var metrics: [String: Metric]
        public var samples: [Sample]
        public var counts: [String: Int]
        public var work: WorkQueueMetrics?
    }
    public static let shared = PerformanceDiagnostics()
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var counts: [String: Int] = [:]
    private var durations: [String: [Double]] = [:]
    private var totals: [String: Double] = [:]
    private var maxima: [String: Double] = [:]
    private let signposter = OSSignposter(subsystem: "com.gravyraveydavey.jottie", category: "Performance")
    public init() {}

    public struct Interval: Sendable {
        fileprivate let operation: Operation
        fileprivate let start: UInt64
        fileprivate let state: OSSignpostIntervalState
    }
    public func begin(_ operation: Operation) -> Interval {
        let state = signposter.beginInterval("LibraryOperation", id: signposter.makeSignpostID(), "\(operation.rawValue, privacy: .public)")
        return Interval(operation: operation, start: DispatchTime.now().uptimeNanoseconds, state: state)
    }
    public func end(_ interval: Interval, count: Int = 1) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - interval.start) / 1_000_000
        signposter.endInterval("LibraryOperation", interval.state)
        lock.lock(); defer { lock.unlock() }
        counts[interval.operation.rawValue, default: 0] += count
        let key = interval.operation.rawValue
        totals[key, default: 0] += ms; maxima[key] = max(maxima[key] ?? 0, ms)
        if durations[key, default: []].count == 64 { durations[key]?.removeFirst() }
        durations[key, default: []].append(ms)
        if samples.count == 256 { samples.removeFirst() }
        samples.append(Sample(operation: interval.operation, milliseconds: ms, count: count))
    }
    public func measure<T>(_ operation: Operation, count: Int = 1, _ work: () throws -> T) rethrows -> T {
        let interval = begin(operation); defer { end(interval, count: count) }
        return try work()
    }
    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var metrics: [String: Metric] = [:]
        for (key, times) in durations {
            let sorted = times.sorted()
            func percentile(_ value: Double) -> Double { sorted[max(0, Int(ceil(Double(sorted.count) * value)) - 1)] }
            metrics[key] = Metric(count: counts[key] ?? 0, totalMilliseconds: totals[key] ?? 0, maximumMilliseconds: maxima[key] ?? 0,
                recentP50: percentile(0.50), recentP95: percentile(0.95), recentP99: percentile(0.99))
        }
        return Snapshot(operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development", metrics: metrics, samples: samples, counts: counts)
    }
}
