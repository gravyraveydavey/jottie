import AppKit
import EventKit
import JottieModels
import JottieLibrary
import JottieUI

/// Only the capture process can publish the short-lived recording heartbeat.
/// Browser-native-host processes reserve notices but cannot start recording.
@MainActor final class GoogleMeetNotices {
    private let root: URL
    private let bridge: GoogleMeetNoticeBridge
    private let loadSettings: @MainActor () async throws -> LibrarySettings
    private let calendarAccess: @MainActor () -> Bool
    private let onUpdate: @MainActor (GoogleMeetNoticePresentation?) -> Void
    private var snapshot: GoogleMeetRecordingSnapshot?
    private var generation = UUID()
    private var recording = false
    private var paused = false
    private var presentation: GoogleMeetNoticePresentation?
    init(root: URL, loadSettings: @escaping @MainActor () async throws -> LibrarySettings,
         calendarAccess: @escaping @MainActor () -> Bool = {
             let status = EKEventStore.authorizationStatus(for: .event)
             return status == .fullAccess || (status == .notDetermined && EventKitCalendars.grantedDuringProcess)
         },
         onUpdate: @escaping @MainActor (GoogleMeetNoticePresentation?) -> Void) throws {
        self.root = root; self.bridge = try GoogleMeetNoticeBridge(root: root)
        self.loadSettings = loadSettings; self.onUpdate = onUpdate; self.calendarAccess = calendarAccess
    }
    func begin(target: GoogleMeetTarget?) {
        clearSnapshot(); generation = UUID(); recording = true; paused = false; set(nil)
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            do {
                let settings = try await loadSettings()
                guard generation == current, recording else { return }
                guard settings.googleMeetAnnouncement.enabled else { return }
                guard let target, settings.selectedCalendarIDs.contains(target.calendarID) else {
                    set(.init(status: "No single Meet invitation from your selected calendars was matched. Copy the notice to the correct chat.", message: settings.googleMeetAnnouncement.message))
                    return
                }
                snapshot = .init(sessionID: current.uuidString, processID: ProcessInfo.processInfo.processIdentifier,
                                 updatedAt: Date(), paused: paused, target: target,
                                 announcement: settings.googleMeetAnnouncement, selectedCalendarIDs: settings.selectedCalendarIDs)
                set(.init(status: "waiting", message: settings.googleMeetAnnouncement.message))
                update(isRecording: recording, isPaused: paused)
            } catch {
                guard generation == current else { return }
                set(.init(status: "Announcement settings could not be loaded.", message: GoogleMeetAnnouncementSettings.defaultMessage))
            }
        }
    }
    func update(isRecording: Bool, isPaused: Bool) {
        recording = isRecording; paused = isPaused
        guard recording else {
            generation = UUID(); clearSnapshot()
            if let presentation, ["waiting", "sending"].contains(presentation.status) {
                set(.init(status: presentation.status == "sending" ? "uncertain" : "Recording ended before a notice was sent.", message: presentation.message))
            }
            return
        }
        guard var value = snapshot else { return }
        guard calendarAccess() else {
            clearSnapshot()
            set(.init(status: "Calendar access is unavailable. Copy the notice to the correct chat.", message: value.announcement.message))
            return
        }
        do {
            let latest = try Codec.decode(LibrarySettings.self, from: Data(contentsOf: root.appendingPathComponent("settings.json")))
            guard latest.googleMeetAnnouncement == value.announcement, latest.selectedCalendarIDs == value.selectedCalendarIDs else {
                clearSnapshot()
                set(latest.googleMeetAnnouncement.enabled ? .init(status: "Announcement settings changed. Copy the saved notice to the correct chat.", message: latest.googleMeetAnnouncement.message) : nil)
                return
            }
            value.updatedAt = Date(); value.paused = paused; snapshot = value
            try GoogleMeetNoticeBridge.write(value, root: root)
            set(.init(status: try bridge.status(for: value.target) ?? "waiting", message: value.announcement.message))
        } catch {
            clearSnapshot()
            set(.init(status: "Jottie could not save or check the recording notice. Check the chat before sending manually.", message: value.announcement.message))
        }
    }
    func useManualNotice() {
        guard let presentation, presentation.canCopy else { return }
        generation = UUID(); clearSnapshot()
        set(.init(status: "manual", message: presentation.message))
    }
    private func clearSnapshot() {
        if let snapshot { GoogleMeetNoticeBridge.removeSnapshot(sessionID: snapshot.sessionID, root: root) }
        snapshot = nil
    }
    private func set(_ value: GoogleMeetNoticePresentation?) {
        guard value != presentation else { return }
        presentation = value; onUpdate(value)
    }
}
