import Darwin
import Foundation
import SQLite3
import Testing
import JottieModels
@testable import JottieLibrary
import JottieKnowledge
@testable import JottieUI

private func performanceRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-performance-\(UUID())")
    try LibraryStore.directory(root)
    return root
}
private func performanceMeeting(_ index: Int, segments: Int = 30) -> Meeting {
    Meeting(sourceID: "synthetic-performance-\(index)", title: "Planning \(index)", startedAt: Date(timeIntervalSince1970: Double(index)),
        segments: (0..<segments).map { Segment(id: "s\($0)", speaker: "them 1", startMS: $0 * 2000, endMS: ($0 + 1) * 2000,
            text: "An invented team approved the launch plan and assigned the next review.") })
}

@Test func warmCatalogReadsNoMeetingBodiesAndSaveKeepsIndexUsable() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    let values = (0..<50).map { performanceMeeting($0) }
    for value in values { try await store.save(value) }
    #expect(try await store.overviews().count == 50)
    let before = metrics.snapshot().counts
    var query = SearchQuery(); query.limit = 10; query.text = "launch"
    #expect(try await store.searchOverviews(query).count == 10)
    #expect(try await store.searchOverviews(query, checkExternalChanges: true).count == 10)
    _ = try await store.overviews(); _ = try await store.overviewRevision()
    let warm = metrics.snapshot().counts
    #expect(warm["overviewDecode"] == before["overviewDecode"])
    #expect(warm["meetingRead"] == before["meetingRead"])
    #expect(warm["meetingScan"] == before["meetingScan"])
    #expect(warm["voiceReevaluation"] == nil)
    try await store.setStarred(true, meetingID: values[0].id)
    let afterSave = metrics.snapshot().counts
    query.starredOnly = true
    #expect(try await store.searchOverviews(query).map(\.id) == [values[0].id])
    #expect(metrics.snapshot().counts["meetingRead"] == afterSave["meetingRead"])
    #expect(metrics.snapshot().counts["searchFallback"] == nil)
}

@Test func incrementalReconciliationReadsOnlyChangedMeetingsAndFindsExternalEdits() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    var one = performanceMeeting(1), two = performanceMeeting(2)
    try await store.save(one); try await store.save(two); try await store.reconcile()
    let unchanged = metrics.snapshot().counts
    try await store.reconcile()
    #expect(metrics.snapshot().counts["meetingRead"] == unchanged["meetingRead"])
    one.title = "External replacement"
    try Codec.encode(one).write(to: store.meetingDirectory(one.id).appendingPathComponent("meeting.json"), options: .atomic)
    var query = SearchQuery(); query.text = "replacement"
    #expect(try await store.search(query).map(\.id) == [one.id])
    #expect(metrics.snapshot().counts["meetingScan"] == nil)
    #expect(try await store.overviews().first { $0.id == one.id }?.displayTitle == one.title)
    two.title = "Written by another instance"
    let other = try LibraryStore(root: root)
    try await other.save(two)
    #expect(try await store.overviews().first { $0.id == two.id }?.displayTitle == two.title)
    try await store.trash([one.id])
    #expect(try await store.overviews().map(\.id) == [two.id])
}

@Test func unchangedVoiceInputsReuseTheReportWithoutReadingMeetingBodies() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    let value = performanceMeeting(1); try await store.save(value)
    _ = try await store.refreshVoiceMatches()
    let before = metrics.snapshot().counts
    _ = try await store.refreshVoiceMatches()
    #expect(metrics.snapshot().counts["meetingScan"] == before["meetingScan"])
    #expect(metrics.snapshot().counts["voiceReevaluation"] == 1)
    #expect(metrics.snapshot().counts["voiceCacheHit"] == 1)
    try await store.setSpeakers(names: ["them 1": "Invented Person"], roles: [:], meetingID: value.id)
    _ = try await store.refreshVoiceMatches()
    #expect(metrics.snapshot().counts["voiceReevaluation"] == 2)
}

@Test func unavailableProjectionIsNotDeletedAndCanonicalContentRemainsUsable() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let value = performanceMeeting(1), broken = Data("synthetic invalid database".utf8)
    let directory = root.appendingPathComponent("Meetings/\(value.id)")
    try LibraryStore.directory(directory)
    try Codec.encode(value).write(to: directory.appendingPathComponent("meeting.json"))
    try broken.write(to: root.appendingPathComponent("search.sqlite"))
    let ledger = try WorkLedger(root: root)
    try await ledger.enqueue("keep-me", stage: "Synthetic")
    let store = try LibraryStore(root: root)
    #expect(try await store.overviews().map(\.id) == [value.id])
    #expect(try Data(contentsOf: root.appendingPathComponent("search.sqlite")) == broken)
    #expect(try await ledger.statuses().map(\.id) == ["keep-me"])
}

