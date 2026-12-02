import Foundation
import Darwin
import GRDB
import JottieModels

public struct GoogleMeetBridgeRequest: Codable, Sendable {
    public var operation: String
    public var url: String
    public var sessionID: String?
    public var attempt: String?
    public var outcome: String?
    public init(operation: String, url: String, sessionID: String? = nil, attempt: String? = nil, outcome: String? = nil) {
        self.operation = operation; self.url = url; self.sessionID = sessionID; self.attempt = attempt; self.outcome = outcome
    }
}

public struct GoogleMeetBridgeResponse: Codable, Sendable {
    public var status: String
    public var sessionID: String?
    public var attempt: String?
    public var message: String?
    public var validUntil: Double?
    public init(status: String, sessionID: String? = nil, attempt: String? = nil, message: String? = nil, validUntil: Double? = nil) {
        self.status = status; self.sessionID = sessionID; self.attempt = attempt; self.message = message; self.validUntil = validUntil
    }
}

/// Native messaging has no network listener. The browser can request only a
/// recording notice for its own Meet URL; it cannot read meeting-library content.
/// DatabaseQueue serializes reservations across tabs, profiles and host processes.
public final class GoogleMeetNoticeBridge: @unchecked Sendable {
    public static let snapshotFilename = "google-meet-recording.json"
    private let root: URL
    private let queue: DatabaseQueue
    private let now: @Sendable () -> Date
    public init(root: URL, now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.root = root; self.now = now
        try LibraryStore.directory(root)
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        queue = try DatabaseQueue(path: root.appendingPathComponent("work.sqlite").path, configuration: configuration)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS google_meet_notices (
                    id TEXT PRIMARY KEY, attempt TEXT NOT NULL, sessionID TEXT NOT NULL,
                    state TEXT NOT NULL, createdAt REAL NOT NULL);
                """)
        }
    }
    public static func write(_ snapshot: GoogleMeetRecordingSnapshot, root: URL) throws {
        let path = root.appendingPathComponent(snapshotFilename)
        try Codec.encode(snapshot).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    public static func removeSnapshot(sessionID: String, root: URL) {
        let path = root.appendingPathComponent(snapshotFilename)
        guard let data = try? Data(contentsOf: path),
              let value = try? Codec.decode(GoogleMeetRecordingSnapshot.self, from: data), value.sessionID == sessionID else { return }
        try? FileManager.default.removeItem(at: path)
    }
    public func status(for target: GoogleMeetTarget) throws -> String? {
        try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT state,createdAt FROM google_meet_notices WHERE id=?", arguments: [target.noticeKey]) else { return nil }
            let state: String = row["state"]
            if state == "sending", now().timeIntervalSince1970 - (row["createdAt"] as Double) > 10 { return "uncertain" }
            return state
        }
    }
    public func handle(_ request: GoogleMeetBridgeRequest) throws -> GoogleMeetBridgeResponse {
        guard ["peek", "claim", "validate", "complete"].contains(request.operation),
              let url = GoogleMeetTarget.validatedJoinURL(request.url),
              let snapshot = try? Codec.decode(GoogleMeetRecordingSnapshot.self, from: Data(contentsOf: root.appendingPathComponent(Self.snapshotFilename))),
              GoogleMeetTarget.validatedJoinURL(snapshot.target.joinURL) == url else { return .init(status: "inactive") }
        let key = snapshot.target.noticeKey
        if request.operation == "complete" {
            // Acknowledgment can arrive after the heartbeat expires; it cannot authorize another send.
            guard request.sessionID == snapshot.sessionID, let attempt = request.attempt,
                  ["sent", "uncertain", "blocked"].contains(request.outcome ?? "") else { return .init(status: "inactive") }
            let state = request.outcome!
            return try queue.write { db in
                try db.execute(sql: "UPDATE google_meet_notices SET state=? WHERE id=? AND attempt=? AND sessionID=? AND state='sending'",
                               arguments: [state, key, attempt, snapshot.sessionID])
                return .init(status: db.changesCount == 1 ? state : "inactive")
            }
        }
        guard permitted(snapshot), request.operation == "peek" || request.sessionID == snapshot.sessionID else { return .init(status: "inactive") }
        if request.operation == "validate" {
            return try queue.read { db in
                guard let attempt = request.attempt,
                      let row = try Row.fetchOne(db, sql: "SELECT state,createdAt FROM google_meet_notices WHERE id=? AND attempt=? AND sessionID=?",
                                                arguments: [key, attempt, snapshot.sessionID]),
                      row["state"] as String == "sending", permitted(snapshot),
                      now().timeIntervalSince1970 - (row["createdAt"] as Double) < 10 else { return .init(status: "inactive") }
                return .init(status: "send", sessionID: snapshot.sessionID, attempt: attempt,
                             validUntil: now().addingTimeInterval(1).timeIntervalSince1970 * 1000)
            }
        }
        return try queue.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT state FROM google_meet_notices WHERE id=?", arguments: [key]) {
                let state: String = row["state"]
                return .init(status: state == "sending" ? "uncertain" : state)
            }
            let attempt = UUID().uuidString
            if request.operation == "claim" {
                try db.execute(sql: "INSERT INTO google_meet_notices(id,attempt,sessionID,state,createdAt) VALUES(?,?,?,'sending',?)",
                               arguments: [key, attempt, snapshot.sessionID, now().timeIntervalSince1970])
            }
            return .init(status: request.operation == "claim" ? "reserved" : "ready", sessionID: snapshot.sessionID,
                         attempt: request.operation == "claim" ? attempt : nil, message: snapshot.announcement.message)
        }
    }
    private func permitted(_ snapshot: GoogleMeetRecordingSnapshot) -> Bool {
        guard let live = try? Codec.decode(GoogleMeetRecordingSnapshot.self, from: Data(contentsOf: root.appendingPathComponent(Self.snapshotFilename))),
              live.sessionID == snapshot.sessionID, live.target == snapshot.target,
              live.announcement == snapshot.announcement, live.selectedCalendarIDs == snapshot.selectedCalendarIDs,
              (0...3).contains(now().timeIntervalSince(live.updatedAt)),
              live.processID > 0, kill(live.processID, 0) == 0,
              !live.paused, snapshot.target.isCurrent(at: now()),
              snapshot.announcement.enabled, snapshot.announcement.isValid,
              let settings = try? Codec.decode(LibrarySettings.self, from: Data(contentsOf: root.appendingPathComponent("settings.json"))),
              settings.googleMeetAnnouncement == snapshot.announcement
        else { return false }
        guard let calendarID = snapshot.target.calendarID else { return true }
        return settings.selectedCalendarIDs == snapshot.selectedCalendarIDs && settings.selectedCalendarIDs.contains(calendarID)
    }
}
