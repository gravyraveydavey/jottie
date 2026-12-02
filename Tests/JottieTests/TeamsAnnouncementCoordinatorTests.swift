import Foundation
import Testing
import JottieModels
import JottieKnowledge

private actor ControlledTeamsAnnouncer: TeamsAnnouncing {
    var calls = 0
    var permissions: [Bool] = []
    var hold = false
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() { hold = true }
    func resume() { hold = false; continuation?.resume(); continuation = nil }
    func announce(target: TeamsMeetingTarget, settings: LibrarySettings,
                  maySend: @escaping @Sendable () async -> Bool) async -> TeamsAnnouncementStatus {
        calls += 1
        if hold { await withCheckedContinuation { continuation = $0 } }
        let allowed = await maySend()
        permissions.append(allowed)
        return allowed ? .sent : .notSent("Recording or settings changed.")
    }
}

@MainActor private final class TeamsCoordinatorHarness {
    let sender = ControlledTeamsAnnouncer()
    var settings = LibrarySettings()
    var teamsActive = false
    var loads = 0
    let target = TeamsMeetingTarget(joinURL: "https://teams.microsoft.com/meet/synthetic", start: Date(), end: Date().addingTimeInterval(3600), calendarID: "calendar")
    lazy var coordinator = TeamsAnnouncementCoordinator(announcer: sender, loadSettings: { [unowned self] in
        loads += 1; return settings
    }, teamsActive: { [unowned self] in teamsActive }, onUpdate: { _ in })
    init(enabled: Bool = true) {
        settings.teamsAnnouncement.enabled = enabled
        settings.teamsAnnouncement.accountID = "synthetic-account"
        settings.selectedCalendarIDs = ["calendar"]
        settings.teamsAnnouncement.message = "My custom recording notice."
    }
}
@MainActor private func waitForTeamsState(_ predicate: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw JottieError.unavailable("Teams test did not reach the expected state.") }
        try await Task.sleep(for: .milliseconds(1))
    }
}

@Test @MainActor func teamsCoordinatorOptOutDoesNotAnnounce() async throws {
    let h = TeamsCoordinatorHarness(enabled: false)
    h.teamsActive = true
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.loads == 1 }
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(h.coordinator.presentation == nil)
    #expect(await h.sender.calls == 0)
    h.coordinator.update(isRecording: false, isPaused: false)
}

@Test @MainActor func teamsCoordinatorWaitsForActualRecordingAndTeamsActivityAndHonoursPause() async throws {
    let h = TeamsCoordinatorHarness()
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(await h.sender.calls == 0)
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation?.status == .waiting }
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(await h.sender.calls == 0)
    h.teamsActive = true
    h.coordinator.update(isRecording: true, isPaused: true)
    #expect(await h.sender.calls == 0)
    h.coordinator.update(isRecording: true, isPaused: false)
    try await waitForTeamsState { h.coordinator.presentation?.status == .sent }
    #expect(h.coordinator.presentation?.message == "My custom recording notice.")
    for _ in 0..<4 { h.coordinator.update(isRecording: true, isPaused: false) }
    #expect(await h.sender.calls == 1)
    h.coordinator.update(isRecording: false, isPaused: false)
    #expect(h.coordinator.presentation?.status == .sent)
}

@Test @MainActor func teamsCoordinatorMissingInvitationOffersCustomMessageWithoutSending() async throws {
    let h = TeamsCoordinatorHarness()
    h.teamsActive = true
    h.coordinator.begin(target: nil)
    try await waitForTeamsState { h.coordinator.presentation != nil }
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(h.coordinator.presentation?.status.canCopy == true)
    #expect(h.coordinator.presentation?.message == h.settings.teamsAnnouncement.message)
    #expect(await h.sender.calls == 0)
    h.coordinator.update(isRecording: false, isPaused: false)
}

@Test(arguments: ["disable", "message", "tenant", "calendars", "pause", "activity"])
@MainActor func teamsCoordinatorRechecksConsentAndCaptureBeforePost(change: String) async throws {
    let h = TeamsCoordinatorHarness()
    h.teamsActive = true
    await h.sender.suspend()
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation?.status == .waiting }
    h.coordinator.update(isRecording: true, isPaused: false)
    try await waitForTeamsState { await h.sender.calls == 1 }
    switch change {
    case "disable": h.settings.teamsAnnouncement.enabled = false
    case "message": h.settings.teamsAnnouncement.message = "A revised notice"
    case "tenant": h.settings.microsoftTenantID = "another-tenant"
    case "calendars": h.settings.selectedCalendarIDs = ["another-calendar"]
    case "pause": h.coordinator.update(isRecording: true, isPaused: true)
    default: h.teamsActive = false
    }
    await h.sender.resume()
    try await waitForTeamsState { h.coordinator.presentation?.status != .sending }
    #expect(await h.sender.permissions == [false])
    #expect(h.coordinator.presentation?.status.canCopy == true)
    h.coordinator.update(isRecording: false, isPaused: false)
}

@Test @MainActor func teamsCoordinatorStopCancelsOldAttemptAndCannotOverwriteNextRecording() async throws {
    let h = TeamsCoordinatorHarness()
    h.teamsActive = true
    await h.sender.suspend()
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation?.status == .waiting }
    h.coordinator.update(isRecording: true, isPaused: false)
    try await waitForTeamsState { await h.sender.calls == 1 }
    h.coordinator.update(isRecording: false, isPaused: false)
    #expect(h.coordinator.presentation?.status == .uncertain)
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation?.status == .waiting }
    await h.sender.resume()
    try await waitForTeamsState { await h.sender.permissions == [false] }
    #expect(h.coordinator.presentation?.status == .waiting)
    h.coordinator.update(isRecording: false, isPaused: false)
}

@Test @MainActor func teamsNoticeScopesDoNotBroadenFilePublicationPermissions() {
    #expect(!MicrosoftAccount.publishingScopes.contains("ChatMessage.Send"))
    #expect(!MicrosoftAccount.teamsScopes.contains("Files.ReadWrite"))
    #expect(MicrosoftAccount.teamsScopes.contains("ChatMessage.Send"))
    #expect(!MicrosoftAccount.teamsScopes.contains("Chat.ReadWrite"))
}

@Test @MainActor func teamsCoordinatorManualCopyStopsAutomaticPostingForCurrentRecording() async throws {
    let h = TeamsCoordinatorHarness()
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation?.status == .waiting }
    h.coordinator.useManualNotice()
    h.teamsActive = true
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(await h.sender.calls == 0)
    #expect(h.coordinator.presentation?.message == h.settings.teamsAnnouncement.message)
    #expect(h.coordinator.presentation?.status.canCopy == true)
    h.coordinator.update(isRecording: false, isPaused: false)
}

@Test @MainActor func teamsCoordinatorRejectsAnInvitationFromADeselectedCalendar() async throws {
    let h = TeamsCoordinatorHarness()
    h.settings.selectedCalendarIDs = ["another-calendar"]
    h.teamsActive = true
    h.coordinator.begin(target: h.target)
    try await waitForTeamsState { h.coordinator.presentation != nil }
    h.coordinator.update(isRecording: true, isPaused: false)
    #expect(await h.sender.calls == 0)
    #expect(h.coordinator.presentation?.status.canCopy == true)
    h.coordinator.update(isRecording: false, isPaused: false)
}