@Test @MainActor func idleOverviewPollingDoesNoMaintenanceAndSelectionLoadsOneDetail() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    for i in 0..<5 { try await store.save(performanceMeeting(i)) }
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store),
        account: MicrosoftAccount(), publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: root))
    await model.reload()
    let before = metrics.snapshot().counts
    await model.reload(); await model.reload()
    #expect(metrics.snapshot().counts["meetingRead"] == before["meetingRead"])
    #expect(metrics.snapshot().counts["meetingScan"] == before["meetingScan"])
    #expect(metrics.snapshot().counts["voiceReevaluation"] == nil)
    #expect(metrics.snapshot().counts["projectionReconcile"] == before["projectionReconcile"])
    let target = try #require(model.hits.last?.id)
    model.select(target); await model.loadSelectedMeeting()
    #expect(model.selectedMeeting?.id == target)
    #expect(metrics.snapshot().counts["meetingRead", default: 0] - before["meetingRead", default: 0] == 1)
    let span = metrics.begin(.speakerAssignment)
    try await store.assignTranscriptSpeaker(meetingID: target, label: "them 1", assignment: SpeakerAttribution(name: "Invented Person", method: "manual"))
    await model.refreshMeeting(target); metrics.end(span)
    #expect(model.selectedMeeting?.speakerAttributions?["s0"]?.name == "Invented Person")
    #expect(metrics.snapshot().counts["meetingScan"] == before["meetingScan"])
    #expect(metrics.snapshot().counts["voiceReevaluation"] == nil)
}

@Test func directoryConnectionIsReusedAcrossLibraryOwners() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), first = try LibraryStore(root: root, diagnostics: metrics)
    let second = try LibraryStore(root: root, diagnostics: metrics)
    let a = try await first.peopleDirectory(), b = try await second.peopleDirectory()
    #expect(a === b)
    #expect(metrics.snapshot().counts["directoryOpen"] == 1)
    try await a.replace([DirectoryPerson(id: "test", name: "Invented Person")], company: "synthetic")
    try await a.setAliases(["Example"], employeeID: "test", company: "synthetic")
    #expect(try await b.snapshot(company: "synthetic").people.first?.aliases == ["Example"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_PERFORMANCE_SCALE"] == "1"))
func syntheticCatalogScaleMeasurements() async throws {
    for size in [50, 500, 5000] {
        let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
        // Seed canonical fixtures directly to measure one recovery pass, not
        // thousands of independent durable interactive saves during setup.
        for i in 0..<size {
            let value = performanceMeeting(i, segments: 100)
            let directory = store.meetingDirectory(value.id)
            try LibraryStore.directory(directory)
            try Codec.encode(value).write(to: directory.appendingPathComponent("meeting.json"))
        }
        try await store.reconcile()
        let before = metrics.snapshot().counts
        let clock = ContinuousClock(), start = clock.now
        let summaries = try await store.overviews()
        var query = SearchQuery(); query.text = "launch"; query.limit = 50
        let page = try await store.searchOverviews(query)
        let elapsed = start.duration(to: clock.now)
        #expect(summaries.count == size && page.count == 50)
        #expect(metrics.snapshot().counts["meetingRead"] == before["meetingRead"])
        print("Jottie synthetic scale: \(size) meetings / \(size * 100) passages; warm metadata + FTS page: \(elapsed)")
        if ProcessInfo.processInfo.environment["JOTTIE_REPEAT_SCALE"] == "1" {
            var samples: [Double] = []
            for _ in 0..<9 {
                let start = DispatchTime.now().uptimeNanoseconds
                let rows = try await store.overviews()
                let hits = try await store.searchOverviews(query)
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                #expect(rows.count == size && hits.count == 50)
            }
            #expect(metrics.snapshot().counts["meetingRead"] == before["meetingRead"])
            print("JOTTIE_BENCH repeat_catalog_scale_\(size) \(samples)")
        }
    }
}

@Test func incompleteProjectionRepairPublishesANewRevisionEvenWithCurrentRowStamps() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    try await store.save(performanceMeeting(0)); try await store.reconcile()
    let before = try await store.overviewRevision()
    var db: OpaquePointer?
    #expect(sqlite3_open(root.appendingPathComponent("search.sqlite").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, "UPDATE projection_meta SET value='0' WHERE key='complete'", nil, nil, nil) == SQLITE_OK)
    try await store.reconcile()
    #expect(try await store.overviewRevision() != before)
}

