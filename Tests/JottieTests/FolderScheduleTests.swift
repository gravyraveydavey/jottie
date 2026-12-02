import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge

private actor ScheduledFolderContext: FolderContextService {
    var calls = 0
    func update(folder: Folder, summaries: [MeetingSummary], previous: FolderContext?) -> FolderContext {
        calls += 1
        return FolderContext(folderID: folder.id, inputRevision: "", overview: "Current plan",
            sources: summaries.map { ContextSource(meetingID: $0.id, revision: $0.analysis.id, segmentID: "s1") })
    }
}

@Test func folderCadenceDefaultsToThreeHoursAndMigratesOnlyShorterIntervals() throws {
    #expect(LibrarySettings().refreshMinutes == 180)
    #expect(try Codec.decode(LibrarySettings.self, from: Data(#"{"refreshMinutes":60}"#.utf8)).refreshMinutes == 180)
    #expect(try Codec.decode(LibrarySettings.self, from: Data(#"{"refreshMinutes":360}"#.utf8)).refreshMinutes == 360)
}

@Test func pendingTranscriptsDoNotInvalidateFoldersUntilASummaryIsCommitted() throws {
    let folder = Folder(name: "Synthetic project")
    func meeting(_ source: String, analysed: Bool) -> Meeting {
        var result = Meeting(sourceID: source, title: "Plan", segments: [Segment(id: "s1", speaker: "them", text: "The plan was approved.")])
        result.folderID = folder.id
        if analysed {
            result.analysis = AnalysisRevision(transcriptRevision: result.transcriptRevision, promptRevision: "test",
                analysis: Analysis(title: "Plan", summary: "The plan was approved.", summaryEvidence: [Evidence(segmentID: "s1", quote: "The plan was approved.")]))
        }
        return result
    }
    func fingerprint(_ values: [Meeting]) -> String {
        LibraryStore.contextFingerprint(folder: folder, folders: [folder], meetings: values)
    }
    let saved = meeting("saved", analysed: true)
    var pending = meeting("pending", analysed: false)
    let original = fingerprint([saved])
    #expect(fingerprint([saved, pending]) == original)
    pending.segments[0].text = "The revised plan was approved."
    pending.transcriptRevision = Codec.hash(try Codec.encode(pending.segments))
    #expect(fingerprint([saved, pending]) == original)
    pending.analysis = AnalysisRevision(transcriptRevision: pending.transcriptRevision, promptRevision: "test",
        analysis: Analysis(title: "Revised plan", summary: "The revised plan was approved.",
            summaryEvidence: [Evidence(segmentID: "s1", quote: "The revised plan was approved.")]))
    #expect(fingerprint([saved, pending]) != original)
    #expect(fingerprint([saved, pending]) == LibraryStore.contextFingerprint(folder: folder, folders: [folder], overviews: [saved, pending].map(MeetingOverview.init)))
    var invalidated = saved; invalidated.analysis = nil
    #expect(fingerprint([invalidated]) != original)
}

@Test func maintenanceCadenceSurvivesRestartAndOnlyOneConnectionClaimsEachInterval() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-schedule-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try WorkLedger(root: root)
    let start = Date(timeIntervalSince1970: 1_800_000_000), interval: TimeInterval = 3 * 3600
    #expect(try await first.claimMaintenance("folder-context", interval: interval, now: start) == false)
    let restarted = try WorkLedger(root: root)
    #expect(try await restarted.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(3600)) == false)
    #expect(try await restarted.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(interval)))
    #expect(try await first.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(interval)) == false)
    #expect(try await first.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(interval + 60), force: true))
    #expect(try await restarted.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(2 * interval)) == false)
    #expect(try await restarted.claimMaintenance("folder-context", interval: interval, now: start.addingTimeInterval(2 * interval + 60)))
}

@Test func changedFolderWaitsForScheduleAcrossCoordinatorRestartAndExplicitRefreshCanOverride() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-folder-schedule-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root), folder = Folder(name: "Synthetic project")
    try await store.saveFolder(folder)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    var meeting = Meeting(sourceID: "scheduled-plan", title: "Plan", segments: [
        Segment(id: "s1", speaker: "them", text: "The plan was approved.")])
    meeting.folderID = folder.id; meeting.manuallyFiled = true
    try await store.save(meeting)
    func revision(_ title: String) -> AnalysisRevision {
        AnalysisRevision(transcriptRevision: meeting.transcriptRevision, promptRevision: settings.analysisRevision,
            analysis: Analysis(title: title, summary: "The plan was approved.",
                summaryEvidence: [Evidence(segmentID: "s1", quote: "The plan was approved.")]))
    }
    try await store.apply(revision("Initial plan"), to: meeting.id)
    let service = ScheduledFolderContext()
    let first = try KnowledgeCoordinator(store: store, contexts: service)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    await first.run(now: start)
    #expect(await service.calls == 0)
    #expect(try await first.ledger.statuses().isEmpty)
    let restarted = try KnowledgeCoordinator(store: store, contexts: service)
    await restarted.run(now: start.addingTimeInterval(2 * 3600))
    #expect(await service.calls == 0)
    await restarted.run(now: start.addingTimeInterval(3 * 3600))
    #expect(await service.calls == 1)
    let prior = try #require(await store.context(folder.id))
    try await store.apply(revision("Updated plan"), to: meeting.id)
    let another = try KnowledgeCoordinator(store: store, contexts: service)
    await another.run(now: start.addingTimeInterval(3 * 3600 + 60))
    #expect(await service.calls == 1)
    #expect(try await store.context(folder.id)?.inputRevision == prior.inputRevision)
    let fingerprint = LibraryStore.contextFingerprint(folder: folder, folders: [folder], overviews: try await store.overviews(), settings: settings)
    #expect(fingerprint != prior.inputRevision)
    #expect(try await another.ledger.statuses().isEmpty)
    await another.run(updateNow: true, now: start.addingTimeInterval(3 * 3600 + 120))
    #expect(await service.calls == 2)
    #expect(try await store.context(folder.id)?.inputRevision == fingerprint)
}
