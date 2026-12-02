import Foundation
import Testing
@testable import amanu

@Suite(.serialized) struct CaptureQueueSnapshotTests {
    @Test(.freshHome) func queueIncludesPendingAndFailedButNotCompletedOrActiveRecordings() throws {
        let root = Home.current.url.appendingPathComponent("Capture")
        func session(_ name: String, extra: [String: Any] = [:]) throws -> URL {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fields = ["title": name, "files": ["source": "source.m4a"]] as [String: Any]
            try JSONSerialization.data(withJSONObject: fields.merging(extra) { _, value in value }).write(to: dir.appendingPathComponent("meta.json"))
            return dir
        }
        _ = try session("pending")
        _ = try session("failed", extra: ["transcription_failed": "Synthetic decode failure"])
        let done = try session("done")
        try Data("{}".utf8).write(to: done.appendingPathComponent("transcript.json"))
        let active = try session("active")
        try Data("{}".utf8).write(to: active.appendingPathComponent(".recording.json"))
        let items = CaptureQueueSnapshot.items(in: root)
        #expect(items.map(\.title) == ["failed", "pending"])
        #expect(items.first?.state == "Failed")
        #expect(items.first?.detail == "Synthetic decode failure")
        #expect(CaptureQueueSnapshot.retryableSessions(in: root).isEmpty) // no audio: cannot retry
    }

    @Test(.freshHome) func removedTranscriptionKeepsAudioAndIsNotRediscovered() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-11-01 10-00")
        let before = try SessionMeta.read(from: dir)
        let files = before.tracks.map { dir.appendingPathComponent($0.file) }
        let audio = try files.map { try Data(contentsOf: $0) }
        try CaptureQueueSnapshot.remove(dir.path, in: recordings.root)
        #expect(CaptureQueueSnapshot.items(in: recordings.root).isEmpty)
        #expect(TranscriptionCoordinator.pendingSessions(in: recordings.root).isEmpty)
        let engine = FakeEngine("parakeet")
        let coordinator = TranscriptionCoordinator(engine: engine, onStop: { nil })
        await coordinator.enqueue(dir)
        await coordinator.resumePending(root: recordings.root)
        await coordinator.waitUntilIdle()
        #expect(engine.counts.heard.isEmpty)
        #expect(try files.map { try Data(contentsOf: $0) } == audio)
        #expect(SessionState.value(dir, SessionState.Key.transcriptionFailed) == nil)
        #expect(PostProcessor.markForRetranscription(dir))
        #expect(CaptureQueueSnapshot.items(in: recordings.root).count == 1)
    }

    @Test(.freshHome) func activeTranscriptionCannotBeRemoved() throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-11-01 11-00")
        try SessionClaim.acquire(dir, stage: .transcribe)
        defer { SessionClaim.release(dir) }
        SessionState.update(dir, with: [SessionState.Key.transcriptionPhase: "echo"])
        #expect(CaptureQueueSnapshot.items(in: recordings.root).first?.detail == "Removing acoustic echo")
        #expect(throws: SessionClaim.Busy.self) { try CaptureQueueSnapshot.remove(dir.path, in: recordings.root) }
        #expect(SessionState.value(dir, SessionState.Key.transcriptionRemoved) == nil)
    }
}