@Test @MainActor func failedDetailLoadCanRetryAndPurgedTrashRefreshes() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store),
        account: MicrosoftAccount(), publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: root))
    var meeting = performanceMeeting(1)
    await model.reload(); model.openMeeting(meeting.id); await model.loadSelectedMeeting()
    #expect(model.selectedMeeting == nil)
    try await store.save(meeting); await model.loadSelectedMeeting(force: true)
    #expect(model.selectedMeeting?.id == meeting.id)
    try await store.trash([meeting.id]); await model.reload()
    #expect(model.trash.count == 1)
    _ = try await store.purgeTrash(emptyAll: true); await model.reload()
    #expect(model.trash.isEmpty)
    meeting.title = "Retried" // A normal save can still update its projection after repair.
    try await store.save(meeting)
    #expect(try await store.overviews().first?.displayTitle == "Retried")
}

@Test func overviewCursorHandlesEqualDatesBothOrdersAndDeletedCursorRows() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var ids: [UUID] = []
    for i in 0..<23 {
        var value = performanceMeeting(i); value.startedAt = Date(timeIntervalSince1970: 123.25)
        ids.append(value.id); try await store.save(value)
    }
    for oldest in [false, true] {
        var query = SearchQuery(); query.limit = 7; query.oldestFirst = oldest
        var result: [UUID] = []
        while true {
            let page = try await store.searchOverviews(query)
            result += page.map(\.id)
            guard let last = page.last else { break }
            query.cursor = SearchCursor(startedAt: last.meeting.startedAt, id: last.id)
        }
        #expect(result == ids.sorted { $0.uuidString < $1.uuidString })
    }
    var query = SearchQuery(); query.limit = 7
    let page = try await store.searchOverviews(query), last = try #require(page.last)
    query.cursor = SearchCursor(startedAt: last.meeting.startedAt, id: last.id)
    try await store.trash([last.id])
    #expect(try await store.searchOverviews(query).count == 7)
}

@Test func legacyProjectionMigratesWithoutChangingCanonicalContentOrJobs() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let value = performanceMeeting(1), canonical = try Codec.encode(value)
    let path = root.appendingPathComponent("Meetings/\(value.id)/meeting.json")
    try LibraryStore.directory(path.deletingLastPathComponent()); try canonical.write(to: path)
    var db: OpaquePointer?
    #expect(sqlite3_open(root.appendingPathComponent("search.sqlite").path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE meeting_catalog(id TEXT PRIMARY KEY,folderID TEXT,started REAL NOT NULL)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let ledger = try WorkLedger(root: root)
    try await ledger.enqueue("preserved", stage: "Test"); try await ledger.remove("preserved")
    let store = try LibraryStore(root: root)
    #expect(try await store.overviews().map(\.id) == [value.id])
    #expect(try Data(contentsOf: path) == canonical)
    try await ledger.enqueue("preserved", stage: "Test")
    #expect(try await ledger.statuses().isEmpty)
}

@Test @MainActor func anotherLibraryTrashingTheSelectionClearsCachedDetail() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root), value = performanceMeeting(0)
    try await store.save(value)
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store),
        account: MicrosoftAccount(), publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: root))
    await model.reload()
    #expect(model.selectedMeeting?.id == value.id)
    let writer = try LibraryStore(root: root)
    try await writer.trash([value.id]); await model.reload()
    #expect(model.selectedMeeting == nil && model.selection.isEmpty)
    #expect(model.meetings.isEmpty && model.trash.count == 1)
}

@Test func idleKnowledgeTicksUseMetadataWithoutRescanningTranscripts() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    var settings = LibrarySettings(); settings.analysisEnabled = true
    try await store.saveSettings(settings)
    for index in 0..<12 {
        var meeting = performanceMeeting(index)
        meeting.analysis = AnalysisRevision(transcriptRevision: meeting.transcriptRevision, promptRevision: settings.analysisRevision,
            analysis: Analysis(title: meeting.title, summary: "The launch was approved.",
                summaryEvidence: [Evidence(segmentID: "s0", quote: "approved the launch plan")], tags: ["synthetic"]))
        try await store.save(meeting)
    }
    let coordinator = try KnowledgeCoordinator(store: store)
    await coordinator.run()
    let before = metrics.snapshot().counts
    await coordinator.run()
    #expect(metrics.snapshot().counts["meetingScan"] == before["meetingScan"])
    #expect(metrics.snapshot().counts["meetingRead"] == before["meetingRead"])
    #expect(metrics.snapshot().counts["canonicalCommit"] == before["canonicalCommit"])
}

