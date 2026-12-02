import Foundation
import JottieUI

/// Read only session metadata, never whole transcripts on the UI thread.
enum CaptureQueueSnapshot {
    static func sessions(in root: URL) -> [URL] {
        SessionInventory.sessionFolders(in: root).filter { dir in
            (!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path)
                || TranscriptVersions.isRequested(dir))
                && !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".recording.json").path)
                && SessionState.value(dir, SessionState.Key.transcriptionRemoved) as? Bool != true
        }
    }
    static func remove(_ id: String, in root: URL) throws {
        let requested = URL(fileURLWithPath: id).standardizedFileURL.resolvingSymlinksInPath()
        guard let dir = sessions(in: root).first(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == requested }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try SessionClaim.acquire(dir, stage: .transcribe)
        defer { SessionClaim.release(dir) }
        try SessionState.amend(dir, with: [SessionState.Key.transcriptionRemoved: true])
    }
    static func retryableSessions(in root: URL) -> [URL] {
        sessions(in: root).filter { !SessionClaim.isHeld($0) && PostProcessor.obstacleToTranscribing($0) == nil }
    }
    static func items(in root: URL) -> [CaptureQueueItem] {
        sessions(in: root).compactMap { dir in
            guard let meta = SessionState.read(dir) else { return nil }
            let failed = meta[SessionState.Key.transcriptionFailed] as? String
            let state = SessionClaim.isHeld(dir) ? "Processing" : failed != nil ? "Failed"
                : !Config.transcriptionEnabled() ? "Disabled"
                : meta[SessionState.Key.transcriptionDeferred] as? Bool == true ? "Deferred" : "Queued"
            let phase = state == "Processing" ? ["model": "Preparing the local model", "echo": "Removing acoustic echo",
                "speech": "Transcribing audio locally", "speakers": "Separating speakers and collecting local voice evidence",
                "saving": "Saving transcript and speaker evidence"][meta[SessionState.Key.transcriptionPhase] as? String ?? ""] : nil
            return CaptureQueueItem(id: dir.path, title: meta["title"] as? String ?? dir.lastPathComponent,
                state: state, detail: phase ?? failed ?? (state == "Deferred" ? "Audio retained. Check recording settings and transcribe.log, then retry."
                    : state == "Disabled" ? "Enable transcription under Settings → Recording to process this file."
                    : "Local transcription and speaker separation; audio is retained until the transcript is saved."))
        }
    }
}
