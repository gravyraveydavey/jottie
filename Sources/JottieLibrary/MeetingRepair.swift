import Foundation
import JottieModels

extension LibraryStore {
    /// Covers metadata as well as text, so a concurrent GUI edit cannot be overwritten.
    public static func meetingRevision(_ meeting: Meeting) throws -> String { Codec.hash(try Codec.encode(meeting)) }

    public func importTranscript(markdown: String, requestID: UUID, title: String, startedAt: Date, folderID: UUID? = nil, timestampOffsetSeconds: Int = 0) throws -> Meeting {
        let segments = try repairSegments(markdown, timestampOffsetSeconds: timestampOffsetSeconds)
        var value = Meeting(id: requestID, sourceID: "mcp:\(requestID)", title: title, startedAt: startedAt, segments: segments)
        value.folderID = folderID; value.manuallyFiled = folderID != nil
        let requestDigest = Codec.hash(try Codec.encode(value) + Data(markdown.utf8))
        return try locked {
            if let existing = try meetings().first(where: { $0.id == requestID || $0.sourceID == value.sourceID }) {
                guard existing.sourceMetadata?["mcpImportRequest"] == requestDigest else { throw JottieError.conflict("Request ID already belongs to a different import. Use a new requestID.") }
                return existing
            }
            let trashedIDs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trash").path)
            guard !(try retiredSources()).contains(value.sourceID),
                  !trashedIDs.contains(where: { $0.hasPrefix(requestID.uuidString + "-") }) else {
                throw JottieError.conflict("This import is in Trash. Restore it in Jottie instead.")
            }
            value.sourceMetadata = ["mcpImportRequest": requestDigest, "cleanupNeedsSummary": "true"]
            try retainRepairSource(markdown, meetingID: value.id)
            try commit(value)
            return value
        }
    }

    public func replaceTranscript(meetingID: UUID, markdown: String, expectedRevision: String, title: String? = nil, startedAt: Date? = nil, timestampOffsetSeconds: Int = 0) throws -> Meeting {
        let segments = try repairSegments(markdown, timestampOffsetSeconds: timestampOffsetSeconds)
        return try locked {
            var value = try checkedRepairMeeting(meetingID, expectedRevision: expectedRevision)
            try retainRepairSnapshot(value)
            try retainRepairSource(markdown, meetingID: meetingID)
            if value.cleanupOriginalSegments == nil { value.cleanupOriginalSegments = value.segments }
            value.segments = segments; value.transcriptRevision = Codec.hash(try Codec.encode(segments))
            // Segment identifiers and voice timings from the combined capture no longer describe this document.
            value.transcriptSourceSegmentIDs = nil; value.activeCleanup = nil; value.cleanupDraft = nil
            value.speakerAttributions = nil; value.voiceSuggestions = nil; value.speakerNames = [:]; value.speakerRoles = nil
            value.preparation = nil; value.identityResolution = nil
            value.analysis = nil; value.importedSummary = nil
            if let title { value.title = title; value.dismissedCalendarTitle = nil }
            if let startedAt { value.startedAt = startedAt }
            value.sourceMetadata = value.sourceMetadata ?? [:]
            value.sourceMetadata?["cleanupNeedsSummary"] = "true"
            value.sourceMetadata?["transcriptManuallyEdited"] = "true"
            value.sourceMetadata?["mcpTranscriptReplaced"] = "true"
            value.sourceMetadata?["automaticCleanupSuppressed"] = "true"
            try commit(value)
            return value
        }
    }

