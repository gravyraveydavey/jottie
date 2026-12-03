import Foundation
import Testing
import JottieModels
import JottieLibrary
@testable import JottieUI

private let googleTime = Date(timeIntervalSince1970: 1_796_200_000)
private let googleURL = "https://meet.google.com/abc-defg-hij"
private func googleTarget(_ time: Date = googleTime) -> GoogleMeetTarget {
    .init(joinURL: googleURL, start: time, end: time.addingTimeInterval(3600), calendarID: "google-calendar")
}
private func googleFixture() async throws -> (URL, LibraryStore, GoogleMeetNoticeBridge, GoogleMeetRecordingSnapshot) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-google-\(UUID())")
    let store = try LibraryStore(root: root)
    var settings = LibrarySettings()
    settings.selectedCalendarIDs = ["google-calendar"]
    settings.googleMeetAnnouncement.enabled = true
    settings.googleMeetAnnouncement.message = "👋 Local transcription\n<plain text> & emoji 🥨"
    try await store.saveSettings(settings)
    let snapshot = GoogleMeetRecordingSnapshot(sessionID: UUID().uuidString, processID: ProcessInfo.processInfo.processIdentifier,
        updatedAt: googleTime, paused: false, target: googleTarget(), announcement: settings.googleMeetAnnouncement,
        selectedCalendarIDs: settings.selectedCalendarIDs)
    try GoogleMeetNoticeBridge.write(snapshot, root: root)
    return (root, store, try GoogleMeetNoticeBridge(root: root, now: { googleTime }), snapshot)
}

