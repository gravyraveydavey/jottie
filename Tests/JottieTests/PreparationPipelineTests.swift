import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge

actor EmptyIdentityRunner: StructuredRunner {
    var calls = 0
    func run(prompt: String, schema: Data) throws -> Data {
        calls += 1
        return try Codec.encode(IdentityResolution())
    }
}
private actor AutomaticCleanupProbe: StructuredRunner {
    var calls = 0
    func run(prompt: String, schema: Data) throws -> Data {
        calls += 1
        return try Codec.encode(TranscriptCleanupResult(changes: []))
    }
}
private actor PreparedSummaryProbe: MeetingAnalyzer {
    var inputs: [Meeting] = []
    func analyze(_ meeting: Meeting, prompt: String, folders: [Folder]) throws -> Analysis {
        inputs.append(meeting)
        let first = try #require(meeting.segments.first)
        return Analysis(title: "Synthetic plan", summary: "The plan was approved.",
            summaryEvidence: [Evidence(segmentID: first.id, quote: first.text)])
    }
}

@Test func automaticPreparationPrecedesSummaryWithoutCallingAICleanupAndSurvivesRescan() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-preparation-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("capture")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data(#"{"segments":[{"speaker":"me 1","start_ms":0,"end_ms":1000,"text":"Um, the plan"},{"speaker":"me 2","start_ms":1000,"end_ms":2000,"text":"was approved."}]}"#.utf8).write(to: source.appendingPathComponent("transcript.json"))
    try Data(#"{"started":"2026-11-06T10:00:00Z","recording_context":{"routes":[],"microphoneUsage":"personal","microphoneOwnerName":"Alex Example"}}"#.utf8).write(to: source.appendingPathComponent("meta.json"))
    let store = try LibraryStore(root: root.appendingPathComponent("library"))
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    let original = try await store.importAmanu(source)
    let analyzer = PreparedSummaryProbe(), cleanup = AutomaticCleanupProbe()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: analyzer, cleanupRunner: cleanup, identityRunner: EmptyIdentityRunner())
    await coordinator.run()
    let received = try #require(await analyzer.inputs.first)
    #expect(received.isPrepared)
    #expect(received.segments.map(\.text) == ["the plan was approved."])
    #expect(received.segments.first.map { received.speakerName(for: $0) } == "Alex Example")
    #expect(received.originalTranscript == original.segments)
    #expect(await cleanup.calls == 0)
    let completed = try await store.meeting(original.id)
    #expect(completed.analysis != nil && completed.cleanupDraft == nil)
    _ = try await store.importAmanu(source)
    #expect(try await store.meeting(original.id).segments == completed.segments)
    await coordinator.run()
    #expect(await analyzer.inputs.count == 1)
}

