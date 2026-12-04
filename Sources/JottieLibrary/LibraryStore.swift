import Foundation
import Darwin
import GRDB
import JottieModels

/// Canonical JSON is committed before its disposable SQLite projection. A process
/// lock also protects CLI/import writers, not just callers of this actor.
public actor LibraryStore: MeetingRepository {
    public nonisolated let root: URL
    let readOnly: Bool
    let voiceStorageKey: Data?
    var index: DatabaseQueue?
    var directoryConnection: PeopleDirectory?
    var projectionInitialized = false
    var overviewSnapshot: OverviewSnapshot?
    var voiceRefreshRevision: String?
    var voiceRefreshReport: VoiceprintReport?
    public nonisolated let diagnostics: PerformanceDiagnostics
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Jottie", isDirectory: true)
    }
    public init(root: URL = LibraryStore.defaultRoot, readOnly: Bool = false, voiceStorageKey: Data? = nil, diagnostics: PerformanceDiagnostics = .shared) throws {
        self.root = root; self.readOnly = readOnly; self.voiceStorageKey = voiceStorageKey; self.diagnostics = diagnostics
        if !readOnly {
            try Self.directory(root)
            for name in ["Meetings", "Contexts", "Trash"] { try Self.directory(root.appendingPathComponent(name)) }
        }
        let path = root.appendingPathComponent("search.sqlite").path
        var configuration = Configuration()
        configuration.readonly = readOnly
        if readOnly {
            index = try? DatabaseQueue(path: path, configuration: configuration)
        } else {
            do {
                let queue = try DatabaseQueue(path: path)
                try Self.prepare(queue)
                index = queue
            } catch {
                diagnostics.measure(.projectionUnavailable) { }
                // Contention, permissions and disk-full are not corruption. Never
                // unlink a database which another process may still have open.
                let queue = try DatabaseQueue()
                try Self.prepare(queue)
                index = queue
            }
        }
    }
    static func prepare(_ queue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("search-v1") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS meeting_search USING fts5(
                    id UNINDEXED, title, transcript, summary, topics, people, tags, tokenize='unicode61');
                CREATE TABLE IF NOT EXISTS meeting_catalog(id TEXT PRIMARY KEY, folderID TEXT, started REAL NOT NULL);
                CREATE INDEX IF NOT EXISTS meeting_folder_date ON meeting_catalog(folderID,started);
                CREATE TABLE IF NOT EXISTS tag_catalog(meetingID TEXT NOT NULL, tag TEXT NOT NULL, PRIMARY KEY(meetingID,tag));
                CREATE INDEX IF NOT EXISTS tag_lookup ON tag_catalog(tag,meetingID);
                CREATE TABLE IF NOT EXISTS action_catalog(id TEXT, meetingID TEXT, text TEXT, status TEXT, owner TEXT, dueDate TEXT);
                CREATE TABLE IF NOT EXISTS folder_catalog(id TEXT PRIMARY KEY, parentID TEXT, name TEXT, aliases TEXT);
                CREATE VIRTUAL TABLE IF NOT EXISTS context_search USING fts5(folderID UNINDEXED, content);
                CREATE TABLE IF NOT EXISTS projection_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                """)
        }
        migrator.registerMigration("browse-v2") { db in
            try db.execute(sql: """
                ALTER TABLE meeting_catalog ADD COLUMN overview BLOB;
                ALTER TABLE meeting_catalog ADD COLUMN stamp TEXT;
                ALTER TABLE meeting_catalog ADD COLUMN starred INTEGER NOT NULL DEFAULT 0;
                DROP INDEX meeting_folder_date;
                CREATE INDEX meeting_date ON meeting_catalog(started DESC,id ASC);
                CREATE INDEX meeting_folder_date ON meeting_catalog(folderID,started DESC,id ASC);
                CREATE INDEX action_meeting ON action_catalog(meetingID);
                CREATE TABLE projection_files(path TEXT PRIMARY KEY,stamp TEXT NOT NULL);
                DELETE FROM meeting_search; DELETE FROM meeting_catalog;
                DELETE FROM tag_catalog; DELETE FROM action_catalog;
                DELETE FROM projection_meta;
                """)
        }
        try migrator.migrate(queue)
    }
    public static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
    public nonisolated func meetingDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent("Meetings").appendingPathComponent(id.uuidString)
    }
    func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
        try Codec.decode(type, from: Data(contentsOf: url))
    }
    func write<T: Encodable>(_ value: T, _ url: URL) throws {
        try Codec.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func locked<T>(_ work: () throws -> T) throws -> T {
        guard !readOnly else { throw JottieError.invalid("This library connection is read-only.") }
        let descriptor = open(root.appendingPathComponent(".library.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw JottieError.unavailable("Cannot lock the library.") }
        defer { close(descriptor) }
        let waiting = diagnostics.begin(.lockWait)
        guard flock(descriptor, LOCK_EX) == 0 else { throw JottieError.unavailable("Cannot lock the library.") }
        diagnostics.end(waiting)
        let held = diagnostics.begin(.lockHeld)
        defer { diagnostics.end(held); flock(descriptor, LOCK_UN) }
        return try work()
    }
    public func meetings() throws -> [Meeting] {
        let span = diagnostics.begin(.meetingScan); defer { diagnostics.end(span) }
        let directory = root.appendingPathComponent("Meetings")
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles]).compactMap { path in
            guard UUID(uuidString: path.lastPathComponent) != nil,
                  FileManager.default.fileExists(atPath: path.appendingPathComponent("meeting.json").path) else { return nil }
            return try read(Meeting.self, path.appendingPathComponent("meeting.json"))
        }.sorted { $0.startedAt == $1.startedAt ? $0.id.uuidString < $1.id.uuidString : $0.startedAt > $1.startedAt }
    }
    public func meeting(_ id: UUID) throws -> Meeting {
        try diagnostics.measure(.meetingRead) { try read(Meeting.self, meetingDirectory(id).appendingPathComponent("meeting.json")) }
    }
    public func folders() throws -> [Folder] {
        let path = root.appendingPathComponent("folders.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try read([Folder].self, path)
    }
    public func settings() throws -> LibrarySettings {
        let path = root.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return LibrarySettings() }
        return try read(LibrarySettings.self, path)
    }
    public func saveSettings(_ settings: LibrarySettings) throws {
        guard settings.googleMeetAnnouncement.isValid else {
            throw JottieError.invalid("Use a nonempty Google Meet notice of at most \(GoogleMeetAnnouncementSettings.messageLimit) characters when announcements are enabled.")
        }
        guard settings.teamsAnnouncement.isValid else {
            throw JottieError.invalid("Use a nonempty Teams notice of at most \(TeamsAnnouncementSettings.messageLimit) characters when announcements are enabled.")
        }
        guard settings.voiceTuning.isValid else { throw JottieError.invalid("Voice tuning values are outside the supported ranges.") }
        guard settings.microphoneOwnerName.count <= 200,
              settings.microphoneUsage != .personal || !settings.microphoneOwnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JottieError.invalid("Enter your name before confirming a personal microphone.")
        }
        guard (180...10080).contains(settings.refreshMinutes), settings.summaryPrompt.utf8.count <= 100_000,
              !settings.summaryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              settings.folderContextPrompt.utf8.count <= 100_000,
              !settings.folderContextPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              LibrarySettings.efforts.contains(settings.codexEffort),
              settings.codexModel.isEmpty || settings.codexModel.range(of: "^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$", options: .regularExpression) != nil
        else { throw JottieError.invalid("Use nonempty prompts, a valid model ID and effort, and an interval of 180–10080 minutes.") }
        try locked {
            var settings = settings
            let previous = try self.settings()
            if settings.microsoftClientID != previous.microsoftClientID || settings.microsoftTenantID != previous.microsoftTenantID {
                settings.teamsAnnouncement.accountID = ""
            }
            if settings.voiceLearningEnabled {
                guard settings.bambooEnabled, !settings.bambooCompany.isEmpty else { throw JottieError.invalid("Connect BambooHR before enabling voice learning.") }
                settings.voiceLearningGeneration = previous.voiceLearningGeneration.isEmpty ? UUID().uuidString : previous.voiceLearningGeneration
            }
            if previous.bambooCompany != settings.bambooCompany || !settings.bambooEnabled {
                if previous.voiceLearningEnabled || FileManager.default.fileExists(atPath: root.appendingPathComponent("Voiceprints").path) {
                    try VoiceEvidenceStorage(root: root, testKey: voiceStorageKey).erase()
                    settings.voiceLearningGeneration = UUID().uuidString
                }
                settings.voiceLearningEnabled = false
            }
            try write(settings, root.appendingPathComponent("settings.json"))
            try invalidateProjection()
        }
    }
    /// Adopt only an explicit Codex choice from this fork's old capture settings.
    /// A saved library preference (including an explicit opt-out) always wins.
    @discardableResult public func migrateLegacyCodexPreference(backend: String?, enabled: Bool?) throws -> Bool {
        try locked {
            let path = root.appendingPathComponent("settings.json")
            guard !FileManager.default.fileExists(atPath: path.path), backend == "codex-cli", enabled != false else { return false }
            var settings = LibrarySettings()
            settings.analysisEnabled = true
            try write(settings, path)
            return true
        }
    }
    public func save(_ meeting: Meeting) throws {
        try locked { try commit(meeting) }
    }
    /// Migrate only this Jottie installation's explicitly configured name.
    /// It never confirms microphone ownership or enables voice learning.
    public func migrateMicrophoneName(_ configuredName: String?) throws {
        try locked {
            var value = try settings()
            guard !value.microphoneNameMigrated else { return }
            if value.microphoneOwnerName.isEmpty, let name = configuredName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.count <= 200 {
                value.microphoneOwnerName = name
            }
            value.microphoneNameMigrated = true
            try write(value, root.appendingPathComponent("settings.json"))
            try invalidateProjection()
        }
    }
    func commit(_ meeting: Meeting) throws {
        let span = diagnostics.begin(.canonicalCommit); defer { diagnostics.end(span) }
        var meeting = meeting
        if meeting.analysis != nil || meeting.importedSummary != nil,
           meeting.sourceMetadata?["summaryIdentityRevision"] == nil,
           let previous = try? self.meeting(meeting.id),
           previous.analysis?.id == meeting.analysis?.id, previous.importedSummary == meeting.importedSummary {
            meeting.sourceMetadata = meeting.sourceMetadata ?? [:]
            meeting.sourceMetadata?["summaryIdentityRevision"] = previous.sourceMetadata?["summaryIdentityRevision"] ?? previous.summaryIdentityRevision
        }
        if let revision = meeting.analysis, revision.analysis.tags.count > 10 {
            meeting.analysis = AnalysisRevision(transcriptRevision: revision.transcriptRevision, promptRevision: revision.promptRevision,
                analysis: MeetingTags.applying(to: revision.analysis, existing: []))
        }
        let knownFolders = try folders()
        let transcriptDigest = Codec.hash(try Codec.encode(meeting.segments))
        guard meeting.schemaVersion == 1, Set(meeting.segments.map(\.id)).count == meeting.segments.count,
              meeting.transcriptRevision == transcriptDigest,
              meeting.folderID == nil || knownFolders.contains(where: { $0.id == meeting.folderID })
        else { throw JottieError.invalid("Invalid meeting or folder.") }
        let dir = meetingDirectory(meeting.id)
        try Self.directory(dir)
        let transcriptHistory = dir.appendingPathComponent("TranscriptHistory")
        try Self.directory(transcriptHistory)
        let sourceRevision = transcriptHistory.appendingPathComponent("\(meeting.transcriptRevision).json")
        if !FileManager.default.fileExists(atPath: sourceRevision.path) {
            try write(meeting.segments, sourceRevision)
        }
        if let analysis = meeting.analysis {
            guard analysis.transcriptRevision == meeting.transcriptRevision,
                  analysis.id.count == 64, analysis.id.allSatisfy({ $0.isHexDigit }) else {
                throw JottieError.conflict("Analysis belongs to an earlier transcript.")
            }
            try analysis.analysis.validate(segments: meeting.segments)
            try Self.directory(dir.appendingPathComponent("Analysis"))
            try write(analysis, dir.appendingPathComponent("Analysis/\(analysis.id).json"))
        }
        for (folder, revision) in [("CleanupProposals", meeting.cleanupDraft), ("CleanupHistory", meeting.activeCleanup)] {
            if let revision {
                guard UUID(uuidString: revision.id) != nil else { throw JottieError.invalid("Invalid cleanup revision ID.") }
                let history = dir.appendingPathComponent(folder)
                try Self.directory(history)
                let path = history.appendingPathComponent(revision.id + ".json")
                if !FileManager.default.fileExists(atPath: path.path) { try write(revision, path) }
            }
        }
        if let assignments = meeting.speakerAttributions {
            let history = dir.appendingPathComponent("SpeakerHistory")
            try Self.directory(history)
            let bytes = try Codec.encode(assignments)
            try bytes.write(to: history.appendingPathComponent(Codec.hash(bytes) + ".json"), options: .atomic)
        }
        try write(meeting.segments, dir.appendingPathComponent("transcript.json"))
        try Data(meeting.transcript.utf8).write(to: dir.appendingPathComponent("transcript.md"), options: .atomic)
        try Data(meeting.markdown.utf8).write(to: dir.appendingPathComponent("meeting.md"), options: .atomic)
        // The one commit marker includes content, assignment, speakers and revision.
        try write(meeting, dir.appendingPathComponent("meeting.json"))
        do { try updateIndex(meeting) }
        catch { index = nil; projectionInitialized = false } // A disposable projection cannot undo a durable content commit.
    }
    public func saveFolder(_ folder: Folder) throws {
        try locked {
            var all = try folders()
            let parentExists = folder.parentID == nil || all.contains(where: { $0.id == folder.parentID })
            let cycles = folder.parentID.map { Self.descendants(folder.id, in: all).contains($0) } ?? false
            guard !folder.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  parentExists, !cycles
            else { throw JottieError.invalid("Folder name or parent is invalid; cycles are not allowed.") }
            all.removeAll { $0.id == folder.id }; all.append(folder)
            try write(all, root.appendingPathComponent("folders.json"))
            try invalidateProjection()
        }
    }
    public func deleteFolder(_ id: UUID) throws {
        try locked {
            var all = try folders()
            guard !all.contains(where: { $0.parentID == id }),
                  !(try meetings()).contains(where: { $0.folderID == id })
            else { throw JottieError.invalid("Move this folder's meetings and subfolders first.") }
            all.removeAll { $0.id == id }
            try write(all, root.appendingPathComponent("folders.json"))
            try invalidateProjection()
        }
    }
    public static func descendants(_ id: UUID, in folders: [Folder]) -> Set<UUID> {
        var result: Set<UUID> = [id]
        var count = 0
        repeat {
            count = result.count
            for folder in folders where folder.parentID.map(result.contains) == true { result.insert(folder.id) }
        } while count != result.count
        return result
    }
    public static func normalise(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
    public func file(_ ids: [UUID], into folderID: UUID?, manual: Bool = true) throws {
        try locked {
            for id in ids {
                var value = try meeting(id)
                value.folderID = folderID; value.manuallyFiled = manual; value.filingReason = nil
                try commit(value)
            }
        }
    }
    public func setRecordingContext(playback: String?, note: String, meetingID: UUID,
                                    microphoneUsage: MicrophoneUsage? = nil, microphoneOwner: String? = nil) throws {
        guard playback == nil || ["speakers", "headphones", "unknown"].contains(playback!), note.count <= 4000 else {
            throw JottieError.invalid("Unsupported recording context.")
        }
        try locked {
            var value = try meeting(meetingID)
            var context = value.recordingContext ?? RecordingContext()
            context.playbackOverride = playback
            context.userNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            context.microphoneUsageOverride = microphoneUsage
            context.microphoneOwnerOverride = microphoneOwner?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard microphoneUsage != .personal || context.microphoneOwnerOverride?.isEmpty == false || context.microphoneOwnerName?.isEmpty == false else {
                throw JottieError.invalid("Enter the owner of this personal microphone.")
            }
            value.recordingContext = context
            try commit(value)
        }
    }
    public func setCleanupPreferences(_ preferences: TranscriptCleanupPreferences, meetingID: UUID, expectedRevision: String) throws {
        try preferences.validate()
        try locked {
            var value = try meeting(meetingID)
            guard value.transcriptRevision == expectedRevision else { throw JottieError.conflict("Transcript changed. Reopen cleanup before continuing.") }
            value.cleanupPreferences = preferences
            try commit(value)
        }
    }
    public func saveCleanupDraft(_ revision: TranscriptCleanupRevision, meetingID: UUID) throws {
        try locked {
            var value = try meeting(meetingID)
            try Self.validateCleanupBase(revision, meeting: value)
            try revision.result.validate(against: value)
            guard revision.selectedChangeIDs == nil, revision.selectedSpeakerIDs == nil else {
                throw JottieError.invalid("An applied cleanup cannot become a draft.")
            }
            value.cleanupDraft = revision
            try commit(value)
        }
    }
    private static func validateCleanupBase(_ revision: TranscriptCleanupRevision, meeting: Meeting) throws {
        guard UUID(uuidString: revision.id) != nil, revision.baseRevision == meeting.transcriptRevision,
              revision.contextRevision == meeting.cleanupContextRevision else {
            throw JottieError.conflict("Transcript, speakers or recording context changed. Generate a fresh cleanup preview.")
        }
    }
    public func discardCleanupDraft(meetingID: UUID) throws {
        try locked { var value = try meeting(meetingID); value.cleanupDraft = nil; try commit(value) }
    }
    public func applyCleanup(meetingID: UUID, draftID: String, changeIDs: Set<String>, speakerIDs: Set<String>) throws {
        try locked {
            var value = try meeting(meetingID)
            guard var revision = value.cleanupDraft, revision.id == draftID else { throw JottieError.conflict("This cleanup preview is no longer current.") }
            try Self.validateCleanupBase(revision, meeting: value)
            try revision.result.validate(against: value)
            guard !changeIDs.isEmpty || !speakerIDs.isEmpty,
                  changeIDs.isSubset(of: Set(revision.result.changes.map(\.id))),
                  speakerIDs.isSubset(of: Set(revision.result.speakerSuggestions.map(\.id))) else {
                throw JottieError.invalid("Choose changes from the current cleanup preview.")
            }
            let changes = revision.result.changes.filter { changeIDs.contains($0.id) }
            let updated = try revision.result.projectedSegments(against: value, selecting: changeIDs)
            var sourceMap = value.transcriptSourceSegmentIDs ?? [:]
            for change in changes where !change.replacementText.isEmpty {
                sourceMap[change.segmentID] = change.sourceIDs.flatMap { value.transcriptSourceSegmentIDs?[$0] ?? [$0] }
            }
            guard !updated.isEmpty else { throw JottieError.invalid("Cleanup cannot remove the whole transcript.") }
            let remaining = Set(updated.map(\.id))
            var assigned = Set<String>()
            let mergedOwners = Dictionary(uniqueKeysWithValues: changes.filter { !$0.replacementText.isEmpty }.flatMap { change in change.sourceIDs.map { ($0, change.segmentID) } })
            for suggestion in revision.result.speakerSuggestions where speakerIDs.contains(suggestion.id) {
                var targets = Set<String>()
                for id in suggestion.segmentIDs {
                    let target = mergedOwners[id] ?? id
                    guard remaining.contains(target),
                          let original = value.segments.first(where: { $0.id == id }),
                          value.speakerAttributions?[id]?.method != "manual",
                          value.speakerNames[original.speaker]?.isEmpty != false,
                          !value.hasNamedSourceLabel(original.speaker) else {
                        throw JottieError.conflict("A speaker suggestion overlaps another selection, a removed passage or an existing manual assignment.")
                    }
                    if targets.insert(target).inserted, !assigned.insert(target).inserted {
                        throw JottieError.conflict("Speaker suggestions overlap. Select one identity per passage.")
                    }
                    let people = (value.participantContext ?? []).filter { NameAliases.normalise($0.name) == NameAliases.normalise(suggestion.name) }
                    let person = people.count == 1 ? people.first : nil
                    value.speakerAttributions = value.speakerAttributions ?? [:]
                    value.speakerAttributions?[id] = SpeakerAttribution(name: suggestion.name, jobTitle: person?.jobTitle,
                        employeeID: person?.employeeID, method: "manual", confidence: suggestion.confidence,
                        basis: ["reviewed_cleanup"], evidence: suggestion.evidence, analysisRevision: revision.id)
                    let assignment = value.speakerAttributions?[id]
                    value.speakerAttributions?[target] = assignment
                }
            }
            if updated != value.segments {
                if value.cleanupOriginalSegments == nil { value.cleanupOriginalSegments = value.segments }
                value.transcriptSourceSegmentIDs = sourceMap.filter { key, _ in updated.contains { $0.id == key } }
                value.segments = updated
                value.transcriptRevision = Codec.hash(try Codec.encode(updated))
                value.analysis = nil
                value.sourceMetadata = value.sourceMetadata ?? [:]
                value.sourceMetadata?["cleanupNeedsSummary"] = "true"
                // Manual identities and separately sourced acoustic identities survive text cleanup.
                value.speakerAttributions = PreparationIdentity.retainingAfterTextChange(value.speakerAttributions ?? [:], segments: updated, sourceMap: sourceMap)
                if speakerIDs.isEmpty { let identityRevision = value.summaryIdentityRevision; value.preparation?.identityRevision = identityRevision }
            }
            revision.selectedChangeIDs = changeIDs.sorted(); revision.selectedSpeakerIDs = speakerIDs.sorted()
            value.activeCleanup = revision; value.cleanupDraft = nil
            try commit(value)
        }
    }
    /// Saves passage text and user assignments together, against the editor's snapshot.
    /// IDs, timing and acoustic labels remain stable so existing source links still resolve.
    public func editTranscript(meetingID: UUID, text: [String: String], assignments: [String: SpeakerAttribution],
                               expectedRevision: String, expectedSpeakerRevision: String) throws {
        try locked {
            let value = try meeting(meetingID)
            guard value.transcriptRevision == expectedRevision, value.speakerRevision == expectedSpeakerRevision else {
                throw JottieError.conflict("Transcript or speakers changed while editing. Reopen the editor to use the latest version.")
            }
            try commitTranscriptEdits(value, text: text, assignments: assignments)
        }
    }
    public func editTranscriptPassage(meetingID: UUID, segmentID: String, text: String, expectedText: String) throws {
        try locked {
            let value = try meeting(meetingID)
            guard let passage = value.segments.first(where: { $0.id == segmentID }) else {
                throw JottieError.conflict("This passage is no longer in the transcript.")
            }
            if passage.text == text { return }
            guard passage.text == expectedText else {
                throw JottieError.conflict("This passage changed elsewhere. Your edit has been kept here for review.")
            }
            try commitTranscriptEdits(value, text: [segmentID: text], assignments: [:])
        }
    }
    public func assignTranscriptSpeaker(meetingID: UUID, label: String, assignment: SpeakerAttribution) throws {
        try locked {
            let value = try meeting(meetingID)
            let passages = value.segments.filter { $0.speaker == label }
            guard !passages.isEmpty else { throw JottieError.conflict("This speaker is no longer in the transcript.") }
            try commitTranscriptEdits(value, text: [:], assignments: Dictionary(uniqueKeysWithValues: passages.map { ($0.id, assignment) }))
        }
    }
    private func commitTranscriptEdits(_ meeting: Meeting, text: [String: String], assignments: [String: SpeakerAttribution]) throws {
        var value = meeting
        let ids = Set(value.segments.map(\.id))
        guard Set(text.keys).isSubset(of: ids), Set(assignments.keys).isSubset(of: ids),
              text.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              assignments.values.allSatisfy({ $0.method == "manual" }) else {
            throw JottieError.invalid("Use existing passages, non-empty text and manual speaker assignments.")
        }
        let updated = value.segments.map { segment in
            var result = segment
            if let replacement = text[segment.id] { result.text = replacement }
            return result
        }
        let textChanged = updated != value.segments
        var speakers = value.speakerAttributions ?? [:]
        let originalIDs = Set(value.originalTranscript.map(\.id))
        let sharedSources = value.sharedReconstructionSourceIDs
        for (id, assignment) in assignments {
            let name = assignment.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let role = assignment.jobTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = SpeakerAttribution(name: name, jobTitle: name.isEmpty || role?.isEmpty == true ? nil : role,
                employeeID: name.isEmpty ? nil : assignment.employeeID, method: "manual")
            let sourceIDs = (value.transcriptSourceSegmentIDs?[id] ?? []).filter { !sharedSources.contains($0) }
            for target in [id] + sourceIDs where ids.contains(target) || originalIDs.contains(target) {
                speakers[target] = clean
            }
        }
        guard textChanged || speakers != (value.speakerAttributions ?? [:]) else { return }
        if textChanged {
            if value.cleanupOriginalSegments == nil { value.cleanupOriginalSegments = value.segments }
            value.segments = updated
            value.transcriptRevision = Codec.hash(try Codec.encode(updated))
            value.analysis = nil
            speakers = PreparationIdentity.retainingAfterTextChange(speakers, segments: updated, sourceMap: value.transcriptSourceSegmentIDs ?? [:])
            value.sourceMetadata = value.sourceMetadata ?? [:]
            value.sourceMetadata?["cleanupNeedsSummary"] = "true"
            value.sourceMetadata?["transcriptManuallyEdited"] = "true"
        }
        value.speakerAttributions = speakers.isEmpty ? nil : speakers
        if textChanged && assignments.isEmpty { let identityRevision = value.summaryIdentityRevision; value.preparation?.identityRevision = identityRevision }
        value.cleanupDraft = nil
        try commit(value)
    }
    public func restoreOriginalTranscript(meetingID: UUID, expectedRevision: String) throws {
        try locked {
            var value = try meeting(meetingID)
            guard value.transcriptRevision == expectedRevision else { throw JottieError.conflict("Transcript changed. Reopen it before restoring.") }
            guard let original = value.cleanupOriginalSegments else { return }
            value.segments = original; value.transcriptRevision = Codec.hash(try Codec.encode(original))
            value.cleanupOriginalSegments = nil; value.transcriptSourceSegmentIDs = nil; value.activeCleanup = nil; value.cleanupDraft = nil; value.analysis = nil
            value.sourceMetadata = value.sourceMetadata ?? [:]; value.sourceMetadata?["cleanupNeedsSummary"] = "true"
            value.sourceMetadata?["transcriptManuallyEdited"] = nil
            value.sourceMetadata?["automaticCleanupSuppressed"] = "true"
            value.speakerAttributions = value.speakerAttributions?.filter { ["manual", "voice", "source"].contains($0.value.method) }
            try commit(value)
        }
    }
    public func cleanupHistory(meetingID: UUID) throws -> [TranscriptCleanupRevision] {
        let directory = meetingDirectory(meetingID).appendingPathComponent("CleanupHistory")
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.map { try read(TranscriptCleanupRevision.self, $0) }.sorted { $0.createdAt > $1.createdAt }
    }
    public func setStarred(_ starred: Bool, meetingID: UUID) throws {
        try locked {
            var value = try meeting(meetingID)
            value.starred = starred
            try commit(value)
        }
    }
    public func setSpeakers(names: [String: String], roles: [String: String], meetingID: UUID) throws {
        try locked {
            var value = try meeting(meetingID)
            let labels = Set(value.segments.map(\.speaker))
            guard Set(names.keys).isSubset(of: labels), Set(roles.keys).isSubset(of: labels) else {
                throw JottieError.invalid("Unknown speaker.")
            }
            for (label, name) in names {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                value.speakerNames[label] = trimmed.isEmpty ? nil : trimmed
            }
            value.speakerRoles = roles.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            try commit(value)
        }
    }
    public func setSpeakerAssignment(segmentIDs: [String], name: String, role: String?, employeeID: String?, meetingID: UUID, expectedRevision: String? = nil) throws {
        try locked {
            var value = try meeting(meetingID)
            guard expectedRevision == nil || expectedRevision == value.transcriptRevision else { throw JottieError.conflict("Transcript changed while correcting speakers. Reopen the correction and retry.") }
            let ids = Set(value.segments.map(\.id))
            guard !segmentIDs.isEmpty, Set(segmentIDs).isSubset(of: ids) else { throw JottieError.invalid("Unknown transcript passage.") }
            var assignments = value.speakerAttributions ?? [:]
            let originalIDs = Set(value.originalTranscript.map(\.id))
            let sharedSources = value.sharedReconstructionSourceIDs
            let targets = Set(segmentIDs).union(segmentIDs.flatMap { value.transcriptSourceSegmentIDs?[$0] ?? [] }.filter { !sharedSources.contains($0) })
            for id in targets where ids.contains(id) || originalIDs.contains(id) {
                assignments[id] = SpeakerAttribution(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    jobTitle: role, employeeID: employeeID, method: "manual")
            }
            value.speakerAttributions = assignments
            try commit(value)
        }
    }
    public func setCalendarContext(_ context: CalendarEventContext?, meetingID: UUID) throws {
        try locked {
            var meeting = try self.meeting(meetingID)
            if context == nil, let previous = meeting.calendarContext {
                let fallback = "Recording · " + meeting.startedAt.formatted(date: .abbreviated, time: .shortened)
                // Keep analysis revisions intact; replace only the exact invitation-derived title.
                if meeting.dismissedCalendarTitle == nil || meeting.analysis?.analysis.title == previous.title {
                    meeting.dismissedCalendarTitle = previous.title
                }
                if meeting.title == previous.title { meeting.title = fallback }
            }
            meeting.calendarContext = context; meeting.calendarContextManuallySet = true
            meeting.participants = context?.invitees ?? []; meeting.participantContext = nil
            try commit(meeting)
        }
    }
    public func setParticipantContext(_ context: [ParticipantIdentity], meetingID: UUID) throws -> Meeting {
        try locked {
            var value = try meeting(meetingID)
            let updated = context.isEmpty ? nil : context
            guard value.participantContext != updated else { return value }
            value.participantContext = updated
            try commit(value)
            return value
        }
    }
    public func setSpeaker(_ label: String, name: String, meetingID: UUID) throws {
        try locked {
            var value = try meeting(meetingID)
            guard value.segments.contains(where: { $0.speaker == label }) else { throw JottieError.invalid("Unknown speaker.") }
            value.speakerNames[label] = name.trimmingCharacters(in: .whitespacesAndNewlines)
            // Keep the source text; a correction requires explicit re-analysis.
            try commit(value)
        }
    }
    public func apply(_ revision: AnalysisRevision, to id: UUID, identityRevision: String? = nil) throws {
        try locked {
            var value = try meeting(id)
            guard value.transcriptRevision == revision.transcriptRevision else { throw JottieError.conflict("Transcript changed during analysis.") }
            try revision.analysis.validate(segments: value.segments)
            let identityBasis = identityRevision ?? value.summaryIdentityRevision
            value.sourceMetadata = value.sourceMetadata ?? [:]
            value.sourceMetadata?["summaryIdentityRevision"] = identityBasis
            if revision.analysis.speakerCandidates?.isEmpty == false {
                value = SpeakerReconciliation.applying(revision, to: value)
            }
            value.analysis = revision
            value.sourceMetadata?["cleanupNeedsSummary"] = nil
            if !value.manuallyFiled {
                let tag = revision.analysis.primaryTag.map(Self.normalise)
                let matches = try folders().filter { folder in
                    tag != nil && ([folder.name] + folder.aliases).contains { Self.normalise($0) == tag }
                }
                value.folderID = matches.count == 1 ? matches[0].id : nil
                value.filingReason = matches.count == 1 ? nil : (matches.isEmpty ? "No folder matches the primary tag." : "More than one folder matches the primary tag.")
            }
            try commit(value)
        }
    }
    private struct TrashReceipt: Codable { var trashedAt: Date }
    func retiredSources() throws -> Set<String> {
        let file = root.appendingPathComponent("retired-sources.json")
        return FileManager.default.fileExists(atPath: file.path) ? try read(Set<String>.self, file) : []
    }
    public func shouldImportAmanu(_ directory: URL) throws -> Bool {
        let sourceID = Codec.hash(directory.standardizedFileURL.path)
        return try !retiredSources().contains(sourceID)
    }
    public enum CaptureSourceStatus: Sendable, Equatable { case active, trashed, deleted }
    /// A retired capture must not be resurrected by background scanning, but
    /// its receipt must not block a deliberate fresh import after permanent deletion.
    public func captureSourceStatus(_ directory: URL) throws -> CaptureSourceStatus {
        let sourceID = Codec.hash(directory.standardizedFileURL.path)
        let evaluate = { () throws -> CaptureSourceStatus in
            let trash = self.root.appendingPathComponent("Trash")
            if FileManager.default.fileExists(atPath: trash.path),
               try self.trashItems(now: Date()).contains(where: { $0.meeting.sourceID == sourceID }) { return .trashed }
            guard try self.retiredSources().contains(sourceID) else { return .active }
            // Recovery may have committed a restoration before clearing its tombstone.
            if try self.meetings().contains(where: { $0.sourceID == sourceID }) { return .active }
            return .deleted
        }
        if readOnly { return try evaluate() }
        return try locked(evaluate)
    }
    /// Old un-timestamped Trash gets a full grace period from first discovery.
    private func trashItems(now: Date) throws -> [TrashEntry] {
        let items = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Trash"), includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]).compactMap { directory -> TrashEntry? in
            let file = directory.appendingPathComponent("meeting.json")
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            let meeting = try read(Meeting.self, file)
            let receipt = directory.appendingPathComponent("trash.json")
            let timestamp: Date
            if FileManager.default.fileExists(atPath: receipt.path) { timestamp = try read(TrashReceipt.self, receipt).trashedAt }
            else { timestamp = now; if !readOnly { try write(TrashReceipt(trashedAt: now), receipt) } }
            return TrashEntry(id: directory.lastPathComponent, meeting: meeting, trashedAt: timestamp)
        }.sorted { $0.trashedAt > $1.trashedAt }
        if !readOnly {
            let prior = try retiredSources()
            let updated = prior.union(items.map { $0.meeting.sourceID })
            if prior != updated { try write(updated, root.appendingPathComponent("retired-sources.json")) }
        }
        return items
    }
    public func trashEntries(now: Date = Date()) throws -> [TrashEntry] {
        if readOnly { return try trashItems(now: now) }
        return try locked { try trashItems(now: now) }
    }
    public func trash(_ ids: [UUID], now: Date = Date()) throws {
        try locked {
            for id in Set(ids) {
                let value = try meeting(id)
                // Prevent the capture scanner from resurrecting a deleted source, even after expiry.
                var retired = try retiredSources(); retired.insert(value.sourceID)
                try write(retired, root.appendingPathComponent("retired-sources.json"))
                let destination = root.appendingPathComponent("Trash/\(id.uuidString)-\(UUID().uuidString)")
                try write(TrashReceipt(trashedAt: now), meetingDirectory(id).appendingPathComponent("trash.json"))
                try FileManager.default.moveItem(at: meetingDirectory(id), to: destination)
                try index?.write { db in
                    try db.execute(sql: "DELETE FROM meeting_search WHERE rowid = (SELECT rowid FROM meeting_catalog WHERE id=?)", arguments: [id.uuidString])
                    try db.execute(sql: "DELETE FROM meeting_catalog WHERE id = ?", arguments: [id.uuidString])
                    try db.execute(sql: "DELETE FROM tag_catalog WHERE meetingID = ?", arguments: [id.uuidString])
                    try db.execute(sql: "DELETE FROM action_catalog WHERE meetingID = ?", arguments: [id.uuidString])
                }
            }
            try invalidateProjection()
        }
    }
    public func restoreTrash(_ entryID: String) throws {
        try locked {
            guard let item = try trashItems(now: Date()).first(where: { $0.id == entryID }) else { throw JottieError.invalid("Trash item no longer exists.") }
            let destination = meetingDirectory(item.meeting.id)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw JottieError.conflict("A meeting with this ID already exists.") }
            var meeting = item.meeting
            if let folderID = meeting.folderID, try !folders().contains(where: { $0.id == folderID }) { meeting.folderID = nil }
            try FileManager.default.moveItem(at: root.appendingPathComponent("Trash").appendingPathComponent(item.id), to: destination)
            try commit(meeting)
            var retired = try retiredSources(); retired.remove(meeting.sourceID)
            try write(retired, root.appendingPathComponent("retired-sources.json"))
        }
    }
    /// Called at launch and while running. Never touches publication receipts or remote copies.
    @discardableResult public func purgeTrash(now: Date = Date(), emptyAll: Bool = false) throws -> Int {
        try locked {
            let expired = try trashItems(now: now).filter { emptyAll || $0.expiresAt <= now }
            for item in expired {
                var retired = try retiredSources(); retired.insert(item.meeting.sourceID)
                try write(retired, root.appendingPathComponent("retired-sources.json"))
                try VoiceEvidenceStorage(root: root, testKey: voiceStorageKey).remove(item.meeting.sourceID)
                try FileManager.default.removeItem(at: root.appendingPathComponent("Trash").appendingPathComponent(item.id))
            }
            if !expired.isEmpty { try invalidateProjection() }
            return expired.count
        }
    }
    private func updateIndex(_ meeting: Meeting) throws {
        let span = diagnostics.begin(.projectionWrite); defer { diagnostics.end(span) }
        guard !readOnly else { return }
        let stamp = Self.meetingStamp(meetingDirectory(meeting.id))
        try index?.write { db in
            try Self.indexMeeting(meeting, stamp: stamp, db: db)
            try Self.advanceProjection(db)
        }
    }
    public func rebuildIndex() throws { try reconcileProjection(force: true) }
    public func reconcile() throws { try reconcileProjection() }
    public func search(_ query: SearchQuery) throws -> [SearchHit] {
        if try ensureProjection(checkExternalChanges: true) {
            do {
                return try projectedHits(query).map { row in
                    let value = try meeting(UUID(uuidString: row["id"])!)
                    let excerpt: String = row["excerpt"]
                    return SearchHit(meeting: value, snippet: excerpt.isEmpty ? MeetingOverview(value).excerpt : excerpt)
                }
            } catch { diagnostics.measure(.projectionSQLFailure) { } }
        }
        return try canonicalSearch(query)
    }
    public func context(_ folderID: UUID) throws -> FolderContext? {
        let path = root.appendingPathComponent("Contexts/\(folderID.uuidString)/current.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try read(FolderContext.self, path)
    }
    public static func contextFingerprint(folder: Folder, folders: [Folder], meetings: [Meeting], settings: LibrarySettings = LibrarySettings()) -> String {
        let subtree = descendants(folder.id, in: folders)
        let parts = meetings.compactMap { meeting -> String? in
            guard meeting.folderID.map(subtree.contains) == true, let analysis = meeting.analysis else { return nil }
            return "\(meeting.id):\(meeting.transcriptRevision):\(analysis.id)"
        }.sorted()
        let tree = folders.filter { subtree.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        return Codec.hash("folder-context-v2\n" + settings.contextRevision + parts.joined(separator: "\n") + ((try? String(decoding: Codec.encode(tree), as: UTF8.self)) ?? ""))
    }
    public func saveContext(_ context: FolderContext) throws {
        try locked {
            let allFolders = try folders()
            guard let folder = allFolders.first(where: { $0.id == context.folderID }),
                  context.inputRevision == Self.contextFingerprint(folder: folder, folders: allFolders, meetings: try meetings(), settings: try settings())
            else { throw JottieError.conflict("Folder membership changed during context generation.") }
            let dir = root.appendingPathComponent("Contexts/\(context.folderID.uuidString)")
            try Self.directory(dir); try Self.directory(dir.appendingPathComponent("History"))
            try write(context, dir.appendingPathComponent("History/\(context.inputRevision).json"))
            try Data(context.markdown.utf8).write(to: dir.appendingPathComponent("context.md"), options: .atomic)
            try write(context, dir.appendingPathComponent("current.json"))
            try invalidateProjection()
        }
    }
    public func export(_ ids: [UUID], to destination: URL) throws {
        try Self.directory(destination)
        for id in ids {
            let value = try meeting(id)
            let path = destination.appendingPathComponent("\(value.id.uuidString).md")
            guard !FileManager.default.fileExists(atPath: path.path) else { throw JottieError.conflict("An export for this meeting already exists.") }
            try Data(value.markdown.utf8).write(to: path, options: .withoutOverwriting)
        }
    }
    /// Copies only prepared text/metadata; never traverses source audio or logs.
    @discardableResult public func importAmanu(_ directory: URL, defaultSpeakerName: String? = nil) throws -> Meeting {
        struct Source: Decodable {
            struct Part: Decodable { var speaker: String; var start_ms: Int; var end_ms: Int; var text: String }
            var segments: [Part]
            var engine: String?
            var model: String?
            var created_at: String?
        }
        let data = try Data(contentsOf: directory.appendingPathComponent("transcript.json"))
        guard data.count <= 64_000_000 else { throw JottieError.invalid("Transcript is too large to import.") }
        let source = try JSONDecoder().decode(Source.self, from: data)
        let metaData = try Data(contentsOf: directory.appendingPathComponent("meta.json"))
        let meta = try JSONSerialization.jsonObject(with: metaData) as? [String: Any] ?? [:]
        let calendar = meta["calendar"] as? [String: Any] ?? [:]
        let sourceID = Codec.hash(directory.standardizedFileURL.path)
        guard try !retiredSources().contains(sourceID) else { throw JottieError.conflict("This source is in Jottie Trash or was deleted.") }
        let started = (meta["started"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0)
        let parts = source.segments.enumerated().map {
            Segment(id: "s\($0.offset + 1)", speaker: $0.element.speaker, startMS: $0.element.start_ms,
                    endMS: $0.element.end_ms, text: $0.element.text)
        }
        var value = Meeting(sourceID: sourceID, title: meta["title"] as? String ?? calendar["title"] as? String ?? directory.lastPathComponent,
                            startedAt: started, segments: parts, participants: calendar["attendeeIdentities"] as? [String] ?? calendar["attendees"] as? [String] ?? [])
        if let snapshot = calendar["snapshot"], let encoded = try? JSONSerialization.data(withJSONObject: snapshot) {
            value.calendarContext = try? Codec.decode(CalendarEventContext.self, from: encoded)
        }
        value.sourceMetadata = ["engine": source.engine, "model": source.model, "createdAt": source.created_at,
                                "recordingApp": meta["app"] as? String, "trigger": meta["trigger"] as? String,
                                "speakerSeparation": meta["local_speaker_separation"] as? String,
                                "transcriptSHA256": Codec.hash(data)].compactMapValues { $0 }
        value.sourceMetadata?["backgroundCleanupRevision"] = value.transcriptRevision
        if let context = meta["recording_context"], let data = try? JSONSerialization.data(withJSONObject: context) {
            value.recordingContext = try? Codec.decode(RecordingContext.self, from: data)
        }
        if value.recordingContext == nil, let capture = meta["mic_capture"] as? [String: Any] {
            var context = RecordingContext()
            context.routes = [AudioRouteContext(at: started,
                input: AudioDeviceContext(name: capture["input_device"] as? String, source: "legacy_capture"),
                output: AudioDeviceContext(name: capture["output_device"] as? String, source: "legacy_capture"), outputSource: "system_default")]
            value.recordingContext = context
        }
        if let cancellation = meta["audio_echo_cancellation"] as? [String: Any] {
            if value.recordingContext == nil { value.recordingContext = RecordingContext() }
            value.recordingContext?.echoCancellation = cancellation["processor"] as? String
        }
        if let filter = meta["echo_filter"] as? [String: Any], let count = filter["dropped_segments"] as? Int {
            if value.recordingContext == nil { value.recordingContext = RecordingContext() }
            value.recordingContext?.echoSegmentsRemoved = count
        }
        if let summary = try? Data(contentsOf: directory.appendingPathComponent("summary.md")), summary.count <= 8_000_000 {
            value.importedSummary = String(data: summary, encoding: .utf8)
        }
        if let namesData = try? Data(contentsOf: directory.appendingPathComponent("speakers.json")),
           let names = try? JSONSerialization.jsonObject(with: namesData) as? [String: Any],
           let speakers = names["speakers"] as? [String: [String: Any]] {
            value.speakerNames = speakers.compactMapValues { $0["name"] as? String }
        }
        // Track ownership is captured explicitly with the recording. A configured
        // account name alone cannot identify everyone using a shared microphone.

        return try locked {
            guard try !retiredSources().contains(sourceID) else { throw JottieError.conflict("This source is in Jottie Trash or was deleted.") }
            func keepOriginal(_ id: UUID) throws {
                let history = meetingDirectory(id).appendingPathComponent("SourceTranscriptHistory")
                try Self.directory(history)
                let file = history.appendingPathComponent("\(Codec.hash(data)).json")
                if !FileManager.default.fileExists(atPath: file.path) { try data.write(to: file, options: .atomic) }
            }
            let all = try meetings()
            if var existing = all.first(where: { $0.sourceID == sourceID || ($0.transcriptRevision == value.transcriptRevision && $0.startedAt == started) }) {
                try keepOriginal(existing.id)
                var changed = false
                let originalRevision = existing.cleanupOriginalSegments.map { Codec.hash((try? Codec.encode($0)) ?? Data()) }
                if existing.sourceMetadata?["mcpTranscriptReplaced"] != "true", existing.transcriptRevision != value.transcriptRevision && originalRevision != value.transcriptRevision {
                    existing.cleanupOriginalSegments = nil; existing.transcriptSourceSegmentIDs = nil; existing.activeCleanup = nil; existing.cleanupDraft = nil
                    existing.speakerAttributions = existing.speakerAttributions?.filter { id, attribution in
                        attribution.method == "manual" && existing.segments.first(where: { $0.id == id }) == value.segments.first(where: { $0.id == id })
                    }
                    existing.segments = value.segments; existing.transcriptRevision = value.transcriptRevision; existing.analysis = nil
                    // Preserve user corrections for channels that still exist; source naming fills only missing names.
                    let labels = Set(value.segments.map(\.speaker))
                    existing.speakerNames = existing.speakerNames.filter { labels.contains($0.key) }
                    for (label, name) in value.speakerNames where existing.speakerNames[label] == nil { existing.speakerNames[label] = name }
                    existing.sourceMetadata = value.sourceMetadata
                    existing.importedSummary = value.importedSummary
                    changed = true
                }
                if var context = value.recordingContext {
                    context.playbackOverride = existing.recordingContext?.playbackOverride
                    context.userNote = existing.recordingContext?.userNote
                    context.microphoneUsageOverride = existing.recordingContext?.microphoneUsageOverride
                    context.microphoneOwnerOverride = existing.recordingContext?.microphoneOwnerOverride
                    if existing.recordingContext != context { existing.recordingContext = context; changed = true }
                }
                if existing.calendarContextManuallySet != true, value.calendarContext != nil || !value.participants.isEmpty {
                    if existing.participants != value.participants { existing.participants = value.participants; existing.participantContext = nil; changed = true }
                    if let context = value.calendarContext, existing.calendarContext != context { existing.calendarContext = context; changed = true }
                }
                if existing.sourceMetadata?["mcpTranscriptReplaced"] != "true", existing.importedSummary == nil && value.importedSummary != nil { existing.importedSummary = value.importedSummary; changed = true }
                let owned = PreparationIdentity.applyingMicrophoneSetup(to: existing)
                if owned.speakerAttributions != existing.speakerAttributions || owned.voiceSuggestions != existing.voiceSuggestions { existing = owned; changed = true }
                if changed { try commit(existing) }
                return existing
            }
            try keepOriginal(value.id)
            value = PreparationIdentity.applyingMicrophoneSetup(to: value)
            try commit(value)
            return value
        }
    }

    public func importTranscripts(from urls: [URL]) throws -> TranscriptImportReport {
        let scan = try TranscriptDocuments.scan(urls, excluding: root)
        var report = TranscriptImportReport(); report.failures = scan.failures
        for directory in scan.legacy {
            do {
                let previous = Set(try meetings().map(\.id))
                let value = try importAmanu(directory)
                if previous.contains(value.id) { report.unchanged += 1 } else { report.imported += 1 }
            } catch { report.failures.append("\(directory.lastPathComponent): \(error.localizedDescription)") }
        }
        for url in scan.files {
            do {
                let document = try TranscriptDocuments.text(url)
                guard !document.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let sourceID = Codec.hash("document:" + url.standardizedFileURL.path)
                let parsed = DocumentSpeakerTurns.parse(document.text)
                let segments = parsed?.segments ?? [Segment(id: "s1", speaker: "unknown", text: document.text)]
                let changed = try locked {
                    let existing = try meetings().first { $0.sourceID == sourceID || $0.sourceMetadata?["documentSHA256"] == document.digest }
                    var value = existing ?? Meeting(sourceID: sourceID, title: url.deletingPathExtension().lastPathComponent,
                        startedAt: parsed?.startedAt ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date(), segments: segments)
                    if let existing, existing.sourceMetadata?["documentSHA256"] == document.digest,
                       existing.sourceMetadata?["documentParserRevision"] == DocumentSpeakerTurns.revision { return false }
                    try replaceDocumentSegments(in: &value, with: segments)
                    if let started = parsed?.startedAt { value.startedAt = started }
                    var metadata = value.sourceMetadata ?? [:]
                    metadata["documentSHA256"] = document.digest
                    metadata["importFormat"] = url.pathExtension.lowercased()
                    metadata["documentParserRevision"] = DocumentSpeakerTurns.revision
                    metadata["backgroundCleanupRevision"] = value.transcriptRevision
                    if let parsed { metadata["documentPreamble"] = parsed.preamble }
                    value.sourceMetadata = metadata
                    let history = meetingDirectory(value.id).appendingPathComponent("SourceTextHistory")
                    try Self.directory(history)
                    try Data(document.text.utf8).write(to: history.appendingPathComponent(document.digest + ".txt"), options: .atomic)
                    try commit(value)
                    return true
                }
                if changed { report.imported += 1 } else { report.unchanged += 1 }
            } catch { report.failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
        return report
    }

    /// Upgrades the old single-passage projection from already retained text.
    /// Never reaches Downloads, contacts a model or guesses how to redistribute
    /// user corrections across newly split passages.
    func repairStoredDocumentTurns(_ meetings: [Meeting]) throws -> Bool {
        var repaired = false
        for var value in meetings {
            guard value.sourceMetadata?["documentParserRevision"] != DocumentSpeakerTurns.revision,
                  let digest = value.sourceMetadata?["documentSHA256"], digest.count == 64, digest.allSatisfy(\.isHexDigit),
                  value.segments.count == 1, value.segments[0].speaker == "unknown",
                  value.speakerNames.isEmpty, (value.speakerRoles ?? [:]).isEmpty,
                  !(value.speakerAttributions ?? [:]).values.contains(where: { $0.method == "manual" }) else { continue }
            let source = meetingDirectory(value.id).appendingPathComponent("SourceTextHistory/\(digest).txt")
            guard let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64_000_000,
                  let bytes = try? Data(contentsOf: source), bytes.count <= 64_000_000,
                  let text = String(data: bytes, encoding: .utf8), text == value.segments[0].text,
                  let parsed = DocumentSpeakerTurns.parse(text) else { continue }
            try replaceDocumentSegments(in: &value, with: parsed.segments)
            value.sourceMetadata?["documentParserRevision"] = DocumentSpeakerTurns.revision
            value.sourceMetadata?["documentPreamble"] = parsed.preamble
            if let started = parsed.startedAt { value.startedAt = started }
            try commit(value); repaired = true
        }
        return repaired
    }
    private func replaceDocumentSegments(in value: inout Meeting, with segments: [Segment]) throws {
        let revision = Codec.hash(try Codec.encode(segments))
        guard value.transcriptRevision != revision else { return }
        value.cleanupOriginalSegments = nil; value.transcriptSourceSegmentIDs = nil; value.activeCleanup = nil; value.cleanupDraft = nil
        value.sourceMetadata?["cleanupNeedsSummary"] = nil
        value.sourceMetadata?["transcriptManuallyEdited"] = nil
        let previous = Dictionary(uniqueKeysWithValues: value.segments.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        value.speakerAttributions = value.speakerAttributions?.filter { id, attribution in
            attribution.method == "manual" && previous[id] == current[id]
        }
        let labels = Set(segments.map(\.speaker))
        value.speakerNames = value.speakerNames.filter { labels.contains($0.key) }
        value.speakerRoles = value.speakerRoles?.filter { labels.contains($0.key) }
        value.segments = segments; value.transcriptRevision = revision; value.analysis = nil
    }
}
