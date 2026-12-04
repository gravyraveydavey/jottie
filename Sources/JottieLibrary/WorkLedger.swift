import Foundation
import GRDB
import JottieModels

public struct WorkStatus: Sendable, Identifiable, Equatable {
    public var id: String
    public var stage: String
    public var state: String
    public var attempts: Int
    public var message: String?
    public var completedSections: Int?
    public var totalSections: Int?
    public var phase: String?
    public var failureCode: String?
    public var queuedAt: Date?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var nextEligibleAt: Date
    public var runID: String?
    public var phaseLabel: String? {
        guard state == "running" else { return nil }
        return ["provider": "Waiting for AI", "validating": "Validating result", "saving": "Saving result",
                "identity": "Reconciling speakers", "cleanup": "Preparing readable transcript"][phase ?? ""]
    }
    public var isTranscriptCleanup: Bool { id.hasPrefix("cleanup:") }
    public var sectionProgress: String? {
        // Failed attempts retain counters for diagnosis, but are no longer preparing a review.
        guard state == "running", let completedSections, let totalSections, totalSections > 0 else { return nil }
        if isTranscriptCleanup {
            return completedSections == totalSections ? "Preparing review…" : "Cleaning section \(completedSections + 1) of \(totalSections)…"
        }
        let operation = id.hasPrefix("analysis:") ? "Summarising" : "Editing transcript"
        return completedSections == totalSections ? "Preparing result…" : "\(operation) · Section \(completedSections + 1) of \(totalSections)"
    }
    public var stateLabel: String {
        switch state {
        case "running": "Processing"
        case "held": "Needs attention"
        case "deferred": "Retry scheduled"
        case "pending": "Queued"
        default: state.capitalized
        }
    }
}

public struct ProcessingProgress: Sendable, Equatable {
    public var completed: Int
    public var total: Int
    public init(completed: Int = 0, total: Int = 0) { self.total = max(0, total); self.completed = min(max(0, completed), max(0, total)) }
    public var percent: Int { total == 0 ? 0 : Int((Double(completed) / Double(total) * 100).rounded(.down)) }
    public var label: String { "Processing \(completed) of \(total) items (\(percent)%)" }
}