private actor AutomaticEditFixture: StructuredRunner {
    var prompts: [String] = []
    func run(prompt: String, schema: Data) -> Data {
        prompts.append(prompt)
        return Data(#"{"turns":[{"sourceIDs":["s2"],"echoIDs":["s1"],"speaker":"Alex Example","text":"The draft is ready."},{"sourceIDs":["s3"],"echoIDs":[],"speaker":"Sam Example","text":"I'll review it on Friday."}]}"#.utf8)
    }
}

@Test func capturedMeetingReconstructsEchoAndSpeakersBeforeSummaryAndKeepsItsSource() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-reconstruct-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("capture")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data(#"{"engine":"parakeet","segments":[{"speaker":"me 1","start_ms":0,"end_ms":1300,"text":"The draft is ready."},{"speaker":"them 1","start_ms":50,"end_ms":1350,"text":"Um, the draft, the draft is ready."},{"speaker":"them 1","start_ms":1500,"end_ms":2300,"text":"I'll, I'll review it on Friday."},{"speaker":"them 2","start_ms":4000,"end_ms":4700,"text":"Keep the earlier version too."}]}"#.utf8).write(to: source.appendingPathComponent("transcript.json"))
    try Data(#"{"started":"2026-11-06T10:00:00Z"}"#.utf8).write(to: source.appendingPathComponent("meta.json"))
    let store = try LibraryStore(root: root.appendingPathComponent("library"))
    var settings = LibrarySettings(); settings.analysisEnabled = true; settings.selectedCalendarIDs = ["selected"]
    try await store.saveSettings(settings)
    let original = try await store.importAmanu(source)
    let analyzer = PreparedSummaryProbe(), runner = AutomaticEditFixture(), identity = EmptyIdentityRunner()
    let coordinator = try KnowledgeCoordinator(store: store, analyzer: analyzer, identityRunner: identity, reconstructionRunner: runner,
        captureCalendar: { start in CalendarEventContext(id: "invite", calendarID: "selected", calendarTitle: "Work",
            title: "Draft review", start: start, end: start.addingTimeInterval(1800), invitees: ["Alex Example", "Sam Example"]) })

    await coordinator.run()

    let edited = try #require(await analyzer.inputs.first)
    #expect(edited.preparation?.automaticEditing == true)
    #expect(edited.segments.map(\.text) == ["The draft is ready.", "I'll review it on Friday.", "Keep the earlier version too."])
    #expect(edited.segments.prefix(2).map { edited.speakerName(for: $0) } == ["Alex Example", "Sam Example"])
    #expect(edited.preparation?.warnings.contains("transcript_edit_partial") == true)
    #expect(edited.originalTranscript == original.segments)
    let first = try #require(edited.segments.first)
    #expect(edited.transcriptSourceSegmentIDs?[first.id] == ["s2"])
    #expect(await runner.prompts.count == 1)
    #expect(await runner.prompts.first?.contains("Alex Example") == true)
    #expect(await runner.prompts.first?.contains("Draft review") == true)
    #expect(await identity.calls == 0)
    let reimported = try await store.importAmanu(source)
    #expect(reimported.segments == edited.segments)
    #expect(reimported.analysis != nil)
    await coordinator.run()
    #expect(await analyzer.inputs.count == 1)
    #expect(await runner.prompts.count == 1)
}

@Test func confirmedPersonalSetupIsIndependentOfVoiceEnrollmentAndSharedSetupDoesNotNameAnyone() {
    var meeting = Meeting(sourceID: "setup", title: "Synthetic conversation", segments: [
        Segment(id: "a", speaker: "me unknown", startMS: 0, endMS: 1000, text: "The plan is ready."),
        Segment(id: "b", speaker: "me 2", startMS: 2000, endMS: 3000, text: "I will review it.")])
    var context = RecordingContext(); context.microphoneUsage = .personal; context.microphoneOwnerName = "Alex Example"
    meeting.recordingContext = context
    meeting.speakerAttributions = ["b": SpeakerAttribution(name: "Manual Person", method: "manual")]
    let personal = PreparationIdentity.applyingMicrophoneSetup(to: meeting)
    #expect(personal.speakerAttributions?["a"]?.name == "Alex Example")
    #expect(personal.speakerAttributions?["a"]?.method == "source")
    #expect(personal.speakerAttributions?["b"]?.name == "Manual Person")
    meeting.recordingContext?.microphoneUsageOverride = .shared
    #expect(PreparationIdentity.applyingMicrophoneSetup(to: meeting).speakerAttributions?["a"] == nil)
    meeting.recordingContext?.microphoneUsageOverride = .varies
    #expect(PreparationIdentity.applyingMicrophoneSetup(to: meeting).speakerAttributions?["a"] == nil)
}

@Test func dedicatedIdentityCanJoinFragmentedIntroductionAndPreservesExplicitUnknown() {
    var meeting = Meeting(sourceID: "identity-fragments", title: "Synthetic introduction", segments: [
        Segment(id: "a", speaker: "them 1", startMS: 0, endMS: 400, text: "I'm"),
        Segment(id: "b", speaker: "them 1", startMS: 400, endMS: 800, text: "Alex Example."),
        Segment(id: "c", speaker: "them 1", startMS: 900, endMS: 1800, text: "The plan is ready.")])
    let claim = SpeakerClaim(targetPassageIDs: ["a", "b", "c"], name: "Alex Example", confidence: 0.98,
        basis: ["self_introduction", "voice_consistency"], evidence: [Evidence(segmentID: "a", quote: "I'm"), Evidence(segmentID: "b", quote: "Alex Example.")])
    let resolved = PreparationIdentity.applying(IdentityResolution(claims: [claim]), to: meeting)
    #expect(resolved.speakerAttributions?["c"]?.name == "Alex Example")
    meeting.speakerAttributions = ["c": SpeakerAttribution(name: "", method: "manual")]
    #expect(PreparationIdentity.applying(IdentityResolution(claims: [claim]), to: meeting).speakerAttributions?["c"]?.name == "")
}

@Test func fragmentQuotesCannotRemoveNegationToInventAnIntroduction() {
    let meeting = Meeting(sourceID: "negation", title: "Synthetic correction", segments: [
        Segment(id: "a", speaker: "them 1", startMS: 0, endMS: 500, text: "I'm not"),
        Segment(id: "b", speaker: "them 1", startMS: 500, endMS: 1500, text: "Alex Example. I'm Sam Example.")])
    let claim = SpeakerClaim(targetPassageIDs: ["a", "b"], name: "Alex Example", confidence: 0.99,
        basis: ["self_introduction"], evidence: [Evidence(segmentID: "a", quote: "I'm"), Evidence(segmentID: "b", quote: "Alex Example")])
    #expect(PreparationIdentity.applying(IdentityResolution(claims: [claim]), to: meeting).speakerAttributions == nil)
}

@Test func oversizedIdentityPassageStaysUnknownWithoutAnUnboundedProviderRequest() async throws {
    let runner = EmptyIdentityRunner()
    let meeting = Meeting(sourceID: "oversized", title: "Synthetic document", segments: [
        Segment(id: "long", speaker: "them", text: String(repeating: "A long passage. ", count: 100))])
    let resolution = try await SpeakerIdentityService(runner: runner).resolve(meeting, chunkLimit: 256)
    #expect(await runner.calls == 0)
    #expect(resolution.claims.isEmpty && resolution.warnings == ["identity_passage_too_large"])
}

@Test func unknownSharedLabelsCannotPropagateOneIntroductionAcrossTheChannel() {
    let meeting = Meeting(sourceID: "shared-unknown", title: "Synthetic", segments: [
        Segment(id: "a", speaker: "unknown", startMS: 0, endMS: 1000, text: "I'm Alex Example."),
        Segment(id: "b", speaker: "unknown", startMS: 4000, endMS: 5000, text: "I disagree with that plan.")])
    let claim = SpeakerClaim(targetPassageIDs: ["a", "b"], name: "Alex Example", confidence: 0.99,
        basis: ["self_introduction", "voice_consistency"], evidence: [Evidence(segmentID: "a", quote: "I'm Alex Example.")])
    let resolved = PreparationIdentity.applying(IdentityResolution(claims: [claim]), to: meeting)
    #expect(resolved.speakerAttributions?["a"]?.name == "Alex Example")
    #expect(resolved.speakerAttributions?["b"] == nil)
}

@Test func correctingPersonalOwnerToVoiceCandidateResolvesSourceConflict() {
    var meeting = Meeting(sourceID: "owner-correction", title: "Synthetic", segments: [Segment(id: "a", speaker: "me 1", text: "A synthetic statement.")])
    var context = RecordingContext(); context.microphoneUsage = .personal; context.microphoneOwnerName = "Alex Example"
    meeting.recordingContext = context
    meeting.speakerAttributions = ["a": SpeakerAttribution(name: "Sam Example", method: "voice")]
    meeting = PreparationIdentity.applyingMicrophoneSetup(to: meeting)
    #expect(meeting.speakerAttributions?["a"]?.name == "")
    #expect(meeting.voiceSuggestions?["a"]?.name == "Sam Example")
    meeting = PreparationIdentity.applyingMicrophoneSetup(to: meeting)
    #expect(meeting.speakerAttributions?["a"]?.name == "")
    meeting.recordingContext?.microphoneOwnerOverride = "Sam Example"
    meeting = PreparationIdentity.applyingMicrophoneSetup(to: meeting)
    #expect(meeting.speakerAttributions?["a"]?.name == "Sam Example")
    #expect(meeting.speakerAttributions?["a"]?.method == "source")
}

@Test func conservativeFillersPreserveTechnicalAcronymsNegationNumbersAndBackchannels() {
    #expect(TranscriptTurnAssembly.removingFillers("Um, we need an ERM review, not 12 changes. Uh huh, yes.") == "we need an ERM review, not 12 changes. Uh huh, yes.")
    #expect(TranscriptTurnAssembly.removingFillers("UH and UM are product codes.") == "UH and UM are product codes.")
}

private struct NamedResponseRunner: StructuredRunner {
    func run(prompt: String, schema: Data) throws -> Data {
        try Codec.encode(IdentityResolution(claims: [SpeakerClaim(targetPassageIDs: ["answer"], name: "Alex Example", confidence: 0.98,
            basis: ["direct_address_response"], evidence: [Evidence(segmentID: "question-a", quote: "Alex, can you"), Evidence(segmentID: "question-b", quote: "review the plan?"), Evidence(segmentID: "answer", quote: "Yes, I will review it.")])]))
    }
}
@Test func independentIdentityRefreshUsesSplitNamedQuestionWithoutReplacingTheSummary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-independent-identity-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    var meeting = Meeting(sourceID: "named-response", title: "Synthetic", segments: [
        Segment(id: "earlier", speaker: "them 1", startMS: 0, endMS: 1000, text: "The deadline remains Friday."),
        Segment(id: "question-a", speaker: "them 1", startMS: 1000, endMS: 1500, text: "Alex, can you"),
        Segment(id: "question-b", speaker: "them 1", startMS: 1500, endMS: 2500, text: "review the plan?"),
        Segment(id: "answer", speaker: "them 2", startMS: 2700, endMS: 4000, text: "Yes, I will review it.")], participants: ["Alex Example <alex@example.test>"])
    let summary = AnalysisRevision(transcriptRevision: meeting.transcriptRevision, promptRevision: settings.analysisRevision,
        analysis: Analysis(title: "Existing summary", summary: "The deadline remains Friday.", summaryEvidence: [Evidence(segmentID: "earlier", quote: "The deadline remains Friday.")]))
    meeting.analysis = summary
    try await store.save(meeting)
    let coordinator = try KnowledgeCoordinator(store: store, identityRunner: NamedResponseRunner())
    let refreshed = try await coordinator.reconcileSpeakers(meeting.id)
    #expect(refreshed.isPrepared)
    #expect(refreshed.speakerAttributions?["answer"]?.name == "Alex Example")
    #expect(refreshed.speakerAttributions?["question-a"] == nil)
    #expect(refreshed.analysis?.id == summary.id)
    #expect(refreshed.segments == meeting.segments)
}
