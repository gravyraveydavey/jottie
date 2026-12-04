import AppKit
import SwiftUI
import Testing
import JottieKnowledge
import JottieLibrary
import JottieMCP
import JottieModels
@testable import JottieUI

/// Each line contains the raw milliseconds, in execution order. The first run of
/// each operation warms the framework, SQLite connection, and filesystem caches.
@MainActor private func sample(_ name: String, _ operation: () async throws -> Void) async rethrows {
    try await operation()
    var samples: [Double] = []
    for _ in 0..<9 {
        let start = DispatchTime.now().uptimeNanoseconds
        try await operation()
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
    print("JOTTIE_BENCH \(name) \(samples)")
}

private func conversation(_ index: Int, passages: Int, prepared: Bool = false) -> Meeting {
    let segments = (0..<passages).map { number in
        Segment(id: "s\(number)", speaker: "them \(number % 4 + 1)",
                startMS: number * 2000, endMS: (number + 1) * 2000, text: "The launch is ready.")
    }
    let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index))!
    var meeting = Meeting(id: id, sourceID: "synthetic-benchmark-\(index)", title: "Planning \(index)",
                          startedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)), segments: segments)
    meeting.sourceMetadata = ["backgroundCleanupRevision": meeting.transcriptRevision]
    if prepared {
        meeting.speakerAttributions = Dictionary(uniqueKeysWithValues: segments.enumerated().map {
            ($0.element.id, SpeakerAttribution(name: "Invented person \($0.offset % 4)", method: "manual"))
        })
        meeting.preparation = PreparationState(sourceRevision: "source-\(index)", meeting: meeting, unresolved: [:])
    }
    return meeting
}

private struct BenchmarkSummaryRunner: StructuredRunner {
    let response: Data
    init() throws {
        response = try Codec.encode(Analysis(title: "Launch review", summary: "The launch is ready.",
            summaryEvidence: [Evidence(segmentID: "s0", quote: "The launch is ready.")]))
    }
    func run(prompt: String, schema: Data) async throws -> Data { response }
}

@MainActor private func newModel(_ store: LibraryStore, _ coordinator: KnowledgeCoordinator) throws -> LibraryViewModel {
    LibraryViewModel(store: store, coordinator: coordinator, account: MicrosoftAccount(),
                     publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: store.root))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_RESPONSIVENESS_BENCH"] == "1"))
