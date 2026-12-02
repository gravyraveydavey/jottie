import AppKit
import SwiftUI
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge
@testable import JottieUI

@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_RENDER_GOOGLE"] == "1"))
@MainActor func googleMeetRenderSettings() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-google-ui-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    _ = NSApplication.shared
    let account = MicrosoftAccount()
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store), account: account,
                                 publisher: try GraphPublisher(tokens: account, root: root))
    await model.reload()
    model.appearance = "light"
    model.settingsTab = "Integrations"; model.integrationSettingsSection = "Google"
    model.settings.googleMeetAnnouncement.enabled = true
    model.settings.googleMeetAnnouncement.message = "👋 Jottie: This meeting is being transcribed locally.\nPlease let me know if you have questions."
    let controller = NSHostingController(rootView: LibrarySettingsView(model: model))
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: 980, height: 1500))
    defer { window.close() }
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(300))
    let view = controller.view; view.layoutSubtreeIfNeeded()
    let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/qa")
    try LibraryStore.directory(output)
    func render(_ name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent(name + ".png"))
        #expect(png.count > 20_000)
    }
    try render("google-meet-settings")
    model.calendars = [
        .init(id: "work-exchange", title: "Calendar", account: .init(id: "exchange", title: "Work", kind: "Microsoft Exchange")),
        .init(id: "work-google", title: "Calendar", account: .init(id: "google", title: "Work", kind: "CalDAV / iCloud")),
    ]
    model.settings.selectedCalendarIDs = ["work-google"]
    model.integrationSettingsSection = "Calendars"
    try await Task.sleep(for: .milliseconds(300))
    try render("google-calendar-accounts")
}
