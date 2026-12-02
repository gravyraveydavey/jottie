import AppKit
import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge
@testable import JottieUI

/// Opt-in interactive fixture. Uses invented meetings and a local directory only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["JOTTIE_EDITING_QA"] == "1"))
@MainActor func interactiveTranscriptEditingFixture() async throws {
    let app = NSApplication.shared
    let packagedApp = ProcessInfo.processInfo.environment["JOTTIE_EDITING_QA_APP"].map { URL(fileURLWithPath: $0) }
    if packagedApp == nil { app.setActivationPolicy(.regular) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("jottie-editing-ui-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    let stress = ProcessInfo.processInfo.environment["JOTTIE_EDITING_QA_STRESS"] == "1"
    var segments = [
        Segment(id: "a", speaker: "them 1", startMS: 1000, endMS: 3000, text: "The lunch is ready for review."),
        Segment(id: "b", speaker: "them 1", startMS: 4000, endMS: 6000, text: "Please send feedback by Friday.")
    ]
    if stress {
        segments += (2..<2000).map { Segment(id: "stress-\($0)", speaker: "them 2", startMS: $0 * 2000,
            endMS: ($0 + 1) * 2000, text: "An invented discussion passage about the project and its next review.") }
    }
    var meeting = Meeting(sourceID: "synthetic-ui-editor", title: "Synthetic transcript editing check", segments: segments,
        participants: ["Alex Example <alex@example.test>", "Guest Visitor <guest@example.test>"])
    meeting.calendarContext = CalendarEventContext(id: "event", calendarID: "calendar", calendarTitle: "Synthetic calendar",
        title: "Planning", start: Date(), end: Date(), invitees: meeting.participants)
    var capturedSetup = RecordingContext(); capturedSetup.microphoneUsage = .shared
    meeting.recordingContext = capturedSetup
    meeting.preparation = PreparationState(sourceRevision: meeting.transcriptRevision, meeting: meeting,
        unresolved: Dictionary(uniqueKeysWithValues: meeting.segments.map { ($0.id, "no_supported_identity") }))
    try await store.save(meeting)
    var settings = LibrarySettings(); settings.bambooEnabled = true; settings.bambooCompany = "synthetic"
    try await store.saveSettings(settings)
    let directory = try PeopleDirectory(root: root)
    var people = [DirectoryPerson(id: "alex", name: "Alex Example", workEmail: "alex@example.test", jobTitle: "Writer"),
        DirectoryPerson(id: "fi", name: "Fiona Gray", workEmail: "fi@example.test", jobTitle: "Designer", aliases: ["Fifi"])]
    if stress { people += (2..<244).map { DirectoryPerson(id: "stress-\($0)", name: "Invented Colleague \($0)",
        workEmail: "person\($0)@example.test", jobTitle: "Synthetic role") } }
    try await directory.replace(people, company: "synthetic")
    try await directory.setAliases(["Fifi"], employeeID: "fi", company: "synthetic")
    let model = LibraryViewModel(store: store, coordinator: try KnowledgeCoordinator(store: store),
        account: MicrosoftAccount(), publisher: try GraphPublisher(tokens: MicrosoftAccount(), root: root))
    await model.reload(); model.selection = [meeting.id]
    var window: LibraryWindow?
    var packagedProcess: Process?
    if let packagedApp {
        guard packagedApp.lastPathComponent == "Jottie.app",
              FileManager.default.fileExists(atPath: packagedApp.appendingPathComponent("Contents/MacOS/Jottie").path) else {
            throw JottieError.invalid("Choose an existing packaged Jottie.app for isolated UI verification.")
        }
        let process = Process()
        process.executableURL = packagedApp.appendingPathComponent("Contents/MacOS/Jottie")
        process.arguments = ["library", "--library", root.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); packagedProcess = process
    } else {
        let manager = LibraryWindow(model: model); window = manager
        manager.show(); app.activate(ignoringOtherApps: true)
    }
    defer {
        window?.closePreview()
        if let packagedProcess, packagedProcess.isRunning { packagedProcess.terminate() }
    }
    // Pump AppKit events between suspension points so Swift Testing can also
    // dispatch the SwiftUI .task loads and asynchronous Save actions.
    if packagedApp == nil { app.finishLaunching() }
    for tick in 0..<(240 * 60) {
        while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
            app.sendEvent(event)
        }
        app.updateWindows()
        try await Task.sleep(for: .milliseconds(16))
        guard tick.isMultiple(of: 60) else { continue }
        let saved = try await store.meeting(meeting.id)
        if saved.segments[0].text == "The launch is ready for review.", saved.speakerAttributions?["a"]?.employeeID == "fi" {
            #expect(saved.speakerName(for: saved.segments[1]) == "Fiona Gray")
            #expect(saved.originalTranscript == meeting.segments)
            return
        }
    }
    Issue.record("Interactive editor check did not save the expected synthetic corrections.")
}
