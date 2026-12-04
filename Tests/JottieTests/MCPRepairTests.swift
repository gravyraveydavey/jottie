import Foundation
import Testing
import MCP
import JottieModels
import JottieLibrary
@testable import JottieMCP

private func repairRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-mcp-repair-\(UUID())")
    try LibraryStore.directory(root); return root
}
private func call(_ server: JottieServer, _ name: String, _ arguments: [String: Value]) async throws -> [String: Any] {
    let result = try await server.call(name: name, arguments: arguments)
    return try JSONSerialization.jsonObject(with: Data(result.utf8)) as! [String: Any]
}

@Test func mcpRepairPreservesCombinedOriginalAndRejectsConcurrentEdits() async throws {
    let root = try repairRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    let folder = Folder(name: "Project"); try await store.saveFolder(folder)
    var meeting = Meeting(sourceID: "capture", title: "Combined", startedAt: Date(timeIntervalSince1970: 1_794_493_800), segments: [Segment(id: "s1", speaker: "me", text: "Both meetings")])
    meeting.folderID = folder.id; meeting.manuallyFiled = true; meeting.starred = true; meeting.importedSummary = "Obsolete combined summary"
    try await store.save(meeting)
    let server = try JottieServer(root: root, allowWrites: true)
    let before = try await call(server, "get_meeting", ["meetingID": .string(meeting.id.uuidString)])
    let expected = before["meetingRevision"] as! String
    let result = try await call(server, "replace_transcript", ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(expected),
        "markdown": .string("[0:13] Alex: First meeting.\n\n[1:02] Sam: A continuation\nacross lines."), "title": .string("First meeting")])
    let saved = try await store.meeting(meeting.id)
    #expect(saved.id == meeting.id && saved.folderID == folder.id && saved.manuallyFiled && saved.starred == true)
    #expect(saved.segments.count == 2 && saved.segments[1].text == "A continuation\nacross lines.")
    #expect(saved.segments[0].startMS == 13_000)
    #expect(saved.originalTranscript == meeting.segments)
    #expect(saved.analysis == nil && saved.importedSummary == nil)
    #expect(saved.sourceMetadata?["cleanupNeedsSummary"] == "true")
    let snapshot = store.meetingDirectory(meeting.id).appendingPathComponent("MeetingHistory/\(expected).json")
    #expect(try Codec.decode(Meeting.self, from: Data(contentsOf: snapshot)) == meeting)
    await #expect(throws: (any Error).self) {
        try await call(server, "replace_transcript", ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(expected), "markdown": .string("Stale replacement")])
    }
    try await store.setStarred(false, meetingID: meeting.id)
    await #expect(throws: (any Error).self) {
        try await call(server, "replace_transcript", ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(result["meetingRevision"] as! String), "markdown": .string("Would overwrite GUI metadata")])
    }
}

@Test func mcpImportOffsetsTimestampsAndRetriesWithoutDuplicates() async throws {
    let root = try repairRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let server = try JottieServer(root: root, allowWrites: true), store = try LibraryStore(root: root)
    let id = UUID()
    let args: [String: Value] = ["requestID": .string(id.uuidString), "title": .string("Second meeting"), "startedAt": .string("2026-11-12T15:00:00Z"),
        "markdown": .string("[30:42] Alex: Second meeting\n\n[91:05] Sam: Goodbye"), "timestampOffsetSeconds": .int(-1800)]
    let first = try await call(server, "import_transcript", args), retry = try await call(server, "import_transcript", args)
    #expect(first["meetingID"] as? String == retry["meetingID"] as? String)
    #expect(try await store.meetings().count == 1)
    let meeting = try await store.meeting(id)
    #expect(meeting.segments.map(\.startMS) == [42_000, 3_665_000])
    var changed = args; changed["markdown"] = .string("Different content")
    await #expect(throws: (any Error).self) { try await call(server, "import_transcript", changed) }
    var negative = args; negative["requestID"] = .string(UUID().uuidString); negative["timestampOffsetSeconds"] = .int(-1900)
    await #expect(throws: (any Error).self) { try await call(server, "import_transcript", negative) }
    try await store.trash([id])
    await #expect(throws: (any Error).self) { try await call(server, "import_transcript", args) }
}

@Test func mcpCalendarRequiresDiscoveredSelectedInvitationAndRevision() async throws {
    let root = try repairRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.selectedCalendarIDs = ["selected"]; try await store.saveSettings(settings)
    let start = Date(timeIntervalSince1970: 1_794_495_600)
    let event = CalendarEventContext(id: "event", calendarID: "selected", calendarTitle: "Work", title: "Experience map regroup", start: start, end: start.addingTimeInterval(3600), invitees: ["Alex"])
    var other = event; other.id = "other"; other.calendarID = "unselected"
    let events = [event, other]
    let server = try JottieServer(root: root, allowWrites: true, calendarLookup: { _, _, _ in events })
    let meeting = Meeting(sourceID: "test", title: "Recording", segments: [Segment(id: "s1", speaker: "unknown", text: "Speech")]); try await store.save(meeting)
    let args: [String: Value] = ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(try LibraryStore.meetingRevision(meeting)), "eventID": .string("event"), "alignTitleAndStart": .bool(true)]
    await #expect(throws: (any Error).self) { try await call(server, "set_meeting_calendar", args) }
    let formatter = ISO8601DateFormatter()
    let found = try await call(server, "list_calendar_events", ["after": .string(formatter.string(from: start.addingTimeInterval(-1))), "before": .string(formatter.string(from: start.addingTimeInterval(7200)))])
    #expect((found["events"] as? [[String: Any]])?.count == 1)
    _ = try await call(server, "set_meeting_calendar", args)
    let saved = try await store.meeting(meeting.id)
    #expect(saved.calendarContext == event && saved.participants == ["Alex"] && saved.startedAt == event.start && saved.title == event.title)
    #expect(saved.speakerAttributions == nil)
    await #expect(throws: (any Error).self) { try await call(server, "set_meeting_calendar", args) }
    let connectedSnapshot = try JSONDecoder().decode(Value.self, from: Codec.encode(event))
    _ = try await call(server, "set_meeting_calendar", ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(try LibraryStore.meetingRevision(saved)), "calendarEvent": connectedSnapshot])
    let unknownCalendar = try JSONDecoder().decode(Value.self, from: Codec.encode(other))
    let current = try await store.meeting(meeting.id)
    await #expect(throws: (any Error).self) {
        try await call(server, "set_meeting_calendar", ["meetingID": .string(meeting.id.uuidString), "expectedRevision": .string(try LibraryStore.meetingRevision(current)), "calendarEvent": unknownCalendar])
    }
}

