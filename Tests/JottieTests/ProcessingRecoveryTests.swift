import Foundation
import Testing
import JottieModels
import JottieLibrary
@testable import JottieKnowledge

private struct RecoveryValue: Codable, Sendable { var text: String }
private actor RecoveryRunner: StructuredRunner {
    var prompts: [String] = []
    var answers: [String]
    init(_ answers: [String]) { self.answers = answers }
    func run(prompt: String, schema: Data) throws -> Data {
        prompts.append(prompt)
        return try Codec.encode(RecoveryValue(text: answers.removeFirst()))
    }
}
@Test func validatedSectionsSurviveRestartAndNewCompletedRunDoesNotReuseThem() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-recovery-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let job = "analysis:synthetic-private-title", ledger = try WorkLedger(root: root)
    #expect(try await ledger.begin(job, stage: "Meeting analysis"))
    let token = try await ledger.runID(job)
    let runner = RecoveryRunner(["bad", "valid", "valid"])
    let schema = Data("{}".utf8)
    let call = ValidatedModelCall(runner: runner, ledger: ledger, jobID: job, runID: token)
    let first = try await call.run(prompt: "private source text", schema: schema, as: RecoveryValue.self) { value in
        guard value.text == "valid" else { throw JottieError.invalid("summary_evidence") }
    }
    #expect(first.text == "valid")
    #expect(await runner.prompts.count == 2)
    try await ledger.fail(job, message: "private source text", code: "summary_evidence")
    let reopened = try WorkLedger(root: root)
    try await reopened.retry(job)
    #expect(try await reopened.begin(job, stage: "Meeting analysis"))
    #expect(try await reopened.runID(job) == token)
    let resumed = ValidatedModelCall(runner: runner, ledger: reopened, jobID: job, runID: token)
    _ = try await resumed.run(prompt: "private source text", schema: schema, as: RecoveryValue.self) { value in
        guard value.text == "valid" else { throw JottieError.invalid("summary_evidence") }
    }
    #expect(await runner.prompts.count == 2)
    let metrics = try await reopened.metrics()
    #expect(metrics.validationRejections["analysis.summary_evidence"] == 1)
    let exported = String(decoding: try Codec.encode(metrics), as: UTF8.self)
    #expect(!exported.contains("private") && !exported.contains(token))
    try await reopened.finish(job)
    let checkpoint = Codec.hash(token + "private source text" + Codec.hash(schema))
    #expect(try await reopened.checkpoint(checkpoint) == nil)
    try await reopened.enqueue(job, stage: "Meeting analysis", explicit: true)
    #expect(try await reopened.begin(job, stage: "Meeting analysis"))
    let nextToken = try await reopened.runID(job)
    #expect(nextToken != token)
    _ = try await ValidatedModelCall(runner: runner, ledger: reopened, jobID: job, runID: nextToken)
        .run(prompt: "private source text", schema: schema, as: RecoveryValue.self) { _ in }
    #expect(await runner.prompts.count == 3)
}

private actor DisablingRunner: StructuredRunner {
    let store: LibraryStore
    var calls = 0
    init(store: LibraryStore) { self.store = store }
    func run(prompt: String, schema: Data) async throws -> Data {
        calls += 1
        var settings = try await store.settings(); settings.analysisEnabled = false
        try await store.saveSettings(settings)
        return try Codec.encode(RecoveryValue(text: "invalid"))
    }
}
@Test func optingOutDuringASectionPreventsItsRepairRequest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-optout-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let runner = DisablingRunner(store: store)
    let checked = SettingsCheckedRunner(runner: runner, store: store, expectedRevision: settings.analysisRevision)
    do {
        _ = try await ValidatedModelCall(runner: checked).run(prompt: "synthetic", schema: Data("{}".utf8), as: RecoveryValue.self) { _ in
            throw JottieError.invalid("identity_evidence")
        }
        Issue.record("Opt-out should stop the repair")
    } catch JottieError.conflict(let code) { #expect(code == "analysis_settings_changed") }
    #expect(await runner.calls == 1)
}

