import AppKit
import SwiftUI
import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge
@testable import JottieUI

/// Synthetic, opt-in visual QA; no Microsoft connection or real meeting data.
@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_RENDER_TEAMS"] == "1"))
@MainActor func renderTeamsAnnouncementSettings() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-teams-ui-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    _ = NSApplication.shared
    let account = MicrosoftAccount()
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store), account: account,
                                 publisher: try GraphPublisher(tokens: account, root: root))
    await model.reload()
    model.appearance = "light"
    model.settingsTab = "Integrations"; model.integrationSettingsSection = "Microsoft"
    model.settings.teamsAnnouncement.enabled = true
    model.settings.teamsAnnouncement.message = "👋 Jottie: This meeting is being recorded for transcription.\nPlease let me know if you have any questions."
    let controller = NSHostingController(rootView: LibrarySettingsView(model: model))
    let window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: 980, height: 1500))
    defer { window.close() }
    window.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(300))
    let view = controller.view
    view.layoutSubtreeIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/qa")
    try LibraryStore.directory(output)
    try png.write(to: output.appendingPathComponent("teams-announcement-settings.png"))
    #expect(png.count > 20_000)
}