@Test func mcpReadOnlyRejectsWritesAndLeavesMissingLibraryUntouched() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-mcp-missing-\(UUID())")
    let server = try JottieServer(root: root)
    await #expect(throws: (any Error).self) { try await call(server, "import_transcript", [:]) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
    #expect(JottieServer.writeTools.allSatisfy { $0.annotations.readOnlyHint == false })
}

@Test func mcpCodexHandshakeAcceptsStructuredExperimentalCapabilities() throws {
    let data = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"codex","version":"1.0"},"capabilities":{"experimental":{"codex":{"toolSearch":true},"scalar":"supported"},"roots":{"listChanged":true}}}}"#.utf8)
    let normalised = try CompatibleTransport.normalise(data)
    let request = try JSONDecoder().decode(Request<Initialize>.self, from: normalised)
    #expect(request.params.capabilities.experimental == ["scalar": "supported"])
    #expect(request.params.capabilities.roots?.listChanged == true)
    let tool = Data(#"{"method":"tools/call","params":{"arguments":{"experimental":{"nested":"transcript text"}}}}"#.utf8)
    #expect(try CompatibleTransport.normalise(tool) == tool)
}

@Test func mcpReplacementSurvivesCaptureRediscovery() async throws {
    let root = try repairRoot(), source = try repairRoot()
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: source) }
    try Data(#"{"segments":[{"speaker":"me","start_ms":0,"end_ms":100,"text":"Combined source"}]}"#.utf8).write(to: source.appendingPathComponent("transcript.json"))
    try Data(#"{"started":"2026-11-12T14:30:00Z","title":"Combined"}"#.utf8).write(to: source.appendingPathComponent("meta.json"))
    try Data("Old combined summary".utf8).write(to: source.appendingPathComponent("summary.md"))
    let store = try LibraryStore(root: root)
    let original = try await store.importAmanu(source)
    let replacement = try await store.replaceTranscript(meetingID: original.id, markdown: "[0:13] Alex: First meeting only", expectedRevision: LibraryStore.meetingRevision(original))
    let rediscovered = try await store.importAmanu(source)
    #expect(rediscovered.segments == replacement.segments)
    #expect(rediscovered.importedSummary == nil)
    #expect(rediscovered.originalTranscript == original.segments)
}

@Test func mcpSearchReflectsExternalCanonicalEditsOnBothConnectionModes() async throws {
    for allowWrites in [false, true] {
        let root = try repairRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let folder = Folder(name: "Synthetic")
        try await store.saveFolder(folder)
        var meeting = Meeting(sourceID: "source", title: "First title", segments: [
            Segment(id: "s0", speaker: "them", text: "The launch is ready.")
        ])
        meeting.folderID = folder.id
        try await store.save(meeting)
        try await store.reconcile()
        let fingerprint = LibraryStore.contextFingerprint(folder: folder, folders: [folder], meetings: [meeting])
        try await store.saveContext(FolderContext(folderID: folder.id, inputRevision: fingerprint, overview: "Synthetic review"))
        try await store.reconcile()
        let server = try JottieServer(root: root, allowWrites: allowWrites)
        let currentContext = try await call(server, "get_folder_context", ["folderID": .string(folder.id.uuidString)])
        #expect(currentContext["stale"] as? Bool == false)
        let page = try await call(server, "search_meetings", ["query": .string("launch"), "limit": .int(1)])
        let hit = try #require((page["meetings"] as? [[String: String]])?.first)
        #expect(hit["meetingID"] == meeting.id.uuidString && hit["revision"] == meeting.transcriptRevision)
        #expect(hit["snippet"]?.contains("launch") == true && page["nextCursor"] as? String == "1")
        meeting.title = "External rename"
        meeting.analysis = AnalysisRevision(transcriptRevision: meeting.transcriptRevision, promptRevision: "synthetic",
            analysis: Analysis(title: meeting.title, summary: "The launch is ready.",
                               summaryEvidence: [Evidence(segmentID: "s0", quote: meeting.segments[0].text)]))
        try Codec.encode(meeting).write(to: store.meetingDirectory(meeting.id).appendingPathComponent("meeting.json"), options: .atomic)
        let changedContext = try await call(server, "get_folder_context", ["folderID": .string(folder.id.uuidString)])
        #expect(changedContext["stale"] as? Bool == true)
        let updated = try await call(server, "search_meetings", ["query": .string("External")])
        #expect((updated["meetings"] as? [[String: String]])?.first?["title"] == meeting.title)
    }
}
