import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge

private actor PipelineCleanup: StructuredRunner {
    var calls = 0
    func run(prompt: String, schema: Data) throws -> Data {
        calls += 1
        return try Codec.encode(TranscriptCleanupResult(changes: [], speakerSuggestions: []))
    }
}

private actor PipelineSummary: MeetingAnalyzer {
    var calls = 0
    var sawCleanupDraft = false
    func analyze(_ meeting: Meeting, prompt: String, folders: [Folder]) -> Analysis {
        calls += 1
        sawCleanupDraft = meeting.cleanupDraft != nil
        return Analysis(title: "Plan", summary: "The plan was approved.",
            summaryEvidence: [Evidence(segmentID: "s1", quote: "The plan was approved.")])
    }
}

private func queuedCapture(_ root: URL) throws -> URL {
    let source = root.appendingPathComponent("synthetic-capture")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data(#"{"segments":[{"speaker":"them 1","start_ms":0,"end_ms":2000,"text":"The plan was approved."}]}"#.utf8).write(to: source.appendingPathComponent("transcript.json"))
    try Data(#"{"title":"Synthetic plan","started":"2026-11-01T10:00:00Z"}"#.utf8).write(to: source.appendingPathComponent("meta.json"))
    return source
}

@Test func newCaptureRegistersSummaryPipelineWithoutAutomaticAICleanupAndSurvivesRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-background-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root.appendingPathComponent("library"))
    let source = try queuedCapture(root)
    let meeting = try await store.importAmanu(source)
    let cleanup = PipelineCleanup(), summary = PipelineSummary()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: summary, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    try await coordinator.discoverWork()
    #expect(try await coordinator.ledger.statuses().isEmpty) // analysis remains opt-in
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    try await coordinator.discoverWork()
    let queued = try await coordinator.ledger.statuses()
    #expect(queued.count == 1 && queued.allSatisfy { $0.state == "pending" && $0.attempts == 0 })
    #expect(!queued.contains { $0.isTranscriptCleanup })
    #expect(try await WorkLedger(root: store.root).statuses().count == 1)
    let restarted = try KnowledgeCoordinator(store: store, analyzer: summary, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    await restarted.run()
    let processed = try await store.meeting(meeting.id)
    #expect(processed.isPrepared && processed.cleanupDraft == nil && processed.analysis != nil)
    #expect(processed.segments == meeting.segments) // already-readable text remains unchanged
    #expect(await summary.sawCleanupDraft == false)
    #expect(try await restarted.ledger.statuses().isEmpty)
    _ = try await store.importAmanu(source)
    await restarted.run()
    #expect(await cleanup.calls == 0)
    #expect(await summary.calls == 1)
}

@Test func removedAutomaticJobsStayRemovedAcrossDiscoveryRestartAndIndexRebuild() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-remove-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root.appendingPathComponent("library"))
    let source = try queuedCapture(root)
    let meeting = try await store.importAmanu(source)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let cleanup = PipelineCleanup(), summary = PipelineSummary()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: summary, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    try await coordinator.discoverWork()
    for job in try await coordinator.ledger.statuses() { try await coordinator.ledger.remove(job.id) }
    try await store.rebuildIndex()
    let restarted = try KnowledgeCoordinator(store: store, analyzer: summary, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    await restarted.run()
    #expect(try await restarted.ledger.statuses().isEmpty)
    #expect(await cleanup.calls == 0)
    #expect(await summary.calls == 0)
    #expect(try await store.meeting(meeting.id).analysis == nil)
    // An explicit generation can revive a removed task without reviving cleanup.
    try await restarted.regenerate(meeting.id)
    #expect(await summary.calls == 1)
    #expect(await cleanup.calls == 0)
}

@Test func removingARunningJobDoesNotBreakItsLease() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-lease-remove-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try WorkLedger(root: root)
    #expect(try await ledger.begin("analysis:test", stage: "Meeting analysis"))
    await #expect(throws: JottieError.self) { try await ledger.remove("analysis:test") }
    #expect(try await ledger.statuses().first?.state == "running")
    try await ledger.finish("analysis:test")
}

