import AppKit
import SwiftUI
import EventKit
import UniformTypeIdentifiers
import JottieModels
import JottieLibrary
import JottieKnowledge

@MainActor public final class EventKitCalendars: CalendarProvider {
    private let store = EKEventStore()
    public static var grantedDuringProcess = false
    public init() {}
    public func choices() async throws -> [CalendarChoice] {
        let granted = EKEventStore.authorizationStatus(for: .event) == .fullAccess || Self.grantedDuringProcess
            ? true : try await store.requestFullAccessToEvents()
        guard granted else { throw JottieError.unavailable("Calendar access was denied. Enable it in System Settings.") }
        Self.grantedDuringProcess = true
        store.reset()
        return store.calendars(for: .event).map { calendar in
            guard let source = calendar.source else {
                return CalendarChoice(id: calendar.calendarIdentifier, title: calendar.title,
                    account: .init(id: "", title: "Other calendars", kind: "Unknown account"))
            }
            let kind: String
            switch source.sourceType {
            case .exchange: kind = "Microsoft Exchange"
            case .calDAV: kind = "CalDAV / iCloud"
            case .local: kind = "On My Mac"
            case .subscribed: kind = "Subscription"
            case .birthdays: kind = "Birthdays"
            case .mobileMe: kind = "MobileMe"
            @unknown default: kind = "Calendar account"
            }
            return CalendarChoice(id: calendar.calendarIdentifier, title: calendar.title,
                account: .init(id: source.sourceIdentifier, title: source.title, kind: kind))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

/// Capture presentation stays in the manager; the recording engine remains in its adapter.
public struct CapturePresentation: Equatable {
    public enum State { case idle, recording, paused }
    public var state: State = .idle
    public var elapsed: String?
    public var autoRecord = false
    public var autoDecision: String?
    public var liveEnabled = false
    public var liveStatus = ""
    public var liveText = ""
    public var transcription: String?
    public var configProblem: String?
    public var mediaImport: String?
    public var importResult: String?
    public var teamsNotice: TeamsAnnouncementPresentation?
    public var googleMeetNotice: GoogleMeetNoticePresentation?
    public var transcriptionItems: [CaptureQueueItem] = []
    public init() {}
    public var isRecording: Bool { state != .idle }
    public var label: String {
        let name = state == .idle ? "Ready to record" : state == .paused ? "Recording paused" : "Recording"
        return elapsed.map { "\(name) · \($0)" } ?? name
    }
}

public struct CaptureQueueItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let detail: String
    public init(id: String, title: String, state: String, detail: String) {
        self.id = id; self.title = title; self.state = state; self.detail = detail
    }
}

@MainActor public final class LibraryViewModel: ObservableObject {
    public let store: LibraryStore
    public let coordinator: KnowledgeCoordinator
    public let account: MicrosoftAccount
    public let publisher: GraphPublisher
    @Published public var capture = CapturePresentation()
    @Published public var meetings: [MeetingOverview] = []
    @Published public var trash: [TrashEntry] = []
    @Published public var bambooStatus = "Not connected"
    @Published public var voiceStatus = "Voice learning is off"
    @Published public var updatingVoices = false
    @Published public var voiceEvidenceCounts: [UUID: Int] = [:]
    @Published public var voiceDiagnostics: [UUID: [VoiceDiagnostic]] = [:]
    @Published public var voiceCaptureTuning: [UUID: VoiceTuning] = [:]
    @Published public var syncingBamboo = false
    @Published public var bambooKey = ""
    @Published public var directoryPeople: [DirectoryPerson] = [] {
        didSet { if directoryPeople != oldValue { speakerChoices = SpeakerChoiceIndex(people: directoryPeople) } }
    }
    public private(set) var speakerChoices = SpeakerChoiceIndex()
    public var captureSettings: CaptureSettingsController?
    @Published public var hits: [OverviewHit] = []
    @Published public var folders: [Folder] = []
    @Published public var contexts: [UUID: FolderContext] = [:]
    private var meetingWork = MeetingWorkStatus([])
    @Published public var jobs: [WorkStatus] = [] {
        didSet { meetingWork = MeetingWorkStatus(jobs) }
    }
    @Published public var progress = ProcessingProgress()
    @Published public var selection = Set<UUID>() { didSet { scheduleDetailLoad() } }
    @Published public var focusedMeetingID: UUID? { didSet { scheduleDetailLoad() } }
    @Published public var oldestFirst = false
    @Published public var appearance = UserDefaults.standard.string(forKey: "jottie.appearance") ?? "system" {
        didSet { if persistPresentation { UserDefaults.standard.set(appearance, forKey: "jottie.appearance") } }
    }
    @Published public var advancedSettings = false {
        didSet { if persistPresentation { UserDefaults.standard.set(advancedSettings, forKey: "jottie.advancedSettings") } }
    }
    @Published public var recordingSettingsSection = "Capture"
    @Published public var integrationSettingsSection = "Calendars"
    @Published public var summarySettingsSection = "Automation"
    @Published public var savedSettings = LibrarySettings() {
        didSet { savedAnalysisRevision = savedSettings.analysisRevision }
    }
    @Published public var location = "all"
    @Published public var settingsTab = "General"
    @Published public var query = ""
    @Published public var tag = ""
    @Published public var filterDates = false
    @Published public var after = Calendar.current.date(byAdding: .month, value: -1, to: Date())!
    @Published public var before = Date()
    @Published public var settings = LibrarySettings()
    @Published public var calendars: [CalendarChoice] = []
    @Published var googleMeetCompanionFolder: URL?
    @Published var googleMeetCompanionBrowser: GoogleMeetCompanionSetup.Browser?
    @Published public var message: String?
    @Published public var working = false
    @Published public private(set) var updatingAllSummaries = false
    @Published public private(set) var summaryProcessingID: UUID?
    @Published public var hasMore = false
    @Published public var accountID = ""
    @Published public var codexStatus: CodexInstallation.Status?
    @Published public var codexModels: [CodexInstallation.ModelChoice] = []
    @Published public var checkingCodex = false
    @Published public var testingCodex = false
    @Published public var codexTestMessage: String?
    @Published public var cleanupProcessingID: UUID?
    @Published public var cleanupReviewMeeting: Meeting?
    @Published public var cleanupProgress = "Preparing transcript…"
    @Published var transcriptEditDrafts: [String: TranscriptPassageDraft] = [:]
    private var cleanupTask: Task<Void, Never>?
    private let cleanupRunner: (any StructuredRunner)?
    public func startTranscriptCleanup(_ meeting: Meeting, preferences: TranscriptCleanupPreferences? = nil) {
        guard cleanupTask == nil else { return }
        cleanupProcessingID = meeting.id
        cleanupReviewMeeting = nil; cleanupProgress = "Preparing transcript…"
        cleanupTask = Task { [weak self] in
            guard let self else { return }
            defer { self.cleanupProcessingID = nil; self.cleanupTask = nil }
            do {
                if let preferences {
                    try await self.store.setCleanupPreferences(preferences, meetingID: meeting.id, expectedRevision: meeting.transcriptRevision)
                }
                try await self.coordinator.prepareTranscriptCleanup(meeting.id, runner: self.cleanupRunner, progress: { [weak self] done, total in
                    await MainActor.run { self?.cleanupProgress = done == total ? "Preparing review…" : "Cleaning section \(done + 1) of \(total)…" }
                    await self?.refreshWorkStatus()
                })
                try Task.checkCancellation()
                await self.reload()
                self.cleanupReviewMeeting = try await self.store.meeting(meeting.id)
            } catch { self.message = Task.isCancelled ? "Cleanup cancelled. Your transcript is unchanged." : error.localizedDescription }
            await self.refreshWorkStatus()
        }
    }
    public var cleanupPromptRevision: String { TranscriptCleanupService.promptRevision }
    public func cleanupJob(for meeting: Meeting) -> WorkStatus? {
        meetingWork.runningCleanup(for: meeting.id)
    }
    public func isCleaning(_ meeting: Meeting) -> Bool { cleanupProcessingID == meeting.id || cleanupJob(for: meeting) != nil }
    public func cleanupStatus(for meeting: Meeting) -> String {
        cleanupJob(for: meeting)?.sectionProgress ?? (cleanupProcessingID == meeting.id ? cleanupProgress : "Preparing cleanup preview…")
    }
    public func summaryJob(for meeting: Meeting) -> WorkStatus? {
        meetingWork.summary(for: meeting.id, processingRevision: meeting.processingRevision, promptRevision: savedAnalysisRevision)
    }
    public func isSummarizing(_ meeting: Meeting) -> Bool {
        summaryProcessingID == meeting.id || summaryJob(for: meeting)?.state == "running"
    }
    public func processingStatus(for meeting: Meeting) -> String? {
        if isSummarizing(meeting) { return "Updating summary…" }
        if isCleaning(meeting) { return "Cleaning transcript…" }
        return nil
    }
    public func summaryStatus(for meeting: Meeting) -> String {
        if isSummarizing(meeting) {
            return meeting.analysis != nil || meeting.importedSummary != nil
                ? "Updating summary · previous summary remains available" : "Generating summary…"
        }
        if let job = summaryJob(for: meeting) {
            if job.state == "pending" { return "Summary update queued" }
            if ["deferred", "held"].contains(job.state) { return "Summary update failed · see Queue for details" }
        }
        guard let revision = meeting.analysis else { return "No generated summary yet" }
        if meeting.summaryNeedsIdentityRefresh { return "Speaker or meeting details changed · update available" }
        let basis = meeting.sourceMetadata?["transcriptManuallyEdited"] == "true" ? "Edited transcript" : meeting.cleanupOriginalSegments == nil ? "Original transcript" : "Cleaned transcript"
        return revision.promptRevision == savedAnalysisRevision ? "Summary up to date · \(basis)" : "Earlier prompt · update available"
    }
    private func refreshWorkStatus() async {
        do {
            let statuses = try await coordinator.ledger.statuses(), current = try await coordinator.processingProgress()
            if jobs != statuses { jobs = statuses }
            if progress != current { progress = current }
        } catch { message = error.localizedDescription }
    }
    public func cancelTranscriptCleanup() { cleanupTask?.cancel() }
    public func applyTranscriptCleanup(_ meeting: Meeting, changes: Set<String>, speakers: Set<String>) async throws {
        guard let draft = meeting.cleanupDraft else { throw JottieError.conflict("Cleanup preview is no longer available.") }
        try await store.applyCleanup(meetingID: meeting.id, draftID: draft.id, changeIDs: changes, speakerIDs: speakers)
        cleanupReviewMeeting = nil
        await reload()
    }
    public func restoreOriginalTranscript(_ meeting: Meeting) async {
        do { try await store.restoreOriginalTranscript(meetingID: meeting.id, expectedRevision: meeting.transcriptRevision); await reload() }
        catch { message = error.localizedDescription }
    }
    public func updateRecordingContext(_ meeting: Meeting, playback: String?, note: String,
                                       microphoneUsage: MicrophoneUsage? = nil, microphoneOwner: String? = nil) async throws {
        try await store.setRecordingContext(playback: playback, note: note, meetingID: meeting.id,
                                            microphoneUsage: microphoneUsage, microphoneOwner: microphoneOwner)
        await reload()
    }
    public func reconcileSpeakers(_ meeting: Meeting) async {
        guard !working else { return }
        working = true; defer { working = false }
        do {
            let updated = try await coordinator.reconcileSpeakers(meeting.id)
            await refreshMeeting(updated.id)
            message = updated.unresolvedIdentityReasons.isEmpty ? "Speaker reconciliation complete." : "Reconciliation complete; some identities remain uncertain. See Speakers for details."
        } catch { message = error.localizedDescription }
        await reload()
    }
    private let persistPresentation: Bool
    private var loadedSettings = false
    private var requestedPages = 1
    private var searchKey = ""
    private var autoSelectNextSearch = true
    public var onCaptureSettings: (() -> Void)?
    public var onRecord: (() -> Void)?
    public var onPause: (() -> Void)?
    public var onDismissTeamsNotice: (() -> Void)?
    public var onCopyTeamsNotice: (() -> Void)?
    public var onCopyGoogleMeetNotice: (() -> Void)?
    public var onDismissGoogleMeetNotice: (() -> Void)?
    public var onLinkInstantGoogleMeet: ((String) async throws -> Void)?
    public var onAutoRecord: (() -> Void)?
    public var onLive: ((Bool) -> Void)?
    public var onImportMedia: (([URL]) -> Void)?
    public var onRetryTranscription: (() -> Void)?
    public var onRemoveTranscription: ((String) throws -> Void)?
    public func removeTranscriptionFromQueue(_ item: CaptureQueueItem) {
        guard let onRemoveTranscription else { return }
        do {
            try onRemoveTranscription(item.id)
            capture.transcriptionItems.removeAll { $0.id == item.id }
            message = "Transcription removed from the queue. Audio retained."
        } catch { message = error.localizedDescription }
    }
    public init(store: LibraryStore, coordinator: KnowledgeCoordinator, account: MicrosoftAccount, publisher: GraphPublisher,
                cleanupRunner: (any StructuredRunner)? = nil) {
        self.store = store; self.coordinator = coordinator; self.account = account; self.publisher = publisher
        self.cleanupRunner = cleanupRunner
        persistPresentation = store.root.standardizedFileURL == LibraryStore.defaultRoot.standardizedFileURL
        if persistPresentation { advancedSettings = UserDefaults.standard.bool(forKey: "jottie.advancedSettings") }
    }
    public var selectedFolder: Folder? { folders.first { $0.id.uuidString == location } }
    @Published private var loadedMeeting: Meeting?
    @Published public private(set) var loadingDetail = false
    private var detailTask: Task<Void, Never>?
    private var detailRequest = UUID()
    private var detailLoadingID: UUID?
    private var detailLoadTask: Task<Meeting, Error>?
    private var reloadTask: Task<Void, Never>?
    private var loadedOverviewRevision: String?
    private var reloadRequested = false
    private var presentedVoiceReport: VoiceprintReport?
    private var voiceRefreshTask: Task<Void, Never>?
    private var voiceRefreshRequested = false
    private var searchRequest = UUID()
    private var detailID: UUID? {
        if let focusedMeetingID, selection.contains(focusedMeetingID) { return focusedMeetingID }
        return hits.first { selection.contains($0.id) }?.id ?? meetings.first { selection.contains($0.id) }?.id
    }
    public var selectedMeeting: Meeting? { loadedMeeting.flatMap { $0.id == detailID ? $0 : nil } }
    private func scheduleDetailLoad() {
        detailTask?.cancel()
        detailTask = Task { [weak self] in await self?.loadSelectedMeeting() }
    }
    public func loadSelectedMeeting(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !force, let loadedMeeting, loadedMeeting.id == detailID { return }
        guard let id = detailID else {
            detailRequest = UUID(); loadedMeeting = nil; loadingDetail = false; return
        }
        let task: Task<Meeting, Error>, request: UUID
        if !force, detailLoadingID == id, let detailLoadTask {
            task = detailLoadTask; request = detailRequest
        } else {
            request = UUID(); detailRequest = request
            let store = self.store
            task = Task { try await store.meeting(id) }
            detailLoadingID = id; detailLoadTask = task
        }
        loadingDetail = true
        let span = store.diagnostics.begin(.detailLoad)
        defer {
            store.diagnostics.end(span)
            if detailRequest == request { loadingDetail = false; detailLoadingID = nil; detailLoadTask = nil }
        }
        do {
            let value = try await task.value
            guard !Task.isCancelled, detailRequest == request, detailID == id else { return }
            if loadedMeeting != value { loadedMeeting = value }
        } catch {
            if detailRequest == request, !Task.isCancelled { message = error.localizedDescription }
        }
    }
    /// Refresh only the committed entity; no maintenance or job discovery here.
    public func refreshMeeting(_ id: UUID) async {
        do {
            let value = try await store.meeting(id), overview = MeetingOverview(value)
            let voiceInputsChanged = meetings.first { $0.id == id }?.voiceInputRevision != overview.voiceInputRevision
            if let i = meetings.firstIndex(where: { $0.id == id }) { meetings[i] = overview }
            else { meetings.append(overview) }
            if detailID == id { detailRequest = UUID(); detailLoadTask = nil; detailLoadingID = nil; loadedMeeting = value; loadingDetail = false }
            recomputePresentation()
            searchRequest = UUID()
            await search()
            if voiceInputsChanged && savedSettings.voiceLearningEnabled { scheduleVoiceRefresh() }
        } catch { message = error.localizedDescription }
    }
    private func scheduleVoiceRefresh() {
        voiceRefreshRequested = true
        guard voiceRefreshTask == nil else { return }
        voiceRefreshTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.voiceRefreshRequested = false
                do { _ = try await self.store.refreshVoiceMatches() }
                catch { if !self.voiceRefreshRequested { self.voiceStatus = "Voice re-evaluation failed: " + error.localizedDescription } }
                await self.reload()
            } while self.voiceRefreshRequested && !Task.isCancelled
            self.voiceRefreshTask = nil
        }
    }
    public var locationTitle: String {
        selectedFolder?.name ?? ["all": "All meetings", "inbox": "Import", "starred": "Starred", "queue": "Queue", "trash": "Trash", "settings": "Settings"][location] ?? "Meetings"
    }
    public var colorScheme: ColorScheme? { appearance == "system" ? nil : appearance == "dark" ? .dark : .light }
    public var settingsDirty: Bool { settings != savedSettings }
    @Published public private(set) var outdatedMeetings: [MeetingOverview] = []
    @Published public private(set) var staleFolders: [Folder] = []
    private var savedAnalysisRevision = LibrarySettings().analysisRevision
    public var updateCount: Int { outdatedMeetings.count + staleFolders.count }
    public func folderMeetings(_ folder: Folder) -> [MeetingOverview] {
        let ids = LibraryStore.descendants(folder.id, in: folders)
        return meetings.filter { $0.folderID.map(ids.contains) == true }
    }
    private func recomputePresentation() {
        let outdated = meetings.filter { $0.promptRevision != savedAnalysisRevision }
        if outdatedMeetings != outdated { outdatedMeetings = outdated }
        let stale = folders.filter { folder in
            let ids = LibraryStore.descendants(folder.id, in: folders)
            return meetings.contains { $0.folderID.map(ids.contains) == true }
                && contexts[folder.id]?.inputRevision != LibraryStore.contextFingerprint(folder: folder, folders: folders, overviews: meetings, settings: savedSettings)
        }
        if staleFolders != stale { staleFolders = stale }
    }
    public func navigate(_ destination: String) {
        searchRequest = UUID(); searchKey = ""; requestedPages = 1
        location = destination; query = ""; tag = ""; selection = []; focusedMeetingID = nil
        autoSelectNextSearch = ["all", "inbox", "starred"].contains(destination)
        Task { await search() }
    }
    public func select(_ id: UUID, extending: Bool = false, range: Bool = false) {
        if range, let anchor = focusedMeetingID, let a = hits.firstIndex(where: { $0.id == anchor }), let b = hits.firstIndex(where: { $0.id == id }) {
            selection.formUnion(hits[min(a,b)...max(a,b)].map(\.id))
        } else if extending {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else { selection = [id] }
        focusedMeetingID = id
    }
    public func selectAdjacent(_ delta: Int) {
        guard !hits.isEmpty else { return }
        let current = focusedMeetingID.flatMap { id in hits.firstIndex { $0.id == id } } ?? (delta > 0 ? -1 : hits.count)
        select(hits[min(max(0, current + delta), hits.count - 1)].id)
    }
    public func openMeeting(_ id: UUID) {
        query = ""; tag = ""; filterDates = false; autoSelectNextSearch = false
        selection = [id]; focusedMeetingID = id
    }
    public func toggleStar(_ overview: MeetingOverview) async {
        do { try await store.setStarred(!overview.starred, meetingID: overview.id); await refreshMeeting(overview.id) }
        catch { message = error.localizedDescription }
    }
    public func regenerate(_ overview: MeetingOverview) async {
        do { await regenerate(try await store.meeting(overview.id)) }
        catch { message = error.localizedDescription }
    }
    public func isSummarizing(_ overview: MeetingOverview) -> Bool {
        summaryProcessingID == overview.id || meetingWork.summary(for: overview.id, processingRevision: overview.processingRevision,
            promptRevision: savedAnalysisRevision)?.state == "running"
    }
    public func processingStatus(for overview: MeetingOverview) -> String? {
        if isSummarizing(overview) { return "Updating summary…" }
        if cleanupProcessingID == overview.id || meetingWork.runningCleanup(for: overview.id) != nil { return "Cleaning transcript…" }
        return nil
    }
    public func exportPerformanceDiagnostics() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Jottie-performance.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                var snapshot = store.diagnostics.snapshot()
                snapshot.work = try await coordinator.ledger.metrics()
                try Codec.encode(snapshot).write(to: url, options: .atomic)
            } catch { message = error.localizedDescription }
        }
    }
    public func toggleStar(_ meeting: Meeting) async {
        do { try await store.setStarred(meeting.starred != true, meetingID: meeting.id); await refreshMeeting(meeting.id) }
        catch { message = error.localizedDescription }
    }
    public func updateSummaries() async {
        guard !working else { return }
        guard savedSettings.analysisEnabled else { message = "Enable Codex analysis in Settings first."; return }
        working = true; updatingAllSummaries = true
        defer { working = false; updatingAllSummaries = false }
        do {
            for meeting in outdatedMeetings where meeting.analysisID != nil || meeting.cleanupNeedsSummary {
                summaryProcessingID = meeting.id
                try await coordinator.regenerate(meeting.id, statusChanged: { [weak self] in await self?.reload() })
                summaryProcessingID = nil
                await reload()
            }
            await coordinator.run(); await reload()
        } catch { message = error.localizedDescription; await reload() }
        summaryProcessingID = nil
    }
    public func regenerate(_ meeting: Meeting) async {
        let ownsWorking = !working
        if ownsWorking { working = true; summaryProcessingID = meeting.id }
        defer { if ownsWorking { working = false; summaryProcessingID = nil } }
        do {
            let queued = try await coordinator.regenerate(meeting.id, statusChanged: { [weak self] in await self?.reload() })
            if queued { message = "Summary added to the queue." }
            await reload()
        }
        catch { message = error.localizedDescription; await reload() }
    }
    public func summaryActionLabel(for meeting: Meeting) -> String {
        if isSummarizing(meeting) { return meeting.analysis == nil ? "Generating summary…" : "Updating summary…" }
        if summaryJob(for: meeting)?.state == "pending" { return "Summary queued" }
        return meeting.analysis == nil ? "Generate summary" : "Regenerate summary"
    }
    public func summaryActionIcon(for meeting: Meeting) -> String {
        meeting.analysis == nil ? "sparkles" : "arrow.triangle.2.circlepath"
    }
    public func removeFromQueue(_ job: WorkStatus) async {
        do {
            try await coordinator.removeWork(job)
            await refreshWorkStatus()
            message = "Task removed from the queue."
        } catch { message = error.localizedDescription }
    }
    public var tags: [String] { Array(Set(meetings.flatMap(\.tags))).sorted() }
    public var flatFolders: [(folder: Folder, depth: Int)] {
        func walk(_ parent: UUID?, depth: Int) -> [(Folder, Int)] {
            guard depth <= folders.count else { return [] }
            return folders.filter { $0.parentID == parent }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .flatMap { [($0, depth)] + walk($0.id, depth: depth + 1) }
        }
        return walk(nil, depth: 0)
    }
    public func reload() async {
        if let reloadTask { reloadRequested = true; await reloadTask.value; return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            repeat {
                self.reloadRequested = false
                await self.reloadSnapshot()
            } while self.reloadRequested && !Task.isCancelled
        }
        reloadTask = task
        await task.value
        reloadTask = nil
    }
    /// Polling reads a cheap projection token and queue state. Maintenance is
    /// owned by the coordinator/bridge, not by the window's refresh timer.
    private func reloadSnapshot() async {
        let span = store.diagnostics.begin(.overviewReload); defer { store.diagnostics.end(span) }
        do {
            let revision = try await store.overviewRevision()
            if revision != loadedOverviewRevision {
                let values = try await store.overviews(), tree = try await store.folders()
                let saved = try await store.settings()
                if !loadedSettings || settings == savedSettings { settings = saved }
                savedSettings = saved; loadedSettings = true
                var loaded: [UUID: FolderContext] = [:]
                for folder in tree { loaded[folder.id] = try await store.context(folder.id) }
                if meetings != values { meetings = values }
                let available = Set(values.map(\.id))
                selection.formIntersection(available)
                if let focusedMeetingID, !available.contains(focusedMeetingID) { self.focusedMeetingID = nil }
                if folders != tree { folders = tree }
                if contexts != loaded { contexts = loaded }
                trash = try await store.trashEntries()
                recomputePresentation()
                let hadDetail = loadedOverviewRevision != nil
                loadedOverviewRevision = revision
                searchRequest = UUID()
                await search()
                await loadSelectedMeeting(force: hadDetail)
            }
            if let report = await store.cachedVoiceReport(), report != presentedVoiceReport {
                presentedVoiceReport = report
                voiceStatus = report.message; voiceEvidenceCounts = report.usableWindows
                voiceDiagnostics = report.diagnostics; voiceCaptureTuning = report.captureTuning
            }
            await refreshWorkStatus()
        } catch { message = error.localizedDescription }
    }
    private var currentSearchKey: String {
        "\(location)|\(oldestFirst)|\(query)|\(tag)|\(filterDates)|\(filterDates ? after.timeIntervalSince1970 : 0)|\(filterDates ? before.timeIntervalSince1970 : 0)"
    }
    public func search() async {
        do {
            guard !["trash", "settings", "queue"].contains(location) else { searchRequest = UUID(); searchKey = ""; hits = []; hasMore = false; return }
            var search = SearchQuery()
            search.text = query; search.folderID = selectedFolder?.id; search.inbox = location == "inbox"
            search.starredOnly = location == "starred"; search.oldestFirst = oldestFirst
            search.tag = tag.isEmpty ? nil : tag
            if filterDates { search.after = after; search.before = before }
            let key = currentSearchKey
            if key != searchKey { searchKey = key; requestedPages = 1; searchRequest = UUID() }
            let request = searchRequest
            search.limit = 100
            var loaded: [OverviewHit] = []
            var more = false
            for page in 0..<requestedPages {
                search.offset = 0
                if page > 0, let last = loaded.last { search.cursor = SearchCursor(startedAt: last.meeting.startedAt, id: last.id) }
                let next = try await store.searchOverviews(search)
                loaded += next
                more = next.count == 100
                if !more { break }
            }
            if !Task.isCancelled, searchRequest == request, searchKey == key, currentSearchKey == key {
                if hits != loaded { hits = loaded }; if hasMore != more { hasMore = more }
                let filtered = !query.isEmpty || !tag.isEmpty || filterDates || location == "starred"
                if filtered { selection.formIntersection(loaded.map(\.id)) }
                if selection.isEmpty && (autoSelectNextSearch || filtered), let first = loaded.first { select(first.id) }
                autoSelectNextSearch = false
                if selectedMeeting == nil { await loadSelectedMeeting() }
            }
        } catch { message = error.localizedDescription }
    }
    public func reevaluateVoices() async {
        guard !updatingVoices else { return }
        updatingVoices = true
        defer { updatingVoices = false }
        do {
            let report = try await store.refreshVoiceMatches(force: true)
            message = report.message + " · \(report.changedMeetings) meetings updated. Existing summaries are unchanged."
            await reload()
        } catch { message = error.localizedDescription }
    }
    public func eraseVoices() async {
        guard !updatingVoices else { return }
        updatingVoices = true
        defer { updatingVoices = false }
        do {
            try await store.eraseVoiceprints()
            settings = try await store.settings(); savedSettings = settings
            await reload()
            message = "Local voice evidence erased and voice learning switched off. Manual speaker corrections are retained."
        } catch { message = error.localizedDescription }
    }
    public func loadMore() async {
        guard hasMore, let last = hits.last else { return }
        let key = searchKey, request = UUID(); searchRequest = request
        requestedPages += 1
        var query = SearchQuery()
        query.text = self.query; query.folderID = selectedFolder?.id; query.inbox = location == "inbox"
        query.starredOnly = location == "starred"; query.oldestFirst = oldestFirst
        query.tag = tag.isEmpty ? nil : tag
        if filterDates { query.after = after; query.before = before }
        query.limit = 100; query.cursor = SearchCursor(startedAt: last.meeting.startedAt, id: last.id)
        do {
            let page = try await store.searchOverviews(query)
            guard !Task.isCancelled, searchKey == key, currentSearchKey == key, searchRequest == request else { return }
            let existing = Set(hits.map(\.id))
            hits += page.filter { !existing.contains($0.id) }
            hasMore = page.count == 100
        } catch { message = error.localizedDescription }
    }
    @discardableResult public func saveSettings(processPending: Bool = true) async -> Bool {
        let previous = savedSettings
        do {
            settings.codexModel = settings.codexModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if settings.bambooEnabled { settings.bambooCompany = try BambooHR.company(settings.bambooCompany) }
            try await store.saveSettings(settings); settings = try await store.settings(); savedSettings = settings
            // Consent changes retain immediate cleanup semantics even though
            // routine overview refresh no longer performs voice maintenance.
            if previous.voiceLearningEnabled && !settings.voiceLearningEnabled {
                _ = try await store.refreshVoiceMatches(force: true)
            } else if settings.voiceLearningEnabled { scheduleVoiceRefresh() }
            message = "Settings saved. Existing analyses are unchanged."
            await reload()
            if processPending { Task { await coordinator.run(); await reload() } }
            return true
        }
        catch { message = error.localizedDescription; return false }
    }
    public func openSettings() async {
        do { settings = try await store.settings(); savedSettings = settings; loadedSettings = true; navigate("settings") }
        catch { message = error.localizedDescription }
    }
    public func checkCodex() async {
        guard !checkingCodex else { return }
        checkingCodex = true; defer { checkingCodex = false }
        let path = settings.codexPath
        let result = await CodexInstallation.probe(path: path)
        if settings.codexPath == path {
            codexStatus = result
            let choices = result.version == nil ? [] : await CodexInstallation.models(path: result.executable)
            if settings.codexPath == path { codexModels = choices }
        }
    }
    public var codexEfforts: [String] {
        [""] + (codexModels.first { $0.id == settings.codexModel }?.efforts ?? Array(LibrarySettings.efforts.dropFirst()))
    }
    public func testCodex() async {
        guard !testingCodex else { return }
        testingCodex = true; codexTestMessage = nil
        defer { testingCodex = false }
        await checkCodex()
        guard let status = codexStatus, status.ready else { return }
        do {
            try await CodexRunner(executable: status.executable, timeout: 120, model: settings.codexModel, effort: settings.codexEffort).testConnection()
            codexTestMessage = "Connection successful. Codex returned a valid structured response."
        } catch { codexTestMessage = error.localizedDescription }
    }
    @discardableResult public func saveFolder(_ folder: Folder) async -> Bool {
        do { try await store.saveFolder(folder); await reload(); return true }
        catch { message = error.localizedDescription; return false }
    }
    public func move(_ ids: [UUID], to folder: UUID?) async {
        do { try await store.file(ids, into: folder); await reload() }
        catch { message = error.localizedDescription }
    }
    public func drop(_ strings: [String], into folder: UUID?) -> Bool {
        guard let text = strings.first else { return false }
        if text.hasPrefix("meeting:") {
            let ids = text.dropFirst(8).split(separator: ",").compactMap { UUID(uuidString: String($0)) }
            guard !ids.isEmpty else { return false }
            Task { await move(ids, to: folder) }; return true
        }
        if text.hasPrefix("folder:"), let id = UUID(uuidString: String(text.dropFirst(7))),
           var value = folders.first(where: { $0.id == id }) {
            value.parentID = folder
            Task { await saveFolder(value) }; return true
        }
        return false
    }
    public func importTranscripts() {
        let panel = NSOpenPanel()
        panel.title = "Import into Jottie"; panel.prompt = "Import"
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie, .plainText, .text] + ["md", "markdown", "doc", "docx"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose audio or video files, transcript documents, or folders containing Markdown, text or Word transcripts. Transcript subfolders are included. Originals are preserved."
        guard panel.runModal() == .OK else { return }
        importURLs(panel.urls)
    }
    /// One selection can contain documents and media. Only explicitly selected
    /// media files enter capture; folder traversal remains text-only.
    public func importURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        navigate("queue")
        let media = urls.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true,
                  let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return type.conforms(to: .audio) || type.conforms(to: .movie)
        }
        let documents = urls.filter { !media.contains($0) }
        if !media.isEmpty {
            if let onImportMedia { onImportMedia(media) }
            else { message = "Audio and video import is available in the full Jottie app. Open Jottie without the library-only command to transcribe these files." }
        }
        guard !documents.isEmpty else { return }
        Task {
            working = true; defer { working = false }
            do {
                let report = try await store.importTranscripts(from: documents)
                message = "Imported/updated \(report.imported) transcripts; \(report.unchanged) unchanged, \(report.failures.count) could not be read. Originals preserved."
                    + report.failures.prefix(3).map { "\n" + $0 }.joined()
                await reload()
                await coordinator.run(); await reload()
            } catch { message = error.localizedDescription }
        }
    }
    public func export() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let ids = Array(selection)
        Task {
            do { try await store.export(ids, to: url); message = "Exported \(ids.count) Markdown files." }
            catch { message = error.localizedDescription }
        }
    }
    public func updateNow() async {
        working = true; defer { working = false }
        await coordinator.run(updateNow: true); await reload()
    }
    public func processQueue() async {
        working = true; defer { working = false }
        await coordinator.run(); await reload()
    }
    public func regenerate() async {
        guard !working else { return }
        working = true; defer { working = false }
        defer { summaryProcessingID = nil }
        do {
            for id in selection {
                summaryProcessingID = id
                try await coordinator.regenerate(id, statusChanged: { [weak self] in await self?.reload() })
            }
            await reload()
        } catch { message = error.localizedDescription; await reload() }
    }
    public func retry(_ job: WorkStatus) async {
        if job.isTranscriptCleanup {
            if let id = job.id.split(separator: ":").dropFirst().first.flatMap({ UUID(uuidString: String($0)) }) {
                navigate("all"); openMeeting(id)
            }
            message = "Open Transcript → Cleanup suggestions to review options and start cleanup again."
            return
        }
        do { try await coordinator.retryWork(job); await reload() }
        catch { message = error.localizedDescription }
    }
    public func trashSelection() {
        let alert = NSAlert()
        alert.messageText = "Move \(selection.count) meeting(s) to Jottie Trash?"
        alert.informativeText = "Records can be restored for 48 hours, then are deleted when Jottie is running. Published copies are retained."
        alert.addButton(withTitle: "Move to Trash"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do { try await store.trash(Array(selection)); selection = []; await reload() }
            catch { message = error.localizedDescription }
        }
    }
    public func restoreTrash(_ item: TrashEntry) async {
        do { try await store.restoreTrash(item.id); await reload(); message = "Meeting restored." }
        catch { message = error.localizedDescription }
    }
    public func emptyTrash() async {
        do { let count = try await store.purgeTrash(emptyAll: true); await reload(); message = "Deleted \(count) meetings from Trash." }
        catch { message = error.localizedDescription }
    }
    public func refreshPeople(for meeting: Meeting, showMessage: Bool = true) async {
        do {
            let current = try await store.meeting(meeting.id)
            let saved = try await store.settings()
            guard saved.bambooEnabled else { message = "Connect BambooHR in Settings → Integrations first."; return }
            let company = try BambooHR.company(saved.bambooCompany)
            let directory = try await store.peopleDirectory()
            let matches = try await directory.matching(current.directoryIdentityCandidates, company: company)
            _ = try await store.setParticipantContext(matches, meetingID: current.id)
            await reload()
            if showMessage { message = "Matched \(matches.count) of \(current.directoryIdentityCandidates.count) invitation/transcript identities against the local directory." }
        } catch { message = error.localizedDescription }
    }
    public func attachCalendar(_ event: CalendarEventContext?, to meeting: Meeting) async {
        do {
            try await store.setCalendarContext(event, meetingID: meeting.id)
            await reload()
            message = nil
            if savedSettings.bambooEnabled { await refreshPeople(for: meeting, showMessage: false) }
        } catch { message = error.localizedDescription }
    }
    public func loadDirectoryPeople() async {
        guard savedSettings.bambooEnabled, let company = try? BambooHR.company(savedSettings.bambooCompany) else { directoryPeople = []; return }
        do {
            let people = try await store.peopleDirectory().snapshot(company: company).people
            if directoryPeople != people { directoryPeople = people }
        }
        catch { message = error.localizedDescription }
    }
    public func saveAliases(_ text: String, for person: DirectoryPerson) async {
        do {
            let company = try BambooHR.company(savedSettings.bambooCompany)
            let directory = try await store.peopleDirectory()
            try await directory.setAliases(text.components(separatedBy: ","), employeeID: person.id, company: company)
            await loadDirectoryPeople()
            message = "Aliases saved locally. Regenerate a meeting to use them in new analysis."
        } catch { message = error.localizedDescription }
    }
    public func refreshBambooStatus() async {
        guard let company = try? BambooHR.company(settings.bambooCompany) else { bambooStatus = "Enter a company address to connect."; return }
        do {
            let directory = try await store.peopleDirectory()
            let snapshot = try await directory.snapshot(company: company)
            guard (try? BambooHR.company(settings.bambooCompany)) == company else { return }
            if directoryPeople != snapshot.people { directoryPeople = snapshot.people }
            bambooStatus = snapshot.syncedAt.map { "\(snapshot.people.count) people · Last synced \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Not synced yet"
        } catch { bambooStatus = error.localizedDescription }
    }
    public func syncBamboo() async {
        guard !syncingBamboo else { return }
        syncingBamboo = true; defer { syncingBamboo = false }
        do {
            let company = try BambooHR.company(settings.bambooCompany)
            let key = bambooKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = try key.isEmpty ? BambooKeychain.read(company: company) : key
            guard let secret, !secret.isEmpty else { throw JottieError.invalid("Enter a BambooHR API key first.") }
            let people = try await BambooHR.fetch(company: company, key: secret)
            guard (try? BambooHR.company(settings.bambooCompany)) == company else { throw JottieError.conflict("Company changed during sync. Retry for the selected company.") }
            // Commit only after a complete successful fetch. A failure keeps the previous cache intact.
            try BambooKeychain.save(secret, company: company)
            bambooKey = ""
            let directory = try await store.peopleDirectory()
            try await directory.replace(people, company: company)
            settings.bambooCompany = company; settings.bambooEnabled = true
            guard await saveSettings(processPending: false) else { return }
            await refreshBambooStatus()
            message = "BambooHR directory synced. Names and job titles will enrich new analysis and explicit regenerations."
        } catch { bambooStatus = error is JottieError ? error.localizedDescription : "Could not connect to BambooHR. Check your connection and try again." }
    }
    public func disconnectBamboo() async {
        do {
            if let company = try? BambooHR.company(settings.bambooCompany) { try BambooKeychain.remove(company: company) }
            let directory = try await store.peopleDirectory(); try await directory.clear()
            settings.bambooEnabled = false; bambooKey = ""
            _ = await saveSettings(processPending: false); await refreshBambooStatus()
        } catch { message = error.localizedDescription }
    }
    public func signIn() async {
        do {
            try account.configure(clientID: settings.microsoftClientID, tenantID: settings.microsoftTenantID)
            guard let controller = NSApp.keyWindow?.contentViewController else { throw JottieError.unavailable("Open Jottie's library window first.") }
            accountID = try await account.signIn(presenting: controller)
            message = "Microsoft account connected. Choose a destination for a folder to enable publishing."
        } catch { message = error.localizedDescription }
    }
    public func configurePublisher() {
        try? account.configure(clientID: settings.microsoftClientID, tenantID: settings.microsoftTenantID)
    }
    @Published public var connectingTeams = false
    public func connectTeamsNotices() async {
        guard !connectingTeams else { return }
        connectingTeams = true
        defer { connectingTeams = false }
        let clientID = settings.microsoftClientID, tenantID = settings.microsoftTenantID
        do {
            try account.configure(clientID: clientID, tenantID: tenantID)
            guard let controller = NSApp.keyWindow?.contentViewController else { throw JottieError.unavailable("Open Jottie's library window first.") }
            let id = try await account.signIn(presenting: controller, forTeams: true)
            var saved = try await store.settings()
            guard saved.microsoftClientID == clientID, saved.microsoftTenantID == tenantID,
                  settings.microsoftClientID == clientID, settings.microsoftTenantID == tenantID else {
                throw JottieError.conflict("Microsoft settings changed during sign-in. Save and reconnect Teams notices.")
            }
            saved.teamsAnnouncement.accountID = id
            try await store.saveSettings(saved)
            settings.teamsAnnouncement.accountID = id; savedSettings = saved
            message = "Teams notices connected. Announcements use this Microsoft account and your saved message."
        } catch { message = error.localizedDescription }
    }
    public func copyTeamsNotice() {
        guard let notice = capture.teamsNotice else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(notice.message, forType: .string)
        onCopyTeamsNotice?()
        message = "Recording notice copied. Paste it into the meeting chat."
    }
    func setUpGoogleMeetCompanion(in browser: GoogleMeetCompanionSetup.Browser) {
        do {
            googleMeetCompanionFolder = try GoogleMeetCompanionSetup.prepare(for: browser)
            googleMeetCompanionBrowser = browser
            copyGoogleMeetCompanionPath()
        } catch { message = error.localizedDescription }
    }
    func copyGoogleMeetCompanionPath() {
        guard let folder = googleMeetCompanionFolder else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(folder.path, forType: .string)
    }
    public func copyGoogleMeetNotice() {
        guard let notice = capture.googleMeetNotice, notice.canCopy else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(notice.message, forType: .string)
        onCopyGoogleMeetNotice?()
    }
    public func dismissGoogleMeetNotice() { capture.googleMeetNotice = nil; onDismissGoogleMeetNotice?() }
    public func dismissTeamsNotice() { capture.teamsNotice = nil; onDismissTeamsNotice?() }
    public func connect(_ folder: Folder, url: String) async {
        do {
            guard !accountID.isEmpty else { throw JottieError.invalid("Sign into Microsoft first in Library Settings.") }
            let destination = try await publisher.resolve(folderURL: url, accountID: accountID, tenantID: settings.microsoftTenantID)
            var value = folder; value.destination = destination
            try await store.saveFolder(value); await reload()
            message = "Publishing enabled for \(folder.name) and its subfolders."
        } catch { message = error.localizedDescription }
    }
    public func copyMCPConfig(allowWrites: Bool = false) {
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? "jottie"
        let config = """
        [mcp_servers.jottie]
        command = "\(executable.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))"
        args = ["mcp", "serve", "--library", "\(store.root.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))"\(allowWrites ? ", \"--allow-writes\"" : "")]
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(config, forType: .string)
        message = "Codex MCP configuration copied."
    }
}