    public func assignCalendarEvent(_ context: CalendarEventContext?, meetingID: UUID, expectedRevision: String, alignTitleAndStart: Bool) throws -> Meeting {
        try locked {
            var value = try checkedRepairMeeting(meetingID, expectedRevision: expectedRevision)
            if let context {
                guard try settings().selectedCalendarIDs.contains(context.calendarID) else { throw JottieError.conflict("Calendar selection changed. List invitations again.") }
            }
            try retainRepairSnapshot(value)
            if context == nil, let previous = value.calendarContext {
                value.dismissedCalendarTitle = previous.title
                if value.title == previous.title { value.title = "Recording · " + value.startedAt.formatted(date: .abbreviated, time: .shortened) }
            }
            value.calendarContext = context; value.calendarContextManuallySet = true
            value.participants = context?.invitees ?? []; value.participantContext = nil
            if alignTitleAndStart, let context {
                value.title = context.title; value.startedAt = context.start; value.dismissedCalendarTitle = nil
            }
            try commit(value)
            return value
        }
    }

    private func checkedRepairMeeting(_ id: UUID, expectedRevision: String) throws -> Meeting {
        let value = try meeting(id)
        guard try Self.meetingRevision(value) == expectedRevision else { throw JottieError.conflict("Meeting changed. Read get_meeting again before editing.") }
        return value
    }
    private func retainRepairSnapshot(_ value: Meeting) throws {
        let history = meetingDirectory(value.id).appendingPathComponent("MeetingHistory")
        try Self.directory(history)
        try write(value, history.appendingPathComponent(try Self.meetingRevision(value) + ".json"))
    }
    private func retainRepairSource(_ text: String, meetingID: UUID) throws {
        let history = meetingDirectory(meetingID).appendingPathComponent("SourceTextHistory")
        try Self.directory(history)
        try Data(text.utf8).write(to: history.appendingPathComponent(Codec.hash(text) + ".txt"), options: .atomic)
    }
    private func repairSegments(_ text: String, timestampOffsetSeconds: Int) throws -> [Segment] {
        guard (-604800...604800).contains(timestampOffsetSeconds) else { throw JottieError.invalid("Timestamp offset exceeds seven days.") }
        var result = try parseRepairSegments(text)
        if timestampOffsetSeconds != 0 {
            guard result.allSatisfy({ $0.startMS + timestampOffsetSeconds * 1000 >= 0 && $0.endMS + timestampOffsetSeconds * 1000 >= 0 }) else {
                throw JottieError.invalid("Timestamp offset would create negative timestamps.")
            }
            for index in result.indices { result[index].startMS += timestampOffsetSeconds * 1000; result[index].endMS += timestampOffsetSeconds * 1000 }
        }
        return result
    }
    private func parseRepairSegments(_ text: String) throws -> [Segment] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 1_000_000 else {
            throw JottieError.invalid("Provide a nonempty transcript of at most 1 MB.")
        }
        if let parsed = DocumentSpeakerTurns.parse(text) { return parsed.segments }
        // Jottie's Markdown exports use [minutes:seconds] Speaker: text, with optional continuation lines.
        let body = text.components(separatedBy: "\n## Transcript\n").last ?? text
        let pattern = try NSRegularExpression(pattern: #"^\[(\d{1,6}):([0-5]\d)\]\s+([^:\n]{1,200}):\s?(.*)$"#)
        var segments: [Segment] = []
        var preamble: [String] = []
        for line in body.components(separatedBy: .newlines) {
            if let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                func part(_ n: Int) -> String { String(line[Range(match.range(at: n), in: line)!]) }
                let time = (Int(part(1))! * 60 + Int(part(2))!) * 1000
                segments.append(Segment(id: "mcp-\(Codec.hash(text).prefix(12))-\(segments.count + 1)", speaker: part(3), startMS: time, endMS: time, text: part(4)))
            } else if !segments.isEmpty {
                segments[segments.count - 1].text += "\n" + line
            } else { preamble.append(line) }
        }
        if segments.isEmpty { return [Segment(id: "mcp-\(Codec.hash(text).prefix(12))-1", speaker: "unknown", text: text)] }
        // Do not silently discard prose before the first timestamp.
        let introduction = preamble.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !introduction.isEmpty { segments.insert(Segment(id: "mcp-\(Codec.hash(text).prefix(12))-intro", speaker: "unknown", text: introduction), at: 0) }
        for index in segments.indices { segments[index].text = segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return segments
    }
}