@Test func heldCleanupDoesNotDisplayRunningSectionProgress() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-held-progress-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try WorkLedger(root: root)
    #expect(try await ledger.begin("cleanup:test", stage: "Transcript cleanup preview"))
    try await ledger.reportSections("cleanup:test", completed: 2, total: 2)
    #expect(try await ledger.statuses().first?.sectionProgress == "Preparing review…")
    try await ledger.fail("cleanup:test", message: "Unsafe deletion rejected", retryable: false)
    let reopened = try WorkLedger(root: root)
    let held = try #require(await reopened.statuses().first)
    #expect(held.state == "held" && held.message == "Unsafe deletion rejected")
    #expect(held.stateLabel == "Needs attention")
    // Keep diagnostic counters, but never present them as active work after failure.
    #expect(held.completedSections == 2 && held.totalSections == 2)
    #expect(held.sectionProgress == nil)
    try await reopened.retry(held.id)
    #expect(try await reopened.statuses().first?.sectionProgress == nil)
}

@Test func heldFailuresDoNotBlockANewCapturesCleanupAndSummary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-held-pipeline-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root.appendingPathComponent("library"))
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let old = try await store.importAmanu(queuedCapture(root))
    let cleanup = PipelineCleanup(), summary = PipelineSummary()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: summary, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    try await coordinator.discoverWork()
    for job in try await coordinator.ledger.statuses() {
        for attempt in 0..<5 {
            let now = Date().addingTimeInterval(Double(attempt) * 4000)
            #expect(try await coordinator.ledger.begin(job.id, stage: job.stage, now: now))
            try await coordinator.ledger.fail(job.id, message: "Synthetic validation failure", now: now)
        }
    }
    let heldIDs = Set(try await coordinator.ledger.statuses().map(\.id))
    var new = Meeting(sourceID: "new-capture", title: "New plan", segments: old.segments)
    new.sourceMetadata = ["backgroundCleanupRevision": new.transcriptRevision]
    try await store.save(new)
    await coordinator.run()
    let processed = try await store.meeting(new.id)
    #expect(processed.isPrepared && processed.cleanupDraft == nil && processed.analysis != nil)
    #expect(await cleanup.calls == 0)
    #expect(await summary.calls == 1)
    let remaining = try await coordinator.ledger.statuses()
    #expect(Set(remaining.map(\.id)) == heldIDs)
    #expect(remaining.allSatisfy { $0.state == "held" && $0.attempts == 5 })
    #expect(try await store.meeting(old.id).analysis == nil)
}

@Test func discoveryKeepsCurrentManualCleanupAndRunningLeasesWhenRetiringOldJobs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-cleanup-discovery-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let coordinator = try KnowledgeCoordinator(store: store)
    let ledger = await coordinator.ledger
    var expected = Set<String>()
    for mode in ["legacy", "manual", "removed"] {
        var meeting = Meeting(sourceID: mode, title: mode,
                              segments: [Segment(id: "s0", speaker: "them", text: "Ready.")])
        if mode != "manual" { meeting.sourceMetadata = ["backgroundCleanupRevision": meeting.transcriptRevision] }
        try await store.save(meeting)
        let key = "cleanup:\(meeting.id):\(meeting.transcriptRevision)"
        let running = "cleanup:\(meeting.id):leased"
        try await ledger.enqueue(key, stage: "Transcript cleanup")
        try await ledger.enqueue("cleanup:\(meeting.id):obsolete", stage: "Transcript cleanup")
        #expect(try await ledger.begin(running, stage: "Transcript cleanup preview"))
        expected.insert(running)
        if mode == "removed" {
            let summary = "analysis:\(meeting.id):\(meeting.processingRevision):\(settings.analysisRevision)"
            try await ledger.enqueue(summary, stage: "Meeting analysis")
            try await ledger.remove(summary)
        }
        if mode != "legacy" { expected.insert(key) }
    }
    try await coordinator.discoverWork()
    let outstanding = try await ledger.statuses().filter(\.isTranscriptCleanup)
    #expect(Set(outstanding.map(\.id)) == expected)
    #expect(outstanding.filter { $0.state == "running" }.count == 3)
}
