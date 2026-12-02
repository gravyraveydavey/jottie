import Foundation
import JottieModels

/// Recording-lifetime adapter. Neither a calendar event nor microphone activity
/// alone can send a notice. The recorder calls begin only after capture succeeds.
@MainActor public final class TeamsAnnouncementCoordinator {
    private let announcer: any TeamsAnnouncing
    private let loadSettings: @MainActor @Sendable () async throws -> LibrarySettings
    private let teamsActive: @MainActor () -> Bool
    private let onUpdate: @MainActor (TeamsAnnouncementPresentation?) -> Void
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var target: TeamsMeetingTarget?
    private var recording = false
    private var paused = false
    public private(set) var presentation: TeamsAnnouncementPresentation?

    public init(announcer: any TeamsAnnouncing,
                loadSettings: @escaping @MainActor @Sendable () async throws -> LibrarySettings,
                teamsActive: @escaping @MainActor () -> Bool,
                onUpdate: @escaping @MainActor (TeamsAnnouncementPresentation?) -> Void) {
        self.announcer = announcer; self.loadSettings = loadSettings
        self.teamsActive = teamsActive; self.onUpdate = onUpdate
    }
    public func begin(target: TeamsMeetingTarget?) {
        task?.cancel(); generation = UUID(); self.target = target
        recording = true; paused = false; set(nil)
        let current = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == current { self.task = nil } }
            do {
                let settings = try await self.loadSettings()
                guard self.generation == current, !Task.isCancelled, self.recording else { return }
                guard settings.teamsAnnouncement.enabled else { return }
                let status: TeamsAnnouncementStatus
                if target == nil || !settings.selectedCalendarIDs.contains(target?.calendarID ?? "") {
                    status = .notSent("No single Teams invitation from your selected calendars was matched. Copy the notice to the correct meeting chat.")
                }
                else if settings.teamsAnnouncement.accountID.isEmpty { status = .notSent("Connect Teams notices in Settings → Integrations → Microsoft.") }
                else { status = .waiting }
                self.set(.init(status: status, message: settings.teamsAnnouncement.message))
            } catch {
                guard self.generation == current, !Task.isCancelled else { return }
                self.set(.init(status: .notSent("Announcement settings could not be loaded."), message: TeamsAnnouncementSettings.defaultMessage))
            }
        }
    }
    public func update(isRecording: Bool, isPaused: Bool) {
        paused = isPaused
        guard isRecording else {
            if recording {
                recording = false; task?.cancel(); task = nil; generation = UUID(); target = nil
                if let presentation {
                    let status: TeamsAnnouncementStatus
                    switch presentation.status {
                    case .sending: status = .uncertain
                    case .waiting: status = .notSent("Recording ended before a notice was sent.")
                    default: return
                    }
                    set(.init(status: status, message: presentation.message))
                }
            }
            return
        }
        guard recording, !paused, task == nil, presentation?.status == .waiting,
              let target, teamsActive() else { return }
        let current = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == current { self.task = nil } }
            do {
                let settings = try await self.loadSettings()
                guard self.generation == current, !Task.isCancelled, self.recording else { return }
                guard settings.teamsAnnouncement.enabled else { self.set(nil); return }
                self.set(.init(status: .sending, message: settings.teamsAnnouncement.message))
                let status = await self.announcer.announce(target: target, settings: settings, maySend: { [weak self] in
                    await self?.maySend(generation: current, settings: settings) ?? false
                })
                guard self.generation == current, !Task.isCancelled else { return }
                self.set(.init(status: status, message: settings.teamsAnnouncement.message))
            } catch {
                guard self.generation == current, !Task.isCancelled else { return }
                self.set(.init(status: .notSent("Announcement settings could not be loaded."),
                               message: self.presentation?.message ?? TeamsAnnouncementSettings.defaultMessage))
            }
        }
    }
    public func useManualNotice() {
        guard let presentation, presentation.status.canCopy else { return }
        task?.cancel(); task = nil; generation = UUID()
        set(.init(status: .notSent("Notice copied for manual sending. Automatic posting is stopped for this recording."),
                  message: presentation.message))
    }
    private func maySend(generation: UUID, settings: LibrarySettings) async -> Bool {
        guard self.generation == generation, recording, !paused, !Task.isCancelled,
              let latest = try? await loadSettings() else { return false }
        return self.generation == generation && recording && !paused && !Task.isCancelled && teamsActive()
            && latest.selectedCalendarIDs.contains(target?.calendarID ?? "")
            && latest.teamsAnnouncement == settings.teamsAnnouncement
            && latest.microsoftClientID == settings.microsoftClientID
            && latest.microsoftTenantID == settings.microsoftTenantID
            && latest.selectedCalendarIDs == settings.selectedCalendarIDs
    }
    private func set(_ presentation: TeamsAnnouncementPresentation?) {
        self.presentation = presentation; onUpdate(presentation)
    }
}
