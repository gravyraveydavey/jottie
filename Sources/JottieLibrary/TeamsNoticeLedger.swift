import Foundation
import GRDB
import JottieModels

/// Chat writes cannot safely be retried after a timeout. Reserve durably *before*
/// POST; an unfinished reservation remains uncertain across crashes and processes.
public actor TeamsNoticeLedger {
    public enum Claim: Sendable, Equatable { case reserved(String), sent, uncertain }
    private let queue: DatabaseQueue
    public init(root: URL) throws {
        try LibraryStore.directory(root)
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        queue = try DatabaseQueue(path: root.appendingPathComponent("work.sqlite").path, configuration: configuration)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS teams_notices (
                    id TEXT PRIMARY KEY, attempt TEXT NOT NULL, state TEXT NOT NULL,
                    createdAt REAL NOT NULL, messageID TEXT);
                """)
        }
    }
    public func claim(_ id: String) throws -> Claim {
        try queue.write { db in
            let attempt = UUID().uuidString
            try db.execute(sql: "INSERT OR IGNORE INTO teams_notices(id,attempt,state,createdAt) VALUES(?,?,'sending',?)",
                           arguments: [id, attempt, Date().timeIntervalSince1970])
            guard let row = try Row.fetchOne(db, sql: "SELECT attempt,state FROM teams_notices WHERE id=?", arguments: [id]) else {
                throw JottieError.unavailable("Could not reserve the Teams recording notice.")
            }
            if row["attempt"] as String == attempt { return .reserved(attempt) }
            return row["state"] as String == "sent" ? .sent : .uncertain
        }
    }
    public func markSent(_ id: String, attempt: String, messageID: String) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE teams_notices SET state='sent',messageID=? WHERE id=? AND attempt=?",
                           arguments: [messageID, id, attempt])
        }
    }
    /// Only use for a request known not to have sent a message (or before POST).
    public func release(_ id: String, attempt: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM teams_notices WHERE id=? AND attempt=? AND state='sending'", arguments: [id, attempt])
        }
    }
}
