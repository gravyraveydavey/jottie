import Darwin
import Foundation
import GRDB
import JottieModels

extension LibraryStore {
    struct OverviewSnapshot {
        let revision: String?
        let meetings: [MeetingOverview]
    }

    // Stamps describe individual sources, never a global "all rows are current"
    // assertion after updating just one row. Reconciliation repairs interrupted
    // commits and legacy/external writers without decoding unchanged meetings.
    static func fileStamp(_ url: URL) -> String {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }
        guard found else { return "missing" }
        // Match FileManager's persisted Date rounding through the Foundation epoch.
        // Direct addition at the Unix epoch can change a stamp by one floating-point step.
        let modified = info.st_mtimespec
        let seconds = Double(modified.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate
        let date = Date(timeIntervalSinceReferenceDate: seconds + Double(modified.tv_nsec) / 1_000_000_000)
        return "\(info.st_size):\(date.timeIntervalSince1970):\(info.st_ino)"
    }
    static func meetingStamp(_ directory: URL) -> String {
        (["meeting.json", "transcript.json", "transcript.md", "meeting.md", "SourceTextHistory"].map {
            fileStamp(directory.appendingPathComponent($0))
        }.joined(separator: "|")) + "|" + DocumentSpeakerTurns.revision + "|prepared-overview-v1"
    }
    static func advanceProjection(_ db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO projection_meta(key,value) VALUES('revision',?)", arguments: [UUID().uuidString])
    }
    func invalidateProjection() throws {
        projectionInitialized = false
        try index?.write { try Self.advanceProjection($0) }
    }
    private func inventory() throws -> [UUID: String] {
        let base = root.appendingPathComponent("Meetings")
        guard FileManager.default.fileExists(atPath: base.path) else { return [:] }
        var result: [UUID: String] = [:]
        for directory in try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  FileManager.default.fileExists(atPath: directory.appendingPathComponent("meeting.json").path) else { continue }
            result[id] = Self.meetingStamp(directory)
        }
        return result
    }
    private func auxiliaryInventory() throws -> [String: String] {
        var result = ["folders.json": Self.fileStamp(root.appendingPathComponent("folders.json"))]
        for folder in try folders() {
            let path = "Contexts/\(folder.id.uuidString)/current.json"
            result[path] = Self.fileStamp(root.appendingPathComponent(path))
        }
        return result
    }
    private func projectedStamps() throws -> [UUID: String] {
        guard let index else { return [:] }
        return try index.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id,stamp FROM meeting_catalog").compactMap { row in
                guard let id = UUID(uuidString: row["id"]), let stamp: String = row["stamp"] else { return nil }
                return (id, stamp)
            })
        }
    }
    func ensureProjection(checkExternalChanges: Bool = false) throws -> Bool {
        if index == nil, !readOnly { try reconcileProjection() }
        guard let index else { return false }
        if readOnly {
            // MCP may coexist with older writers. Never serve stale derived data
            // and never migrate or write from a read-only library connection.
            do {
                return try projectedStamps() == inventory() && index.read { db in
                    try db.columns(in: "meeting_catalog").contains { $0.name == "overview" }
                        && String.fetchOne(db, sql: "SELECT value FROM projection_meta WHERE key='complete'") == "1"
                }
            } catch { return false }
        }
        if checkExternalChanges || !projectionInitialized { try reconcileProjection() }
        return true
    }
    func reconcileProjection(force: Bool = false) throws {
        guard !readOnly else { throw JottieError.invalid("This library connection is read-only.") }
        let span = diagnostics.begin(force ? .projectionRebuild : .projectionReconcile)
        defer { diagnostics.end(span) }
        try locked {
            if index == nil {
                let memory = try DatabaseQueue(); try Self.prepare(memory); index = memory
            }
            guard let index else { return }
            if force {
                try index.write { db in
                    try db.execute(sql: "DELETE FROM meeting_search; DELETE FROM meeting_catalog; DELETE FROM tag_catalog; DELETE FROM action_catalog; DELETE FROM projection_files; DELETE FROM projection_meta;")
                }
            }
            let current = try inventory(), projected = try projectedStamps()
            let changed = current.keys.filter { current[$0] != projected[$0] }.sorted { $0.uuidString < $1.uuidString }
            let removed = projected.keys.filter { current[$0] == nil }
            if !changed.isEmpty || !removed.isEmpty {
                diagnostics.measure(.projectionStale, count: changed.count + removed.count) { }
                // A crash before the final token must remain discoverable even
                // when every per-meeting stamp was already committed.
                try index.write { try $0.execute(sql: "INSERT OR REPLACE INTO projection_meta VALUES('complete','0')") }
            }
            for id in changed {
                var value = try meeting(id)
                if try repairStoredDocumentTurns([value]) { value = try meeting(id) }
                if (value.analysis?.analysis.tags.count ?? 0) > 10 { try commit(value); value = try meeting(id) }
                // Reconcile also repairs edited/deleted readable projections.
                let directory = meetingDirectory(id)
                for (name, bytes) in [("transcript.json", try Codec.encode(value.segments)),
                                      ("transcript.md", Data(value.transcript.utf8)), ("meeting.md", Data(value.markdown.utf8))] {
                    let path = directory.appendingPathComponent(name)
                    if (try? Data(contentsOf: path)) != bytes { try bytes.write(to: path, options: .atomic) }
                }
                let stamp = Self.meetingStamp(directory)
                try index.write { try Self.indexMeeting(value, stamp: stamp, db: $0) }
            }
            let auxiliary = try auxiliaryInventory()
            let oldAuxiliary = try index.read { db in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT path,stamp FROM projection_files").map { ($0["path"] as String, $0["stamp"] as String) })
            }
            let complete = try index.read { try String.fetchOne($0, sql: "SELECT value FROM projection_meta WHERE key='complete'") == "1" }
            if !changed.isEmpty || !removed.isEmpty || auxiliary != oldAuxiliary || !complete {
                let tree = try folders()
                let contexts = try tree.compactMap { try context($0.id) }
                try index.write { db in
                    for id in removed {
                        try db.execute(sql: "DELETE FROM meeting_search WHERE rowid=(SELECT rowid FROM meeting_catalog WHERE id=?)", arguments: [id.uuidString])
                        for (table, column) in [("meeting_catalog", "id"), ("tag_catalog", "meetingID"), ("action_catalog", "meetingID")] {
                            try db.execute(sql: "DELETE FROM \(table) WHERE \(column)=?", arguments: [id.uuidString])
                        }
                    }
                    if auxiliary != oldAuxiliary || !complete {
                        try db.execute(sql: "DELETE FROM folder_catalog; DELETE FROM context_search; DELETE FROM projection_files")
                        for folder in tree {
                            try db.execute(sql: "INSERT INTO folder_catalog VALUES(?,?,?,?)", arguments: [folder.id.uuidString, folder.parentID?.uuidString, folder.name, folder.aliases.joined(separator: " ")])
                        }
                        for context in contexts {
                            try db.execute(sql: "INSERT INTO context_search(folderID,content) VALUES(?,?)", arguments: [context.folderID.uuidString, context.markdown])
                        }
                        for (path, stamp) in auxiliary {
                            try db.execute(sql: "INSERT INTO projection_files VALUES(?,?)", arguments: [path, stamp])
                        }
                    }
                    try db.execute(sql: "INSERT OR REPLACE INTO projection_meta VALUES('complete','1')")
                    try Self.advanceProjection(db)
                }
            }
            projectionInitialized = true
        }
    }
    static func indexMeeting(_ meeting: Meeting, stamp: String, db: Database) throws {
        let overview = MeetingOverview(meeting)
        // UPSERT preserves the catalog rowid, also used as the FTS rowid.
        try db.execute(sql: """
            INSERT INTO meeting_catalog(id,folderID,started,overview,stamp,starred) VALUES(?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET folderID=excluded.folderID,started=excluded.started,
                overview=excluded.overview,stamp=excluded.stamp,starred=excluded.starred
            """, arguments: [meeting.id.uuidString, meeting.folderID?.uuidString, meeting.startedAt.timeIntervalSince1970,
                              try Codec.encode(overview), stamp, overview.starred])
        let rowID = try Int64.fetchOne(db, sql: "SELECT rowid FROM meeting_catalog WHERE id=?", arguments: [meeting.id.uuidString])!
        try db.execute(sql: "DELETE FROM meeting_search WHERE rowid=?", arguments: [rowID])
        let a = meeting.analysis?.analysis
        try db.execute(sql: "INSERT INTO meeting_search(rowid,id,title,transcript,summary,topics,people,tags) VALUES(?,?,?,?,?,?,?,?)",
            arguments: [rowID, meeting.id.uuidString, meeting.displayTitle, meeting.transcript, a?.summary ?? meeting.importedSummary ?? "",
                        a?.topics.joined(separator: " ") ?? "", (meeting.participants + Array(meeting.speakerNames.values)).joined(separator: " "), a?.tags.joined(separator: " ") ?? ""])
        try db.execute(sql: "DELETE FROM tag_catalog WHERE meetingID=?", arguments: [meeting.id.uuidString])
        for tag in Set(a?.tags ?? []) {
            try db.execute(sql: "INSERT OR IGNORE INTO tag_catalog VALUES(?,?)", arguments: [meeting.id.uuidString, normalise(tag)])
        }
        try db.execute(sql: "DELETE FROM action_catalog WHERE meetingID=?", arguments: [meeting.id.uuidString])
        for action in a?.actions ?? [] {
            try db.execute(sql: "INSERT INTO action_catalog VALUES(?,?,?,?,?,?)", arguments: [action.id, meeting.id.uuidString, action.text, action.status, action.owner, action.dueDate])
        }
    }
    /// Cheap once initialized; callers poll this token rather than reloading content.
    public func overviewRevision() throws -> String {
        guard try ensureProjection(), let index else { return "unavailable" }
        return try index.read { try String.fetchOne($0, sql: "SELECT value FROM projection_meta WHERE key='revision'") ?? "empty" }
    }
    public func overviews(checkExternalChanges: Bool = false) throws -> [MeetingOverview] {
        let span = diagnostics.begin(.browse); defer { diagnostics.end(span) }
        if try ensureProjection(checkExternalChanges: checkExternalChanges), let index {
            let previous = overviewSnapshot
            do {
                let snapshot = try index.read { db in
                    // Read the token and rows in the same SQLite snapshot. During repair,
                    // rows can change between transactions before the next token is published.
                    let revision = try String.fetchOne(db, sql: """
                        SELECT value FROM projection_meta WHERE key='revision'
                          AND (SELECT value FROM projection_meta WHERE key='complete')='1'
                        """)
                    if let revision, let previous, previous.revision == revision { return previous }
                    let meetings = try self.diagnostics.measure(.overviewDecode) {
                        try Row.fetchAll(db, sql: "SELECT overview,started FROM meeting_catalog ORDER BY started DESC,id")
                            .map(Self.decodeOverview)
                    }
                    return OverviewSnapshot(revision: revision, meetings: meetings)
                }
                overviewSnapshot = snapshot.revision == nil ? nil : snapshot
                return snapshot.meetings
            } catch { diagnostics.measure(.projectionSQLFailure) { } }
        }
        overviewSnapshot = nil
        return try meetings().map(MeetingOverview.init)
    }
    private static func decodeOverview(_ row: Row) throws -> MeetingOverview {
        var overview = try Codec.decode(MeetingOverview.self, from: row["overview"])
        overview.startedAt = Date(timeIntervalSince1970: row["started"])
        return overview
    }
    func projectedHits(_ query: SearchQuery) throws -> [Row] {
        guard let index else { return [] }
        var sql = "SELECT m.id,m.overview,m.started,'' AS excerpt FROM meeting_catalog m"
        var predicates: [String] = [], args: [DatabaseValue] = []
        let terms = query.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let match = terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
        if !match.isEmpty {
            sql = "SELECT m.rowid FROM meeting_catalog m JOIN meeting_search ON meeting_search.rowid=m.rowid"
            predicates.append("meeting_search MATCH ?")
            args.append(match.databaseValue)
        }
        if query.inbox { predicates.append("m.folderID IS NULL") }
        if query.starredOnly { predicates.append("m.starred=1") }
        if let folder = query.folderID {
            let ids = (query.includeDescendants ? Self.descendants(folder, in: try folders()) : [folder]).map(\.uuidString).sorted()
            predicates.append("m.folderID IN (\(Array(repeating: "?", count: ids.count).joined(separator: ",")))")
            args += ids.map(\.databaseValue)
        }
        if let tag = query.tag {
            predicates.append("EXISTS(SELECT 1 FROM tag_catalog t WHERE t.meetingID=m.id AND t.tag=?)")
            args.append(Self.normalise(tag).databaseValue)
        }
        if let after = query.after { predicates.append("m.started>=?"); args.append(after.timeIntervalSince1970.databaseValue) }
        if let before = query.before { predicates.append("m.started<=?"); args.append(before.timeIntervalSince1970.databaseValue) }
        if let cursor = query.cursor {
            predicates.append("(m.started " + (query.oldestFirst ? ">" : "<") + " ? OR (m.started=? AND m.id>?))")
            args += [cursor.startedAt.timeIntervalSince1970.databaseValue, cursor.startedAt.timeIntervalSince1970.databaseValue, cursor.id.uuidString.databaseValue]
        }
        if !predicates.isEmpty { sql += " WHERE " + predicates.joined(separator: " AND ") }
        let order = "ORDER BY m.started " + (query.oldestFirst ? "ASC" : "DESC") + ",m.id"
        sql += " " + order + " LIMIT ? OFFSET ?"
        args += [min(100, max(1, query.limit)).databaseValue, max(0, query.offset).databaseValue]
        if !match.isEmpty {
            // SQLite otherwise formats a snippet for every candidate entering its date sort.
            // Apply all filters and pagination to rowids, then ask FTS for just those snippets.
            sql = """
                WITH page(rowid) AS MATERIALIZED (\(sql))
                SELECT m.id,m.overview,m.started,snippet(meeting_search,-1,'','',' … ',24) AS excerpt
                FROM page CROSS JOIN meeting_catalog m ON m.rowid=page.rowid
                CROSS JOIN meeting_search ON meeting_search.rowid=m.rowid
                WHERE meeting_search MATCH ? \(order)
                """
            args.append(match.databaseValue)
        }
        let statement = sql, bindings = StatementArguments(args)
        return try diagnostics.measure(.catalogQuery) { try index.read { try Row.fetchAll($0, sql: statement, arguments: bindings) } }
    }
    public func searchOverviews(_ query: SearchQuery, checkExternalChanges: Bool = false) throws -> [OverviewHit] {
        let span = diagnostics.begin(.browse); defer { diagnostics.end(span) }
        if try ensureProjection(checkExternalChanges: checkExternalChanges) {
            do {
                return try projectedHits(query).map { row in
                    let overview = try Self.decodeOverview(row)
                    let snippet: String = row["excerpt"]
                    return OverviewHit(meeting: overview, snippet: snippet.isEmpty ? overview.excerpt : snippet)
                }
            } catch { diagnostics.measure(.projectionSQLFailure) { } }
        }
        return try canonicalSearch(query).map { OverviewHit(meeting: MeetingOverview($0.meeting), snippet: $0.snippet) }
    }
    func canonicalSearch(_ query: SearchQuery) throws -> [SearchHit] {
        let span = diagnostics.begin(.searchFallback); defer { diagnostics.end(span) }
        let tree = try folders()
        let ids = query.folderID.map { query.includeDescendants ? Self.descendants($0, in: tree) : [$0] }
        let terms = query.text.split(whereSeparator: \.isWhitespace).map(String.init)
        return try meetings().filter { meeting in
            if let cursor = query.cursor {
                if meeting.startedAt == cursor.startedAt {
                    if meeting.id.uuidString <= cursor.id.uuidString { return false }
                } else if query.oldestFirst ? meeting.startedAt < cursor.startedAt : meeting.startedAt > cursor.startedAt { return false }
            }
            if query.inbox && meeting.folderID != nil { return false }
            if query.starredOnly && meeting.starred != true { return false }
            if let ids, !ids.contains(meeting.folderID ?? UUID()) { return false }
            if let tag = query.tag, !(meeting.analysis?.analysis.tags ?? []).contains(where: { Self.normalise($0) == Self.normalise(tag) }) { return false }
            if let after = query.after, meeting.startedAt < after { return false }
            if let before = query.before, meeting.startedAt > before { return false }
            return terms.allSatisfy { meeting.markdown.localizedStandardContains($0) }
        }.sorted {
            if $0.startedAt == $1.startedAt { return $0.id.uuidString < $1.id.uuidString }
            return query.oldestFirst ? $0.startedAt < $1.startedAt : $0.startedAt > $1.startedAt
        }.dropFirst(max(0, query.offset)).prefix(min(100, max(1, query.limit))).map {
            SearchHit(meeting: $0, snippet: MeetingOverview($0).excerpt)
        }
    }
    public static func contextFingerprint(folder: Folder, folders: [Folder], overviews: [MeetingOverview], settings: LibrarySettings = LibrarySettings()) -> String {
        let subtree = descendants(folder.id, in: folders)
        let parts = overviews.compactMap { meeting -> String? in
            guard meeting.folderID.map(subtree.contains) == true, let analysisID = meeting.analysisID else { return nil }
            return "\(meeting.id):\(meeting.transcriptRevision):\(analysisID)"
        }.sorted()
        let tree = folders.filter { subtree.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        return Codec.hash("folder-context-v2\n" + settings.contextRevision + parts.joined(separator: "\n") + ((try? String(decoding: Codec.encode(tree), as: UTF8.self)) ?? ""))
    }
}