private actor DisablingIdentity: StructuredRunner {
    let store: LibraryStore
    init(store: LibraryStore) { self.store = store }
    func run(prompt: String, schema: Data) async throws -> Data {
        var settings = try await store.settings(); settings.analysisEnabled = false
        try await store.saveSettings(settings)
        return try Codec.encode(IdentityResolution())
    }
}
private actor CountingContexts: FolderContextService {
    var calls = 0
    func update(folder: Folder, summaries: [MeetingSummary], previous: FolderContext?) -> FolderContext {
        calls += 1
        return FolderContext(folderID: folder.id, inputRevision: "", overview: "Synthetic")
    }
}
private actor OrderingSummary: MeetingAnalyzer {
    let store: LibraryStore
    var insert: Meeting?
    var seen: [String] = []
    init(store: LibraryStore, insert: Meeting? = nil) { self.store = store; self.insert = insert }
    func analyze(_ meeting: Meeting, prompt: String, folders: [Folder]) async throws -> Analysis {
        seen.append(meeting.sourceID)
        if let value = insert { insert = nil; try await store.save(value) }
        let segment = try #require(meeting.segments.first)
        return Analysis(title: "Synthetic", summary: segment.text, summaryEvidence: [Evidence(segmentID: segment.id, quote: segment.text)])
    }
}
@Test func optingOutDuringIdentityStopsSummaryAndScheduledFolderWork() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-stop-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    try await store.save(Meeting(sourceID: "synthetic", title: "Test", segments: [Segment(id: "a", speaker: "them", text: "A synthetic statement.")]))
    let summary = OrderingSummary(store: store), contexts = CountingContexts()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: summary, contexts: contexts, identityRunner: DisablingIdentity(store: store))
    await coordinator.run(updateNow: true)
    #expect(await summary.seen.isEmpty)
    #expect(await contexts.calls == 0)
}

@Test func freshMeetingArrivingDuringSummaryPrecedesAnEligibleDeferredRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-fairness-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let segments = [Segment(id: "a", speaker: "them 1", text: "A synthetic statement.")]
    var old = Meeting(sourceID: "retry", title: "Old", segments: segments); old.startedAt = Date(timeIntervalSince1970: 1)
    var first = Meeting(sourceID: "first", title: "First", segments: segments); first.startedAt = Date(timeIntervalSince1970: 2)
    var fresh = Meeting(sourceID: "fresh", title: "Fresh", segments: segments); fresh.startedAt = Date(timeIntervalSince1970: 3)
    try await store.save(old); try await store.save(first)
    let summary = OrderingSummary(store: store, insert: fresh)
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: summary, identityRunner: EmptyIdentityRunner())
    try await coordinator.discoverWork()
    let key = "analysis:\(old.id):\(old.processingRevision):\(settings.analysisRevision)"
    let past = Date().addingTimeInterval(-1000)
    #expect(try await coordinator.ledger.begin(key, stage: "Meeting analysis", now: past))
    try await coordinator.ledger.fail(key, message: "Synthetic", now: past)
    await coordinator.run()
    #expect(await summary.seen == ["first", "fresh", "retry"])
}

@Test func echoCleanupPreservesManualSpeechAndConflictingConfirmedSpeakers() {
    var meeting = Meeting(sourceID: "echo", title: "Synthetic", segments: [
        Segment(id: "mic", speaker: "me 1", startMS: 0, endMS: 1000, text: "Yes we should follow that plan."),
        Segment(id: "system", speaker: "them 1", startMS: 0, endMS: 1000, text: "Yes we should follow that plan.")])
    #expect(ConservativeTranscriptCleanup.exactMicrophoneEchoes(in: meeting) == ["mic"])
    meeting.speakerAttributions = ["mic": SpeakerAttribution(name: "", method: "manual")]
    #expect(ConservativeTranscriptCleanup.exactMicrophoneEchoes(in: meeting).isEmpty)
    meeting.speakerAttributions = ["mic": SpeakerAttribution(name: "Alex", method: "source"), "system": SpeakerAttribution(name: "Sam", method: "voice")]
    #expect(ConservativeTranscriptCleanup.exactMicrophoneEchoes(in: meeting).isEmpty)
}
