import Foundation
import JottieModels

extension LibraryStore {
    public func attachCaptureCalendar(_ context: CalendarEventContext, meetingID: UUID) throws -> Meeting {
        try locked {
            var value = try meeting(meetingID)
            guard value.canAutomaticallyEditCapture, value.calendarContext == nil, value.participants.isEmpty,
                  value.calendarContextManuallySet != true, try settings().selectedCalendarIDs.contains(context.calendarID) else { return value }
            value.calendarContext = context
            value.participants = context.invitees
            try commit(value)
            return value
        }
    }

    @discardableResult public func applyMicrophoneSetup(_ id: UUID) throws -> Meeting {
        try locked {
            let current = try meeting(id)
            let updated = PreparationIdentity.applyingMicrophoneSetup(to: current)
            if updated.speakerAttributions != current.speakerAttributions || updated.voiceSuggestions != current.voiceSuggestions { try commit(updated) }
            return updated
        }
    }

    /// Preparation is committed once, after identity inference has finished. A
    /// concurrent user correction invalidates the input instead of being overwritten.
    @discardableResult public func commitPreparation(_ id: UUID, resolution: IdentityResolution,
                                                     expectedInputRevision: String, replaceInferred: Bool = false,
                                                     reconstruction: ReconstructedTranscript? = nil) async throws -> Meeting {
        let current = try meeting(id)
        guard current.preparationInputRevision == expectedInputRevision else { throw JottieError.conflict("preparation_inputs_changed") }
        let updated = try await Task.detached(priority: .utility) {
            try Self.calculatePreparation(current, resolution: resolution, replaceInferred: replaceInferred, reconstruction: reconstruction)
        }.value
        try Task.checkCancellation()
        return try locked {
            var latest = try meeting(id)
            guard latest.preparationInputRevision == expectedInputRevision,
                  latest.speakerRevision == current.speakerRevision, latest.voiceSuggestions == current.voiceSuggestions,
                  latest.analysis?.id == current.analysis?.id,
                  reconstruction == nil || latest.canAutomaticallyEditCapture else {
                throw JottieError.conflict("preparation_inputs_changed")
            }
            latest.segments = updated.segments; latest.transcriptRevision = updated.transcriptRevision
            latest.cleanupOriginalSegments = updated.cleanupOriginalSegments
            latest.transcriptSourceSegmentIDs = updated.transcriptSourceSegmentIDs
            latest.speakerAttributions = updated.speakerAttributions
            latest.identityResolution = updated.identityResolution; latest.preparation = updated.preparation
            if updated.transcriptRevision != current.transcriptRevision {
                if latest.cleanupDraft != nil, latest.preparation?.warnings.contains("cleanup_preview_outdated") == false {
                    latest.preparation?.warnings.append("cleanup_preview_outdated")
                }
                latest.cleanupDraft = nil
            }
            try commit(latest)
            return latest
        }
    }
    private nonisolated static func calculatePreparation(_ current: Meeting, resolution: IdentityResolution,
                                                         replaceInferred: Bool, reconstruction: ReconstructedTranscript?) throws -> Meeting {
        var input = current
        if replaceInferred { input.speakerAttributions = input.speakerAttributions?.filter { $0.value.method != "identity" } }
        var updated = PreparationIdentity.applying(resolution, to: input)
        updated.identityResolution = resolution
        let allowCleanup = current.analysis == nil && current.activeCleanup == nil &&
            current.sourceMetadata?["cleanupNeedsSummary"] != "true" &&
            current.sourceMetadata?["transcriptManuallyEdited"] != "true" &&
            current.sourceMetadata?["automaticCleanupSuppressed"] != "true" &&
            current.sourceMetadata?["documentParserRevision"] == nil
        if let reconstruction {
            if reconstruction.segments != current.segments {
                updated.cleanupOriginalSegments = current.originalTranscript
                updated.segments = reconstruction.segments
                updated.transcriptRevision = Codec.hash(try Codec.encode(reconstruction.segments))
                updated.transcriptSourceSegmentIDs = reconstruction.sourceIDs
            }
            let liveIDs = Set(updated.segments.map(\.id))
            let preserved = (updated.speakerAttributions ?? [:]).filter { liveIDs.contains($0.key) || $0.value.method == "manual" }
            updated.speakerAttributions = preserved.merging(reconstruction.attributions) { _, edited in edited }
        } else if allowCleanup {
            var segments: [Segment] = [], sourceMap = current.transcriptSourceSegmentIDs ?? [:]
            let preferences = current.cleanupPreferences ?? TranscriptCleanupPreferences()
            var readable = updated
            let echoes = ConservativeTranscriptCleanup.exactMicrophoneEchoes(in: updated)
            readable.segments.removeAll { echoes.contains($0.id) }
            for group in TranscriptTurnAssembly.groups(in: readable, enabled: preferences.joinFragments, requireIdentity: true) {
                guard var anchor = group.first else { continue }
                let original = group.map(\.text).joined(separator: " ")
                let text = preferences.stripFillers ? TranscriptTurnAssembly.removingFillers(original) : original
                guard !text.isEmpty else { continue }
                anchor.text = text; anchor.endMS = group.map(\.endMS).max() ?? anchor.endMS
                if group.count > 1 {
                    sourceMap[anchor.id] = group.flatMap { sourceMap[$0.id] ?? [$0.id] }
                }
                segments.append(anchor)
            }
            // A transcript consisting entirely of fillers remains readable;
            // the pipeline may not destroy its only durable source text.
            if !segments.isEmpty, segments != current.segments {
                if updated.cleanupOriginalSegments == nil { updated.cleanupOriginalSegments = current.segments }
                updated.segments = segments
                updated.transcriptRevision = Codec.hash(try Codec.encode(segments))
                updated.transcriptSourceSegmentIDs = sourceMap.filter { key, _ in segments.contains { $0.id == key } }
                updated.cleanupDraft = nil
            }
        }
        let unresolved = Dictionary(uniqueKeysWithValues: updated.segments.compactMap { segment -> (String, String)? in
            guard updated.attribution(for: segment) == nil else { return nil }
            if updated.speakerAttributions?[segment.id]?.method == "manual" { return (segment.id, "explicit_unknown") }
            if updated.speakerAttributions?[segment.id]?.basis.contains("personal_microphone_voice_conflict") == true { return (segment.id, "conflicting_identity_evidence") }
            return (segment.id, resolution.warnings.isEmpty ? "no_supported_identity" : "identity_evidence_incomplete")
        })
        var warnings = resolution.warnings + (reconstruction?.warnings ?? [])
        if current.cleanupDraft != nil, updated.cleanupDraft == nil { warnings.append("cleanup_preview_outdated") }
        if unresolved.values.contains("conflicting_identity_evidence") { warnings.append("microphone_voice_conflict") }
        updated.preparation = PreparationState(sourceRevision: current.processingRevision, meeting: updated,
            unresolved: unresolved, warnings: Array(Set(warnings)).sorted())
        updated.preparation?.automaticEditing = reconstruction != nil ? true : current.preparation?.automaticEditing
        return updated
    }
}