/// Operational state deliberately does not share the rebuildable search database.
public actor WorkLedger {
    public static func analysisJobID(for meetingID: UUID, processingRevision: String, promptRevision: String) -> String {
        "analysis:\(meetingID):\(processingRevision):\(promptRevision)"
    }

    private let queue: DatabaseQueue
    public init(root: URL) throws {
        try LibraryStore.directory(root)
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        queue = try DatabaseQueue(path: root.appendingPathComponent("work.sqlite").path, configuration: configuration)
        let (columns, hasMaintenanceSchedule, checkpointColumns, hasStateIndex, hasValidationCounts) = try queue.read { db in
            (try db.tableExists("jobs") ? db.columns(in: "jobs").map(\.name) : [],
             try db.tableExists("maintenanceSchedule"),
             try db.tableExists("checkpoints") ? db.columns(in: "checkpoints").map(\.name) : [],
             try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND name='jobs_by_state'") != nil,
             try db.tableExists("validation_counts"))
        }
        let additions = ["completedSections": "INTEGER", "totalSections": "INTEGER", "phase": "TEXT", "failureCode": "TEXT", "queuedAt": "REAL", "startedAt": "REAL", "finishedAt": "REAL", "runID": "TEXT"]
        if !Set(additions.keys).isSubset(of: Set(columns)) || !hasMaintenanceSchedule || !checkpointColumns.contains("owner") || !hasStateIndex || !hasValidationCounts {
          try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, stage TEXT NOT NULL, state TEXT NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0, next REAL NOT NULL DEFAULT 0,
                    message TEXT, receipt BLOB);
                """)
            let columns = try db.columns(in: "jobs").map(\.name)
            for (name, type) in additions where !columns.contains(name) { try db.execute(sql: "ALTER TABLE jobs ADD COLUMN \(name) \(type)") }
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS maintenanceSchedule (id TEXT PRIMARY KEY, lastCheck REAL NOT NULL)")
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS checkpoints (id TEXT PRIMARY KEY, output BLOB NOT NULL, createdAt REAL NOT NULL, owner TEXT)")
            if !checkpointColumns.isEmpty && !checkpointColumns.contains("owner") { try db.execute(sql: "ALTER TABLE checkpoints ADD COLUMN owner TEXT") }
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS jobs_by_state ON jobs(state,next)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS checkpoints_by_owner ON checkpoints(owner)")
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS validation_counts (code TEXT NOT NULL, stage TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(code,stage))")
          }
        }
    }
    /// Polling and restarting cannot make scheduled maintenance run ahead of its cadence.
    /// The first automatic check establishes a baseline; an explicit refresh may run immediately.
    public func claimMaintenance(_ id: String, interval: TimeInterval, now: Date = Date(), force: Bool = false) throws -> Bool {
        guard interval.isFinite, interval > 0 else { throw JottieError.invalid("Invalid maintenance interval.") }
        let time = now.timeIntervalSince1970
        if !force, let previous = try queue.read({ try Double.fetchOne($0, sql: "SELECT lastCheck FROM maintenanceSchedule WHERE id=?", arguments: [id]) }),
           time - previous < interval { return false }
        return try queue.write { db in
            let previous = try Double.fetchOne(db, sql: "SELECT lastCheck FROM maintenanceSchedule WHERE id=?", arguments: [id])
            if let previous, !force, time - previous < interval { return false }
            try db.execute(sql: "INSERT INTO maintenanceSchedule(id,lastCheck) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET lastCheck=excluded.lastCheck", arguments: [id, time])
            return force || previous != nil
        }
    }
    public func begin(_ id: String, stage: String, now: Date = Date(), allowCompleted: Bool = false) throws -> Bool {
        try queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO jobs(id,stage,state,queuedAt) VALUES (?,?,'pending',?)", arguments: [id, stage, now.timeIntervalSince1970])
            if allowCompleted {
                try db.execute(sql: "UPDATE jobs SET state='pending', attempts=0,next=0 WHERE id=? AND state='done'", arguments: [id])
            }
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM jobs WHERE id = ?", arguments: [id]),
                  !["done", "held", "cancelled"].contains(row["state"] as String),
                  (row["next"] as Double) <= now.timeIntervalSince1970
            else { return false }
            try db.execute(sql: "UPDATE jobs SET state='running', attempts=attempts+1, message=NULL,failureCode=NULL,phase=NULL,finishedAt=NULL, startedAt=?,queuedAt=COALESCE(queuedAt,?),runID=COALESCE(runID,?),completedSections=NULL,totalSections=NULL, next=? WHERE id=?",
                           arguments: [now.timeIntervalSince1970, now.timeIntervalSince1970, UUID().uuidString, now.addingTimeInterval(3600).timeIntervalSince1970, id])
            return true
        }
    }
    /// Discovery is idempotent; an explicit request can revive completed or removed work.
    public func enqueue(_ id: String, stage: String, explicit: Bool = false) throws {
        try queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO jobs(id,stage,state,queuedAt) VALUES (?,?,'pending',?)", arguments: [id, stage, Date().timeIntervalSince1970])
            if explicit {
                try db.execute(sql: "DELETE FROM checkpoints WHERE owner=(SELECT runID FROM jobs WHERE id=? AND (state='done' OR message IS NULL) AND state!='running')", arguments: [id])
                try db.execute(sql: "UPDATE jobs SET state='pending',stage=?,attempts=0,next=0,runID=CASE WHEN message IS NOT NULL AND state!='done' THEN runID ELSE ? END,message=NULL,phase=NULL,failureCode=NULL,queuedAt=?,completedSections=NULL,totalSections=NULL WHERE id=? AND state != 'running'", arguments: [stage, UUID().uuidString, Date().timeIntervalSince1970, id])
            }
        }
    }
    /// Discovery registers a library-sized work set in one short transaction.
    public func enqueue(_ jobs: [(id: String, stage: String)]) throws {
        guard !jobs.isEmpty else { return }
        try queue.write { db in
            for job in jobs {
                try db.execute(sql: "INSERT OR IGNORE INTO jobs(id,stage,state,queuedAt) VALUES(?,?,'pending',?)", arguments: [job.id, job.stage, Date().timeIntervalSince1970])
            }
        }
    }
    /// A tombstone prevents discovery or another process from recreating removed work.
    public func remove(_ id: String) throws {
        try queue.write { db in
            guard try String.fetchOne(db, sql: "SELECT state FROM jobs WHERE id=?", arguments: [id]) != "running" else {
                throw JottieError.conflict("This task is running. Wait for it to finish or cancel it first.")
            }
            try db.execute(sql: "DELETE FROM checkpoints WHERE owner=(SELECT runID FROM jobs WHERE id=?)", arguments: [id])
            try db.execute(sql: "UPDATE jobs SET state='cancelled',next=0,message=NULL WHERE id=?", arguments: [id])
        }
    }
    public func removeMeetingWork(_ id: UUID) throws {
        try queue.write { db in
            let prefixes = ["analysis:\(id):%", "prepare:\(id):%"]
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM jobs WHERE (id LIKE ? OR id LIKE ?) AND state='running'", arguments: StatementArguments(prefixes)) == 0 else {
                throw JottieError.conflict("This meeting is processing. Wait for it to finish before removing its pending work.")
            }
            try db.execute(sql: "DELETE FROM checkpoints WHERE owner IN (SELECT runID FROM jobs WHERE (id LIKE ? OR id LIKE ?) AND state NOT IN ('done','superseded'))", arguments: StatementArguments(prefixes))
            try db.execute(sql: "UPDATE jobs SET state='cancelled',next=0,message=NULL WHERE (id LIKE ? OR id LIKE ?) AND state NOT IN ('done','superseded')", arguments: StatementArguments(prefixes))
        }
    }
    public func retryMeetingWork(_ id: UUID) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE jobs SET state='pending',attempts=0,next=0,message=NULL,phase=NULL,failureCode=NULL WHERE (id LIKE ? OR id LIKE ?) AND state IN ('pending','deferred','held')", arguments: ["analysis:\(id):%", "prepare:\(id):%"])
        }
    }
    /// Persist section progress so every queue reader sees the same operation.
    public func reportSections(_ id: String, completed: Int, total: Int) throws {
        guard total > 0, (0...total).contains(completed) else { throw JottieError.invalid("Invalid cleanup progress.") }
        try queue.write { db in
            try db.execute(sql: "UPDATE jobs SET completedSections=?,totalSections=? WHERE id=? AND state='running'",
                           arguments: [completed, total, id])
        }
    }
    public func finish(_ id: String, receipt: Data? = nil) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE jobs SET state='done',message=NULL,phase=NULL,failureCode=NULL,finishedAt=?,receipt=? WHERE id=?", arguments: [Date().timeIntervalSince1970, receipt, id])
            try db.execute(sql: "DELETE FROM checkpoints WHERE owner=(SELECT runID FROM jobs WHERE id=?)", arguments: [id])
        }
    }
    public func fail(_ id: String, message: String, retryable: Bool = true, now: Date = Date(), code: String? = nil) throws {
        try queue.write { db in
            let attempts = try Int.fetchOne(db, sql: "SELECT attempts FROM jobs WHERE id=?", arguments: [id]) ?? 1
            try db.execute(sql: "UPDATE jobs SET state=?, next=?, message=?,phase=NULL,finishedAt=?,failureCode=? WHERE id=?",
                arguments: [retryable && attempts < 5 ? "deferred" : "held",
                            now.addingTimeInterval(min(3600, 60 * pow(2, Double(attempts - 1)))).timeIntervalSince1970,
                            message, now.timeIntervalSince1970, code, id])
        }
    }
    public func retry(_ id: String) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE jobs SET state='pending',attempts=0,next=0,message=NULL WHERE id=? AND state != 'running'", arguments: [id])
        }
    }
    public func statuses() throws -> [WorkStatus] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM jobs WHERE state NOT IN ('done','superseded','cancelled') ORDER BY stage,id").map {
                WorkStatus(id: $0["id"], stage: $0["stage"], state: $0["state"], attempts: $0["attempts"], message: $0["message"], completedSections: $0["completedSections"], totalSections: $0["totalSections"], phase: $0["phase"], failureCode: $0["failureCode"], queuedAt: ($0["queuedAt"] as Double?).map(Date.init(timeIntervalSince1970:)), startedAt: ($0["startedAt"] as Double?).map(Date.init(timeIntervalSince1970:)), finishedAt: ($0["finishedAt"] as Double?).map(Date.init(timeIntervalSince1970:)), nextEligibleAt: Date(timeIntervalSince1970: $0["next"]), runID: $0["runID"])
            }
        }
    }
    public func checkpoint(_ id: String) throws -> Data? {
        try queue.read { try Data.fetchOne($0, sql: "SELECT output FROM checkpoints WHERE id=?", arguments: [id]) }
    }
    public func saveCheckpoint(_ id: String, output: Data, owner: String? = nil) throws {
        guard output.count <= 8_000_000 else { throw JottieError.invalid("checkpoint_size_limit") }
        try queue.write { try $0.execute(sql: "INSERT INTO checkpoints(id,output,createdAt,owner) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET output=excluded.output,createdAt=excluded.createdAt,owner=excluded.owner", arguments: [id, output, Date().timeIntervalSince1970, owner]) }
    }
    public func phase(_ id: String, _ phase: String, now: Date = Date()) throws {
        try queue.write { db in
            let lease = now.addingTimeInterval(3600).timeIntervalSince1970
            try db.execute(sql: "UPDATE jobs SET phase=?,next=? WHERE id=? AND state='running'", arguments: [phase, lease, id])
            let parts = id.split(separator: ":")
            if parts.first == "prepare", parts.count > 1 {
                try db.execute(sql: "UPDATE jobs SET next=? WHERE id LIKE ? AND state='running'", arguments: [lease, "analysis:\(parts[1]):%"])
            }
        }
    }
    public func runID(_ id: String) throws -> String {
        try queue.read { try String.fetchOne($0, sql: "SELECT runID FROM jobs WHERE id=?", arguments: [id]) ?? id }
    }
    public func recordValidationFailure(_ code: ProcessingFailure, jobID: String?) throws {
        let prefix = jobID?.split(separator: ":").first.map(String.init) ?? "other"
        let stage = ["prepare", "analysis", "cleanup", "context"].contains(prefix) ? prefix : "other"
        try queue.write { try $0.execute(sql: "INSERT INTO validation_counts(code,stage,count) VALUES(?,?,1) ON CONFLICT(code,stage) DO UPDATE SET count=count+1", arguments: [code.rawValue, stage]) }
    }
    /// Only controlled categories and bounded durations leave this durable ledger.
    /// Never export IDs, titles, error messages, prompts or checkpoint contents.
    public func metrics(now: Date = Date()) throws -> WorkQueueMetrics {
        try queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id,state,phase,failureCode,startedAt,finishedAt,next FROM jobs ORDER BY COALESCE(finishedAt,startedAt,queuedAt,0) DESC LIMIT 256")
            var states: [String: Int] = [:], phases: [String: Int] = [:], failures: [String: Int] = [:], durations: [String: [Double]] = [:], expired = 0
            for row in rows {
                let state: String = row["state"]
                states[["pending", "running", "deferred", "held", "done", "superseded", "cancelled"].contains(state) ? state : "other", default: 0] += 1
                if let phase: String = row["phase"] { phases[["provider", "identity", "cleanup", "validating", "saving"].contains(phase) ? phase : "other", default: 0] += 1 }
                if let code: String = row["failureCode"] { failures[ProcessingFailure(rawValue: code)?.rawValue ?? "other", default: 0] += 1 }
                if state == "running", (row["next"] as Double) < now.timeIntervalSince1970 { expired += 1 }
                if let start: Double = row["startedAt"], let finish: Double = row["finishedAt"], finish >= start {
                    let prefix = (row["id"] as String).split(separator: ":").first.map(String.init) ?? "other"
                    let category = ["prepare", "analysis", "cleanup", "context", "publish"].contains(prefix) ? prefix : "other"
                    durations[category, default: []].append(min(31 * 24 * 3600 * 1000, (finish - start) * 1000))
                }
            }
            var rejections: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT * FROM validation_counts") {
                let code = ProcessingFailure(rawValue: row["code"])?.rawValue ?? "validation_failed"
                let rawStage: String = row["stage"]
                let stage = ["prepare", "analysis", "cleanup", "context"].contains(rawStage) ? rawStage : "other"
                rejections[stage + "." + code, default: 0] += row["count"] as Int
            }
            return WorkQueueMetrics(sampledJobs: rows.count, states: states, phases: phases, failures: failures, expiredLeases: expired, durationMilliseconds: durations, validationRejections: rejections)
        }
    }
    public func hasCancelled(prefix: String) throws -> Bool {
        try queue.read { db in try String.fetchAll(db, sql: "SELECT id FROM jobs WHERE state='cancelled'").contains { $0.hasPrefix(prefix) } }
    }
    public func cancelledIDs() throws -> Set<String> {
        try queue.read { Set(try String.fetchAll($0, sql: "SELECT id FROM jobs WHERE state='cancelled'")) }
    }
    public func reviveCancelled(prefix: String) throws {
        try queue.write { db in
            for id in try String.fetchAll(db, sql: "SELECT id FROM jobs WHERE state='cancelled'") where id.hasPrefix(prefix) {
                try db.execute(sql: "UPDATE jobs SET state='superseded' WHERE id=?", arguments: [id])
            }
        }
    }
    /// Keep obsolete retries as history, without displaying them as current work.
    public func supersede(prefix: String, keeping ids: Set<String>) throws {
        try queue.write { db in
            let candidates = try String.fetchAll(db, sql: "SELECT id FROM jobs WHERE state NOT IN ('done','superseded','running','cancelled')")
            for id in candidates where id.hasPrefix(prefix) && !ids.contains(id) {
                try db.execute(sql: "DELETE FROM checkpoints WHERE owner=(SELECT runID FROM jobs WHERE id=?)", arguments: [id])
                try db.execute(sql: "UPDATE jobs SET state='superseded',next=0 WHERE id=?", arguments: [id])
            }
        }
    }
    public func progress(ids: Set<String>) throws -> ProcessingProgress {
        try queue.read { db in
            let done = Set(try String.fetchAll(db, sql: "SELECT id FROM jobs WHERE state='done'"))
            let removed = Set(try String.fetchAll(db, sql: "SELECT id FROM jobs WHERE state IN ('cancelled','superseded')"))
            return ProcessingProgress(completed: ids.intersection(done).count, total: ids.subtracting(removed).count)
        }
    }
}