@Test @MainActor func preparedMeetingAndItsCardFollowTheSameSummaryJob() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var meeting = performanceMeeting(4)
    meeting.preparation = PreparationState(sourceRevision: "before-edit", meeting: meeting, unresolved: [:])
    try await store.save(meeting)
    let coordinator = try KnowledgeCoordinator(store: store)
    let model = LibraryViewModel(store: store, coordinator: coordinator,
        account: MicrosoftAccount(), publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: root))
    let revision = try await store.settings().analysisRevision
    let current = "analysis:\(meeting.id):before-edit:\(revision)"
    let obsolete = "analysis:\(meeting.id):\(meeting.transcriptRevision):\(revision)"
    #expect(try await coordinator.ledger.begin(obsolete, stage: "Meeting analysis"))
    await model.reload()
    let card = try #require(model.hits.first?.meeting)
    #expect(!model.isSummarizing(meeting) && !model.isSummarizing(card))
    #expect(try await coordinator.ledger.begin(current, stage: "Meeting analysis"))
    await model.reload()
    #expect(model.isSummarizing(meeting) && model.isSummarizing(card))
    try await coordinator.ledger.finish(current)
    let cleanup = "cleanup:\(meeting.id):manual"
    #expect(try await coordinator.ledger.begin(cleanup, stage: "Transcript cleanup preview"))
    await model.reload()
    #expect(model.processingStatus(for: card) == "Cleaning transcript…")
    #expect(model.isCleaning(meeting))
}

@Test func identicalDirectoryContextKeepsTheProjectionRevision() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    let meeting = performanceMeeting(1)
    try await store.save(meeting)
    let before = try await store.overviewRevision()
    let commits = metrics.snapshot().counts["canonicalCommit"]
    let current = try await store.setParticipantContext([], meetingID: meeting.id)
    #expect(current.participantContext == nil)
    #expect(try await store.overviewRevision() == before)
    #expect(metrics.snapshot().counts["canonicalCommit"] == commits)
}

@Test func overviewReadersSeeCommittedChangesFromOtherConnections() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let writer = try LibraryStore(root: root)
    var meeting = performanceMeeting(1)
    try await writer.save(meeting)
    let readers = try [LibraryStore(root: root), LibraryStore(root: root, readOnly: true)]
    for reader in readers {
        #expect(try await reader.overviews().first?.displayTitle == meeting.title)
        #expect(try await reader.overviews().count == 1)
    }
    meeting.title = "Amended plan"
    try await writer.save(meeting)
    for reader in readers { #expect(try await reader.overviews().first?.displayTitle == meeting.title) }
    try await writer.trash([meeting.id])
    for reader in readers { #expect(try await reader.overviews().isEmpty) }
}

@Test func fullTextSnippetsFollowFilteredPageOrderAndCursor() async throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let metrics = PerformanceDiagnostics(), store = try LibraryStore(root: root, diagnostics: metrics)
    let folder = Folder(name: "Synthetic launches")
    try await store.saveFolder(folder)
    var filed = [Meeting]()
    for index in 0..<8 {
        var value = performanceMeeting(index)
        value.startedAt = Date(timeIntervalSince1970: Double(index / 2))
        value.folderID = index == 7 ? nil : folder.id
        value.starred = index % 3 != 0
        try await store.save(value)
        if value.starred == true && value.folderID == folder.id { filed.append(value) }
    }
    for oldestFirst in [false, true] {
        var query = SearchQuery(); query.text = "approved launch"; query.folderID = folder.id
        query.starredOnly = true; query.oldestFirst = oldestFirst; query.limit = 2
        let expected = filed.sorted {
            if $0.startedAt == $1.startedAt { return $0.id.uuidString < $1.id.uuidString }
            return oldestFirst ? $0.startedAt < $1.startedAt : $0.startedAt > $1.startedAt
        }
        let first = try await store.searchOverviews(query)
        let last = try #require(first.last)
        query.cursor = SearchCursor(startedAt: last.meeting.startedAt, id: last.id)
        let second = try await store.searchOverviews(query)
        #expect((first + second).map(\.id) == expected.map(\.id))
        #expect((first + second).allSatisfy { $0.snippet.contains("launch") })
        query.cursor = nil; query.offset = 2
        #expect(try await store.searchOverviews(query) == second)
    }
    #expect(metrics.snapshot().counts["projectionSQLFailure"] == nil)
}

@Test func fileStampsMatchExistingProjectionForFilesDirectoriesLinksAndMissingPaths() throws {
    let root = try performanceRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("meeting.json"), link = root.appendingPathComponent("link")
    try Data("synthetic".utf8).write(to: file)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    func legacyStamp(_ url: URL) -> String {
        guard let info = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
        return "\(info[.size] ?? 0):\((info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(info[.systemFileNumber] ?? 0)"
    }
    for nanos in [0, 1, 28_999_140, 125_432_123, 999_999_915] {
        let stamp = timespec(tv_sec: 1_796_385_175, tv_nsec: nanos)
        let times = [stamp, stamp]
        #expect(utimensat(AT_FDCWD, file.path, times, 0) == 0)
        #expect(LibraryStore.fileStamp(file) == legacyStamp(file))
    }
    for url in [root, link, root.appendingPathComponent("missing")] {
        #expect(LibraryStore.fileStamp(url) == legacyStamp(url))
    }
}
