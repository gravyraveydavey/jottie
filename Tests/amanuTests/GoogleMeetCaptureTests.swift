import Foundation
import Testing
import JottieModels
import JottieLibrary
@testable import amanu

@MainActor private final class GoogleCalendarAccessFixture { var granted = true }

@Test @MainActor func googleMeetCaptureLifetimeWithdrawsAuthorizationOnPauseStopCopyAndRevocation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-google-capture-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings(); settings.selectedCalendarIDs = ["google"]
    settings.googleMeetAnnouncement.enabled = true
    try await store.saveSettings(settings)
    let target = GoogleMeetTarget(joinURL: "https://meet.google.com/abc-defg-hij", start: Date(), end: Date().addingTimeInterval(3600), calendarID: "google")
    let bridge = try GoogleMeetNoticeBridge(root: root)
    let access = GoogleCalendarAccessFixture()
    let coordinator = try GoogleMeetNotices(root: root, loadSettings: { try await store.settings() }, calendarAccess: { access.granted }, onUpdate: { _ in })
    let snapshot = root.appendingPathComponent(GoogleMeetNoticeBridge.snapshotFilename)
    func begin() async throws {
        coordinator.begin(target: target)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: snapshot.path) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Recording heartbeat did not appear")
    }
    func status() throws -> String { try bridge.handle(.init(operation: "peek", url: target.joinURL)).status }
    try await begin(); #expect(try status() == "ready")
    coordinator.update(isRecording: true, isPaused: true); #expect(try status() == "inactive")
    coordinator.update(isRecording: true, isPaused: false); #expect(try status() == "ready")
    coordinator.useManualNotice(); #expect(try status() == "inactive")
    coordinator.update(isRecording: true, isPaused: false); #expect(try status() == "inactive")
    try await begin(); #expect(try status() == "ready")
    access.granted = false; coordinator.update(isRecording: true, isPaused: false); #expect(try status() == "inactive")
    access.granted = true; try await begin(); #expect(try status() == "ready")
    coordinator.update(isRecording: false, isPaused: false); #expect(try status() == "inactive")
    // A start whose settings load completes after stop cannot publish a heartbeat.
    let delayed = try GoogleMeetNotices(root: root, loadSettings: {
        try await Task.sleep(for: .milliseconds(20)); return try await store.settings()
    }, calendarAccess: { true }, onUpdate: { _ in })
    delayed.begin(target: target); delayed.update(isRecording: false, isPaused: false)
    try await Task.sleep(for: .milliseconds(50)); #expect(try status() == "inactive")
}

@Test @MainActor func googleMeetCalendarCarriesNotesLinkAndRejectsOverlappingInvitations() {
    let start = Date(), url = "https://meet.google.com/abc-defg-hij"
    var meeting = CalendarWatcher.Meeting(id: "google-invitation", title: "Synthetic Google meeting", start: start,
        end: start.addingTimeInterval(3600), attendees: [], link: nil, looksLikeCall: true)
    meeting.googleMeetJoinURL = GoogleMeetTarget.uniqueJoinURL(in: ["Join with Google Meet: \(url)?authuser=0"])
    #expect(meeting.googleMeetTarget?.joinURL == url)
    #expect(meeting.teamsTarget == nil)
    var second = meeting; second.googleMeetJoinURL = "https://meet.google.com/xyz-aaaa-bbb"
    #expect(CalendarWatcher.bestMatch(in: [meeting, second], for: start)?.googleMeetTarget == nil)
    #expect(CalendarWatcher.bestMatch(in: [meeting], for: start)?.googleMeetTarget?.joinURL == url)
    meeting.googleMeetJoinURL = GoogleMeetTarget.uniqueJoinURL(in: [url, "https://meet.google.com/xyz-aaaa-bbb"])
    #expect(meeting.googleMeetTarget == nil)
}

@Test func googleMeetNativeFramesHandleUnicodeAndRejectTruncatedAndOversizedData() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-google-frame-\(UUID())")
    defer { try? FileManager.default.removeItem(at: path) }
    let payload = Data("{\"message\":\"👋 Two lines\\n🥨\"}".utf8)
    FileManager.default.createFile(atPath: path.path, contents: nil)
    let output = try FileHandle(forWritingTo: path)
    try NativeMessageFrame.write(payload, to: output); try output.close()
    let input = try FileHandle(forReadingFrom: path)
    #expect(try NativeMessageFrame.read(from: input) == payload)
    #expect(try NativeMessageFrame.read(from: input) == nil); try input.close()
    var oversized = UInt32(NativeMessageFrame.limit + 1)
    for data in [Data([1, 2]), Data([5, 0, 0, 0, 1]), withUnsafeBytes(of: &oversized, { Data($0) })] {
        try data.write(to: path)
        let file = try FileHandle(forReadingFrom: path)
        #expect(throws: JottieError.self) { try NativeMessageFrame.read(from: file) }
        try file.close()
    }
}