@MainActor func syntheticLibraryResponsiveness() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-response-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root, diagnostics: PerformanceDiagnostics())
    var settings = LibrarySettings()
    settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let revision = settings.analysisRevision
    let folder = Folder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000999")!, name: "Synthetic launches")
    try await store.saveFolder(folder)
    for index in 0..<180 {
        var meeting = conversation(index, passages: 60)
        meeting.folderID = folder.id
        if index == 17 { meeting.title += " oneoffmarker" }
        meeting.analysis = AnalysisRevision(transcriptRevision: meeting.transcriptRevision, promptRevision: revision,
            analysis: Analysis(title: meeting.title, summary: "The launch is ready.",
                               summaryEvidence: [Evidence(segmentID: "s0", quote: meeting.segments[0].text)]))
        try await store.save(meeting)
    }
    let longMeetings = [conversation(180, passages: 600, prepared: true), conversation(181, passages: 600, prepared: true)]
    for meeting in longMeetings { try await store.save(meeting) }
    let folderRevision = LibraryStore.contextFingerprint(folder: folder, folders: [folder],
        overviews: try await store.overviews(), settings: settings)
    try await store.saveContext(FolderContext(folderID: folder.id, inputRevision: folderRevision, overview: "Synthetic launch reviews"))
    try await store.reconcile()
    let coordinator = try KnowledgeCoordinator(store: store)
    let model = try newModel(store, coordinator)
    let server = try JottieServer(root: root)
    var query = SearchQuery()
    query.text = "launch"
    query.limit = 50

    try await sample("open_library_new_connection") {
        let reopened = try LibraryStore(root: root, diagnostics: PerformanceDiagnostics())
        let opened = try newModel(reopened, KnowledgeCoordinator(store: reopened))
        await opened.reload()
        #expect(opened.hits.count == 100 && opened.selectedMeeting?.id == longMeetings.last?.id)
    }
    try await sample("first_library_model") {
        let opened = try newModel(store, coordinator)
        await opened.reload()
        #expect(opened.hits.count == 100 && opened.selectedMeeting?.id == longMeetings.last?.id)
    }
    await model.reload()
    try await sample("overview_catalog") {
        let rows = try await store.overviews()
        #expect(rows.count == 182)
    }
    try await sample("fts_page") {
        let hits = try await store.searchOverviews(query)
        #expect(hits.count == 50)
    }
    var rare = query
    rare.text = "oneoffmarker"
    try await sample("fts_single_match") {
        let hits = try await store.searchOverviews(rare)
        #expect(hits.count == 1 && hits[0].meeting.displayTitle.contains("oneoffmarker"))
    }
    await sample("idle_window_poll") { await model.reload() }

    let jobs = model.meetings.filter { $0.folderID == folder.id }.prefix(24).map {
        (id: "analysis:\($0.id):\($0.processingRevision):\(revision)", stage: "Meeting analysis")
    }
    try await coordinator.ledger.enqueue(jobs)
    #expect(try await coordinator.ledger.begin(jobs[0].id, stage: jobs[0].stage))
    await model.reload()
    try await sample("mcp_search_page") {
        let output = try await server.call(name: "search_meetings", arguments: ["query": .string("launch"), "limit": .int(50)])
        #expect(output.contains("\"nextCursor\":\"50\""))
    }
    try await sample("mcp_transcript_page") {
        let output = try await server.call(name: "get_transcript", arguments: ["meetingID": .string(longMeetings[0].id.uuidString)])
        #expect(output.contains("\"nextCursor\":\"50\""))
    }
    try await sample("mcp_folder_context") {
        let output = try await server.call(name: "get_folder_context", arguments: ["folderID": .string(folder.id.uuidString)])
        #expect(output.contains("\"stale\":false"))
    }
    var selection = 0
    await sample("select_to_model") {
        selection = 1 - selection
        model.select(longMeetings[selection].id)
        await model.loadSelectedMeeting()
        #expect(model.selectedMeeting?.id == longMeetings[selection].id)
    }
    await sample("list_status_100_cards") {
        #expect(model.hits.filter { model.processingStatus(for: $0.meeting) != nil }.count == 1)
    }
    await sample("selected_summary_status") {
        #expect(model.summaryStatus(for: longMeetings[selection]) == "No generated summary yet")
    }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 720), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let view = NSHostingView(rootView: MeetingDetailPane(model: model, meeting: longMeetings[selection]))
    window.contentView = view
    func renderSelection() async throws {
        selection = 1 - selection
        model.select(longMeetings[selection].id)
        await model.loadSelectedMeeting()
        let selected = try #require(model.selectedMeeting)
        #expect(selected.id == longMeetings[selection].id)
        view.rootView = MeetingDetailPane(model: model, meeting: selected)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= 760)
    }
    try await sample("select_to_native_bitmap", renderSelection)
    model.jobs = []
    try await sample("select_to_native_bitmap_empty_queue", renderSelection)
    try await sample("save_to_visible") {
        let row = try #require(model.hits.first { $0.id == longMeetings[selection].id }?.meeting)
        await model.toggleStar(row)
        #expect(model.selectedMeeting?.starred == !row.starred)
        #expect(model.hits.first { $0.id == row.id }?.meeting.starred == !row.starred)
    }
    try await sample("discover_imported_work") {
        try await coordinator.discoverWork()
        #expect(try await coordinator.ledger.statuses().count == 26)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_RESPONSIVENESS_BENCH"] == "1"))
@MainActor func syntheticProcessingResponsiveness() async throws {
    let analyzer = try CodexAnalyzer(runner: BenchmarkSummaryRunner())
    let speech = conversation(900, passages: 2000)
    try await sample("mocked_analysis_2000_passages") {
        let result = try await analyzer.analyze(speech, prompt: "Summarise.", folders: [])
        #expect(result.summaryEvidence.first?.quote == speech.segments[0].text)
    }

    // Keep fixture setup and verification outside the measured queue-to-save interval.
    var samples: [Double] = []
    for iteration in 0...9 {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-durable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, diagnostics: PerformanceDiagnostics())
        var settings = LibrarySettings()
        settings.analysisEnabled = true
        try await store.saveSettings(settings)
        var meeting = conversation(901, passages: 1000)
        meeting.sourceMetadata?["documentSHA256"] = "synthetic"
        try await store.save(meeting)
        let coordinator = try KnowledgeCoordinator(store: store, analyzer: analyzer, identityRunner: EmptyIdentityRunner())
        let start = DispatchTime.now().uptimeNanoseconds
        await coordinator.run()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let saved = try await store.meeting(meeting.id)
        #expect(saved.analysis?.analysis.summaryEvidence.first?.segmentID == "s0")
        #expect(saved.originalTranscript == meeting.segments)
        #expect(try await coordinator.ledger.statuses().isEmpty)
        if iteration > 0 { samples.append(elapsed) }
    }
    print("JOTTIE_BENCH queue_to_durable_summary \(samples)")
}