@Test func googleMeetSettingsMigrateIndependentlyOfMicrosoftAndValidate() async throws {
    var old = LibrarySettings()
    old.microsoftClientID = "existing-client"; old.microsoftTenantID = "existing-tenant"
    old.teamsAnnouncement.enabled = true; old.teamsAnnouncement.accountID = "existing-account"
    var json = try #require(JSONSerialization.jsonObject(with: Codec.encode(old)) as? [String: Any])
    json.removeValue(forKey: "googleMeetAnnouncement")
    let decoded = try Codec.decode(LibrarySettings.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(!decoded.googleMeetAnnouncement.enabled)
    #expect(decoded.teamsAnnouncement == old.teamsAnnouncement)
    #expect(decoded.microsoftClientID == old.microsoftClientID && decoded.microsoftTenantID == old.microsoftTenantID)
    let (root, store, _, _) = try await googleFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    var settings = try await store.settings()
    settings.googleMeetAnnouncement.message = " \n "
    await #expect(throws: JottieError.self) { try await store.saveSettings(settings) }
    settings.googleMeetAnnouncement.message = String(repeating: "x", count: 2001)
    await #expect(throws: JottieError.self) { try await store.saveSettings(settings) }
    settings.googleMeetAnnouncement.message = "Saved Unicode 👋\nTwo lines"
    try await store.saveSettings(settings)
    #expect(try await LibraryStore(root: root).settings().googleMeetAnnouncement == settings.googleMeetAnnouncement)
}

@Test func googleMeetLinksNormalizeAndRejectAmbiguousOrUntrustedURLs() {
    #expect(GoogleMeetTarget.validatedJoinURL(googleURL + "?authuser=2&pli=1") == googleURL)
    #expect(GoogleMeetTarget.uniqueJoinURL(in: [googleURL, "Join: (\(googleURL)?authuser=0). "]) == googleURL)
    #expect(GoogleMeetTarget.uniqueJoinURL(in: [googleURL, "https://meet.google.com/xyz-aaaa-bbb"]) == nil)
    for url in ["http://meet.google.com/abc-defg-hij", googleURL + "/extra", googleURL + "#fragment", "https://meet.google.com.evil/abc-defg-hij", "https://evil@meet.google.com/abc-defg-hij", "https://meet.google.com:443/abc-defg-hij", "https://meet.google.com/new", "https://meet.google.com/lookup/nickname"] {
        #expect(GoogleMeetTarget.validatedJoinURL(url) == nil)
    }
    #expect(!googleTarget().isCurrent(at: googleTime.addingTimeInterval(3601)))
    #expect(!googleTarget().isCurrent(at: googleTime.addingTimeInterval(-121)))
}

@Test func googleMeetNoticeReservesOnceAndPersistsAcrossRestartAndIndexRebuild() async throws {
    let (root, store, bridge, snapshot) = try await googleFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = try bridge.handle(.init(operation: "peek", url: googleURL + "?authuser=1"))
    #expect(ready.status == "ready" && ready.message == snapshot.announcement.message)
    #expect(try bridge.status(for: snapshot.target) == nil) // Peek cannot reserve a write.
    let claim = try bridge.handle(.init(operation: "claim", url: googleURL, sessionID: snapshot.sessionID))
    #expect(claim.status == "reserved")
    let attempt = try #require(claim.attempt)
    #expect(try bridge.handle(.init(operation: "validate", url: googleURL, sessionID: snapshot.sessionID, attempt: attempt)).status == "send")
    #expect(try bridge.handle(.init(operation: "validate", url: googleURL, sessionID: snapshot.sessionID, attempt: UUID().uuidString)).status == "inactive")
    #expect(try bridge.handle(.init(operation: "complete", url: googleURL, sessionID: snapshot.sessionID, attempt: attempt, outcome: "sent")).status == "sent")
    try await store.rebuildIndex()
    let reopened = try GoogleMeetNoticeBridge(root: root, now: { googleTime })
    var next = snapshot; next.sessionID = UUID().uuidString
    try GoogleMeetNoticeBridge.write(next, root: root)
    #expect(try reopened.handle(.init(operation: "claim", url: googleURL, sessionID: next.sessionID)).status == "sent")
    let nextOccurrence = googleTime.addingTimeInterval(7 * 86400)
    next.target = googleTarget(nextOccurrence); next.updatedAt = nextOccurrence
    try GoogleMeetNoticeBridge.write(next, root: root)
    let recurring = try GoogleMeetNoticeBridge(root: root, now: { googleTime.addingTimeInterval(7 * 86400) })
    #expect(try recurring.handle(.init(operation: "claim", url: googleURL, sessionID: next.sessionID)).status == "reserved")
}

@Test func googleMeetNoticesRequireFreshRecordingSelectedCalendarAndUnchangedConsent() async throws {
    let (root, store, bridge, snapshot) = try await googleFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    var variants = [GoogleMeetRecordingSnapshot]()
    var changed = snapshot; changed.paused = true; variants.append(changed)
    changed = snapshot; changed.updatedAt = googleTime.addingTimeInterval(-4); variants.append(changed)
    changed = snapshot; changed.updatedAt = googleTime.addingTimeInterval(1); variants.append(changed)
    changed = snapshot; changed.processID = -1; variants.append(changed)
    changed = snapshot; changed.target.end = googleTime.addingTimeInterval(-1); variants.append(changed)
    changed = snapshot; changed.selectedCalendarIDs = []; variants.append(changed)
    changed = snapshot; changed.announcement.enabled = false; variants.append(changed)
    for value in variants {
        try GoogleMeetNoticeBridge.write(value, root: root)
        #expect(try bridge.handle(.init(operation: "peek", url: googleURL)).status == "inactive")
    }
    try GoogleMeetNoticeBridge.write(snapshot, root: root)
    #expect(try bridge.handle(.init(operation: "peek", url: "https://meet.google.com/xyz-aaaa-bbb")).status == "inactive")
    #expect(try bridge.handle(.init(operation: "claim", url: googleURL, sessionID: "old-session")).status == "inactive")
    let claim = try bridge.handle(.init(operation: "claim", url: googleURL, sessionID: snapshot.sessionID))
    var settings = try await store.settings(); settings.googleMeetAnnouncement.message = "Changed while preparing"
    try await store.saveSettings(settings)
    #expect(try bridge.handle(.init(operation: "validate", url: googleURL, sessionID: snapshot.sessionID, attempt: claim.attempt)).status == "inactive")
    settings.googleMeetAnnouncement = snapshot.announcement; try await store.saveSettings(settings)
    changed = snapshot; changed.paused = true; try GoogleMeetNoticeBridge.write(changed, root: root)
    #expect(try bridge.handle(.init(operation: "validate", url: googleURL, sessionID: snapshot.sessionID, attempt: claim.attempt)).status == "inactive")
    GoogleMeetNoticeBridge.removeSnapshot(sessionID: snapshot.sessionID, root: root)
    #expect(try bridge.handle(.init(operation: "validate", url: googleURL, sessionID: snapshot.sessionID, attempt: claim.attempt)).status == "inactive")
    try GoogleMeetNoticeBridge.write(snapshot, root: root)
    #expect(try bridge.handle(.init(operation: "claim", url: googleURL, sessionID: snapshot.sessionID)).status == "uncertain")
}

@Test func googleMeetConcurrentTabsReserveOnlyOneNotice() async throws {
    let (root, _, bridge, snapshot) = try await googleFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let second = try GoogleMeetNoticeBridge(root: root, now: { googleTime })
    let request = GoogleMeetBridgeRequest(operation: "claim", url: googleURL, sessionID: snapshot.sessionID)
    async let a = Task.detached { try bridge.handle(request).status }.value
    async let b = Task.detached { try second.handle(request).status }.value
    let results = try await [a, b]
    #expect(results.filter { $0 == "reserved" }.count == 1)
    #expect(results.filter { $0 == "uncertain" }.count == 1)
}

@Test func googleMeetCompanionSetupRegistersOnlyItsExtensionAndQuotesExecutable() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-google-setup-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let executable = home.appendingPathComponent("An app's folder/$(touch NEVER)/jottie")
    let folder = try GoogleMeetCompanionSetup.prepare(for: .brave, home: home, executable: executable)
    let extensionManifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as? [String: Any])
    #expect(extensionManifest["permissions"] as? [String] == ["nativeMessaging"])
    let scripts = try #require(extensionManifest["content_scripts"] as? [[String: Any]])
    #expect(scripts.first?["matches"] as? [String] == ["https://meet.google.com/*", "https://chat.google.com/*"])
    let icons = try #require(extensionManifest["icons"] as? [String: String])
    #expect(Set(icons.keys) == ["16", "32", "48", "128"])
    for filename in icons.values {
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(filename).path))
    }
    for (browser, directory, page) in [
        (GoogleMeetCompanionSetup.Browser.brave, "BraveSoftware/Brave-Browser", "brave://extensions"),
        (.chrome, "Google/Chrome", "chrome://extensions"),
        (.edge, "Microsoft Edge", "edge://extensions"),
    ] {
        let file = home.appendingPathComponent("Library/Application Support/\(directory)/NativeMessagingHosts/com.jottie.google_meet.json")
        if browser != .brave {
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let prepared = try GoogleMeetCompanionSetup.prepare(for: browser, home: home, executable: executable)
            #expect(prepared.path == folder.path)
        }
        #expect(browser.extensionsAddress == page)
        let host = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let origins = try #require(host["allowed_origins"] as? [String])
        #expect(origins.count == 1 && origins[0].range(of: #"^chrome-extension://[a-p]{32}/$"#, options: .regularExpression) != nil)
    }
    let launcher = home.appendingPathComponent("Library/Application Support/Jottie/google-meet-host")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let process = Process(), output = Pipe()
    process.executableURL = launcher; process.arguments = ["chrome-extension://synthetic/"]
    process.standardOutput = output
    try process.run(); process.waitUntilExit()
    let arguments = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    #expect(process.terminationStatus == 0)
    #expect(arguments == "google-meet-host\nchrome-extension://synthetic/\n")
    let refreshed = try GoogleMeetCompanionSetup.prepare(for: .brave, home: home, executable: executable)
    #expect(refreshed.path == folder.path)
}
