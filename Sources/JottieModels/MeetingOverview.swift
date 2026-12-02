import Foundation

/// A disposable browse projection. Deliberately cannot be saved as a Meeting.
public struct MeetingOverview: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var displayTitle: String
    public var startedAt: Date
    public var folderID: UUID?
    public var starred: Bool
    public var excerpt: String
    public var tags: [String]
    public var durationMilliseconds: Int
    public var transcriptRevision: String
    public var analysisID: String?
    public var promptRevision: String?
    public var hasImportedSummary: Bool
    public var backgroundCleanupPending: Bool
    public var cleanupNeedsSummary: Bool
    public var voiceInputRevision: String
    public var summaryNeedsIdentityRefresh: Bool
    public var processingRevision: String

    public init(_ meeting: Meeting) {
        id = meeting.id; displayTitle = meeting.displayTitle; startedAt = meeting.startedAt
        folderID = meeting.folderID; starred = meeting.starred == true
        // A preview never requires formatting the entire transcript.
        excerpt = String((meeting.analysis?.analysis.summary ?? meeting.importedSummary
            ?? meeting.segments.prefix(4).map(\.text).joined(separator: " ")).prefix(320))
        tags = meeting.analysis?.analysis.tags ?? []
        durationMilliseconds = meeting.segments.map(\.endMS).max() ?? 0
        transcriptRevision = meeting.transcriptRevision; analysisID = meeting.analysis?.id
        promptRevision = meeting.analysis?.promptRevision
        hasImportedSummary = meeting.importedSummary != nil
        backgroundCleanupPending = meeting.sourceMetadata?["backgroundCleanupRevision"] == meeting.transcriptRevision && meeting.cleanupDraft == nil && meeting.activeCleanup == nil
        cleanupNeedsSummary = meeting.sourceMetadata?["cleanupNeedsSummary"] == "true"
        let nonVoice = (meeting.speakerAttributions ?? [:]).filter { $0.value.method != "voice" }
        voiceInputRevision = Codec.hash(meeting.transcriptRevision + ((try? String(decoding: Codec.encode(meeting.speakerNames), as: UTF8.self)) ?? "")
            + ((try? String(decoding: Codec.encode(nonVoice), as: UTF8.self)) ?? ""))
        summaryNeedsIdentityRefresh = meeting.summaryNeedsIdentityRefresh
        processingRevision = meeting.isPrepared ? (meeting.preparation?.sourceRevision ?? meeting.transcriptRevision) : meeting.transcriptRevision
    }

    public var durationLabel: String? {
        guard durationMilliseconds > 0 else { return nil }
        return "\(max(1, Int(ceil(Double(durationMilliseconds) / 60000)))) min"
    }
}

public struct OverviewHit: Sendable, Equatable, Identifiable {
    public var id: UUID { meeting.id }
    public var meeting: MeetingOverview
    public var snippet: String
    public init(meeting: MeetingOverview, snippet: String) { self.meeting = meeting; self.snippet = snippet }
}

public struct SearchCursor: Sendable {
    public var startedAt: Date
    public var id: UUID
    public init(startedAt: Date, id: UUID) { self.startedAt = startedAt; self.id = id }
}
