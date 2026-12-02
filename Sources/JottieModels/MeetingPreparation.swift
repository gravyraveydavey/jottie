import Foundation

public enum MicrophoneUsage: String, Codable, Sendable, CaseIterable {
    case personal, shared, varies
    public var label: String {
        switch self {
        case .personal: "Just me"
        case .shared: "Shared room microphone"
        case .varies: "Varies / not confirmed"
        }
    }
}

public struct PreparationState: Codable, Sendable, Equatable {
    public static let policy = "conservative-preparation-v1"
    public var policyRevision: String
    public var sourceRevision: String
    public var transcriptRevision: String
    public var identityRevision: String
    public var inputRevision: String
    public var completedAt: Date
    public var unresolved: [String: String]
    public var warnings: [String]
    public var automaticEditing: Bool?
    public var state: String { unresolved.isEmpty && warnings.isEmpty ? "ready" : "ready_with_uncertainty" }
    public init(sourceRevision: String, meeting: Meeting, unresolved: [String: String], warnings: [String] = []) {
        policyRevision = Self.policy; self.sourceRevision = sourceRevision
        transcriptRevision = meeting.transcriptRevision; identityRevision = meeting.summaryIdentityRevision
        inputRevision = meeting.preparationInputRevision
        completedAt = Date(); self.unresolved = unresolved; self.warnings = warnings
    }
    public func isCurrent(for meeting: Meeting) -> Bool {
        policyRevision == Self.policy && transcriptRevision == meeting.transcriptRevision && identityRevision == meeting.summaryIdentityRevision && inputRevision == meeting.preparationInputRevision
    }
}

public struct ReconstructedTranscript: Sendable {
    public var segments: [Segment] = []
    public var sourceIDs: [String: [String]] = [:]
    public var attributions: [String: SpeakerAttribution] = [:]
    public var warnings: [String] = []
    public init() {}
}

public struct SpeakerClaim: Codable, Sendable, Equatable {
    public var targetPassageIDs: [String]
    public var name: String
    public var confidence: Double
    public var basis: [String]
    public var evidence: [Evidence]
    public init(targetPassageIDs: [String], name: String, confidence: Double, basis: [String], evidence: [Evidence]) {
        self.targetPassageIDs = targetPassageIDs; self.name = name; self.confidence = confidence
        self.basis = basis; self.evidence = evidence
    }
}

public struct IdentityResolution: Codable, Sendable, Equatable {
    public var claims: [SpeakerClaim]
    public var warnings: [String]
    public init(claims: [SpeakerClaim] = [], warnings: [String] = []) { self.claims = claims; self.warnings = warnings }
}

public enum PreparationMessage {
    public static func reason(_ code: String) -> String {
        switch code {
        case "explicit_unknown": "Marked unknown by you."
        case "conflicting_identity_evidence": "Your microphone setup and saved voice evidence disagree. Confirm this assignment."
        case "not_reconciled": "Speaker reconciliation has not completed."
        case "identity_evidence_incomplete": "Some identity evidence could not be validated."
        default: "No sufficiently supported identity was found."
        }
    }
    public static func warning(_ code: String) -> String {
        switch code {
        case "cleanup_preview_outdated": "A previous wording preview is outdated because the prepared transcript changed. Generate a new preview if needed."
        case "microphone_voice_conflict": "Your microphone setup and saved voice evidence disagree for some speech. Review those assignments."
        case "identity_passage_too_large": "Some unusually long passages could not be reconciled automatically. Their text is retained."
        case "transcript_edit_partial": "Some passages could not be edited automatically. Their original wording is included in the transcript."
        default: "Some identity suggestions could not be supported. The transcript and any completed summary are retained."
        }
    }
}

public extension Meeting {
    var preparationInputRevision: String {
        Codec.hash(PreparationState.policy + transcriptRevision + summaryIdentityRevision +
                   ((try? String(decoding: Codec.encode(cleanupPreferences), as: UTF8.self)) ?? "") +
                   (sourceMetadata?["automaticCleanupSuppressed"] ?? "") + (sourceMetadata?["transcriptManuallyEdited"] ?? ""))
    }
    var processingRevision: String { isPrepared ? (preparation?.sourceRevision ?? transcriptRevision) : transcriptRevision }
    var isPrepared: Bool { preparation?.isCurrent(for: self) == true }
    var canAutomaticallyEditCapture: Bool {
        sourceMetadata?["engine"] == "parakeet" && sourceMetadata?["transcriptSHA256"] != nil &&
            analysis == nil && importedSummary == nil && activeCleanup == nil && cleanupDraft == nil &&
            sourceMetadata?["transcriptManuallyEdited"] != "true" &&
            sourceMetadata?["automaticCleanupSuppressed"] != "true" && sourceMetadata?["cleanupNeedsSummary"] != "true"
    }
    /// A source passage split between reconstructed speakers cannot identify
    /// who spoke throughout its original audio interval.
    var sharedReconstructionSourceIDs: Set<String> {
        guard preparation?.automaticEditing == true else { return [] }
        let sources = transcriptSourceSegmentIDs ?? [:]
        var seen = Set<String>(), shared = Set<String>()
        for segment in segments {
            for id in Set(sources[segment.id] ?? [segment.id]) where !seen.insert(id).inserted { shared.insert(id) }
        }
        return shared
    }
    /// An unresolved voice label is not proof of a different person.
    var unresolvedIdentityReasons: [String: String] {
        Dictionary(uniqueKeysWithValues: segments.compactMap { segment in
            guard attribution(for: segment) == nil else { return nil }
            let reason = speakerAttributions?[segment.id]?.method == "manual" ? "explicit_unknown" :
                (preparation?.unresolved[segment.id] ?? "not_reconciled")
            return (segment.id, reason)
        })
    }
}

/// A conversation view for reasoning only. It never merges saved passages or
/// asserts that a provisional acoustic label is one human being.
public struct ConversationTurn: Codable, Sendable, Equatable {
    public var passageIDs: [String]
    public var acousticLabel: String
    public var resolvedName: String?
    public var startMS: Int
    public var endMS: Int
    public var text: String
    public static func view(of meeting: Meeting) -> [ConversationTurn] {
        var turns: [ConversationTurn] = []
        for segment in meeting.segments {
            let name = meeting.attribution(for: segment)?.name
            if let last = turns.last, last.acousticLabel == segment.speaker, last.resolvedName == name,
               segment.startMS >= last.startMS, segment.startMS - last.endMS <= 2500,
               segment.endMS - last.startMS <= 20_000, last.passageIDs.count < 30 {
                turns[turns.count - 1].passageIDs.append(segment.id)
                turns[turns.count - 1].text += " " + segment.text
                turns[turns.count - 1].endMS = max(last.endMS, segment.endMS)
            } else {
                turns.append(ConversationTurn(passageIDs: [segment.id], acousticLabel: segment.speaker,
                    resolvedName: name, startMS: segment.startMS, endMS: segment.endMS, text: segment.text))
            }
        }
        return turns
    }
}

public enum PreparationIdentity {
    /// Source ownership is never marked manual and cannot enroll a biometric profile.
    public static func applyingMicrophoneSetup(to meeting: Meeting) -> Meeting {
        var result = meeting
        var assignments = (meeting.speakerAttributions ?? [:]).filter { $0.value.method != "source" }
        var suggestions = meeting.voiceSuggestions ?? [:]
        let context = meeting.recordingContext
        let usage = context?.microphoneUsageOverride ?? context?.microphoneUsage
        let name = (context?.microphoneOwnerOverride ?? context?.microphoneOwnerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if usage == .personal, !name.isEmpty {
            let remote = meeting.segments.filter { !$0.speaker.hasPrefix("me") }
            for segment in meeting.segments where segment.speaker == "me" || segment.speaker.hasPrefix("me ") {
                if assignments[segment.id]?.method == "manual" || meeting.speakerNames[segment.speaker]?.isEmpty == false { continue }
                // Exact simultaneous playback remains ambiguous even on a personal mic.
                let echo = remote.contains { other in
                    max(other.startMS, segment.startMS) <= min(other.endMS, segment.endMS) + 500 &&
                    NameAliases.normalise(other.text) == NameAliases.normalise(segment.text) &&
                    !NameAliases.normalise(segment.text).isEmpty
                }
                guard !echo else { continue }
                if let voice = assignments[segment.id], voice.method == "voice", NameAliases.normalise(voice.name) != NameAliases.normalise(name) {
                    suggestions[segment.id] = voice
                    assignments[segment.id] = SpeakerAttribution(name: "", method: "source", basis: ["personal_microphone_voice_conflict"])
                    continue
                }
                if meeting.speakerAttributions?[segment.id]?.basis.contains("personal_microphone_voice_conflict") == true,
                   suggestions[segment.id].map({ NameAliases.normalise($0.name) != NameAliases.normalise(name) }) ?? true {
                    assignments[segment.id] = meeting.speakerAttributions?[segment.id]
                    continue
                }
                let people = (meeting.participantContext ?? []).filter { NameAliases.normalise($0.name) == NameAliases.normalise(name) }
                let person = Set(people.map(\.employeeID)).count == 1 ? people.first : nil
                assignments[segment.id] = SpeakerAttribution(name: name, jobTitle: person?.jobTitle, employeeID: person?.employeeID, method: "source", confidence: 1,
                    basis: ["confirmed_personal_microphone"])
            }
        }
        result.speakerAttributions = assignments.isEmpty ? nil : assignments
        result.voiceSuggestions = suggestions.isEmpty ? nil : suggestions
        return result
    }

    public static func validate(_ claim: SpeakerClaim, in meeting: Meeting, eligibleIDs: Set<String>) throws {
        guard !claim.targetPassageIDs.isEmpty, Set(claim.targetPassageIDs).count == claim.targetPassageIDs.count,
              Set(claim.targetPassageIDs).isSubset(of: eligibleIDs) else { throw JottieError.invalid("identity_target_scope") }
        guard !claim.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              claim.confidence.isFinite, (0...1).contains(claim.confidence) else { throw JottieError.invalid("identity_confidence_or_name") }
        guard !claim.basis.isEmpty, claim.basis.allSatisfy({ ["self_introduction", "direct_address_response", "alias", "voice_consistency", "role_context", "elimination"].contains($0) }) else {
            throw JottieError.invalid("identity_basis")
        }
        let sources = Dictionary(uniqueKeysWithValues: meeting.segments.map { ($0.id, $0.text) })
        guard !claim.evidence.isEmpty, claim.evidence.allSatisfy({ !$0.quote.isEmpty && sources[$0.segmentID]?.contains($0.quote) == true }) else {
            throw JottieError.invalid("identity_evidence")
        }
    }

    /// Find the actual introduction tokens, not every passage in the supporting
    /// conversation. Adjacent acoustic labels may differ when diarization over-splits.
    private static func introductionAnchors(_ claim: SpeakerClaim, in meeting: Meeting, aliases: [String]) -> Set<String> {
        guard claim.basis.contains("self_introduction") else { return [] }
        let cited = Set(claim.evidence.map(\.segmentID))
        var runs: [[Segment]] = [], current: [Segment] = []
        func finish() { if !current.isEmpty { runs.append(current); current = [] } }
        for segment in meeting.segments {
            guard cited.contains(segment.id) else { finish(); continue }
            if let fixed = meeting.speakerAttributions?[segment.id], ["manual", "source"].contains(fixed.method), fixed.name.isEmpty { finish(); continue }
            if let name = meeting.attribution(for: segment)?.name,
               !aliases.contains(where: { NameAliases.normalise($0) == NameAliases.normalise(name) }) { finish(); continue }
            if let prior = current.last, let first = current.first,
               segment.startMS < prior.startMS || segment.startMS - prior.endMS > 2500 ||
                segment.endMS - first.startMS > 20_000 || current.count >= 30 ||
                segment.speaker.split(separator: " ").first != prior.speaker.split(separator: " ").first { finish() }
            current.append(segment)
        }
        finish()
        var anchors = Set<String>()
        for run in runs {
            let words = run.flatMap { segment in NameAliases.normalise(segment.text).split(separator: " ").map { (String($0), segment.id) } }
            let quoted = " " + NameAliases.normalise(run.flatMap { segment in claim.evidence.filter { $0.segmentID == segment.id }.map(\.quote) }.joined(separator: " ")) + " "
            for alias in aliases {
                let name = NameAliases.normalise(alias)
                for phrase in ["i m " + name, "i am " + name, "my name is " + name, "this is " + name, name + " here"] {
                    let pattern = phrase.split(separator: " ").map(String.init)
                    guard !pattern.isEmpty, pattern.count <= words.count, quoted.contains(" " + phrase + " ") else { continue }
                    for start in 0...(words.count - pattern.count) {
                        guard words[start..<(start + pattern.count)].map(\.0) == pattern else { continue }
                        if start + pattern.count < words.count, words[start + pattern.count].0 == "s" { continue }
                        anchors.formUnion(words[start..<(start + pattern.count)].map(\.1))
                    }
                }
            }
        }
        return anchors
    }

    public static func applying(_ resolution: IdentityResolution, to meeting: Meeting) -> Meeting {
        var result = meeting
        var assignments = meeting.speakerAttributions ?? [:]
        let turns = ConversationTurn.view(of: meeting)
        let people = meeting.participantContext ?? []
        var proposals: [String: [SpeakerAttribution]] = [:]
        let eligible = Set(meeting.segments.filter { meeting.attribution(for: $0) == nil && !["manual", "source"].contains(meeting.speakerAttributions?[$0.id]?.method ?? "") }.map(\.id))
        for claim in resolution.claims {
            guard (try? validate(claim, in: meeting, eligibleIDs: eligible)) != nil, claim.confidence >= 0.85 else { continue }
            let matched = people.filter { NameAliases.all(name: $0.name, aliases: $0.aliases).contains { NameAliases.normalise($0) == NameAliases.normalise(claim.name) } }
            let identities = Set(matched.map { $0.company + ":" + $0.employeeID })
            guard identities.count <= 1 else { continue }
            let person = matched.first
            let invited = meeting.participants.map { $0.split(separator: "<").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? $0 }
                .filter { NameAliases.normalise($0) == NameAliases.normalise(claim.name) }
            guard person != nil || invited.count == 1 || (claim.basis.contains("self_introduction") && claim.name.split(separator: " ").count >= 2) else { continue }
            let aliases = (person.map { NameAliases.all(name: $0.name, aliases: $0.aliases) } ?? invited.first.map { NameAliases.generated(for: $0) } ?? [claim.name]).filter { alias in
                let directoryNames = people.filter { NameAliases.all(name: $0.name, aliases: $0.aliases).contains { NameAliases.normalise($0) == NameAliases.normalise(alias) } }.map(\.name)
                let invitedNames = meeting.participants.map { $0.split(separator: "<").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? $0 }
                    .filter { NameAliases.generated(for: $0).contains { NameAliases.normalise($0) == NameAliases.normalise(alias) } }
                return Set((directoryNames + invitedNames).map(NameAliases.normalise)).count <= 1
            }
            let cited = Set(claim.evidence.map(\.segmentID))
            var anchors = Self.introductionAnchors(claim, in: meeting, aliases: aliases)
            for (index, turn) in turns.enumerated() {
                let turnIDs = Set(turn.passageIDs)
                var addressed = false
                if claim.basis.contains("direct_address_response"), index > 0, !cited.isDisjoint(with: turnIDs) {
                    let prior = turns[index - 1]
                    let priorIDs = Set(prior.passageIDs)
                    let citedPrior = prior.passageIDs.indices.filter { cited.contains(prior.passageIDs[$0]) }
                    let span = citedPrior.first.flatMap { first in citedPrior.last.map { Array(prior.passageIDs[first...$0]) } } ?? []
                    let originalQuestion = span.compactMap { id in meeting.segments.first { $0.id == id }?.text }.joined(separator: " ")
                    let priorQuotes = prior.passageIDs.compactMap { id in claim.evidence.first { $0.segmentID == id }?.quote }.joined(separator: " ")
                    let text = NameAliases.normalise(originalQuestion)
                    let question = originalQuestion.contains("?") || ["can", "could", "would", "will", "what", "how", "why"].contains { NameAliases.mentions($0, in: originalQuestion) }
                    addressed = prior.acousticLabel != turn.acousticLabel && turn.startMS - prior.endMS <= 10_000 &&
                        !span.isEmpty && Set(span).isSubset(of: cited) && !priorIDs.isDisjoint(with: cited) && question && aliases.contains { alias in
                            let name = NameAliases.normalise(alias)
                            return NameAliases.mentions(alias, in: priorQuotes) && (text.hasPrefix(name + " ") || text.hasSuffix(" " + name) || ["can", "could", "would", "will"].contains { text.contains(" " + name + " " + $0 + " ") })
                        }
                }
                if addressed { anchors.formUnion(turnIDs.intersection(cited)) }
            }
            for id in claim.targetPassageIDs where eligible.contains(id) {
                guard let segment = meeting.segments.first(where: { $0.id == id }) else { continue }
                let separated = segment.speaker.lowercased().range(of: #"^(me|them|speaker) [0-9]+$"#, options: .regularExpression) != nil
                let anchoredVoice = meeting.segments.contains { anchors.contains($0.id) && $0.speaker == segment.speaker }
                let knownConflict = meeting.segments.contains { other in
                    guard other.speaker == segment.speaker, let known = meeting.attribution(for: other)?.name else { return false }
                    return !aliases.contains { NameAliases.normalise($0) == NameAliases.normalise(known) }
                }
                let competing = knownConflict || resolution.claims.contains { other in
                    NameAliases.normalise(other.name) != NameAliases.normalise(claim.name) && other.targetPassageIDs.contains { target in meeting.segments.contains { $0.id == target && $0.speaker == segment.speaker } }
                }
                guard anchors.contains(id) || (separated && anchoredVoice && !competing && claim.basis.contains("voice_consistency")) else { continue }
                proposals[id, default: []].append(SpeakerAttribution(name: person?.name ?? invited.first ?? claim.name,
                    jobTitle: person?.jobTitle, employeeID: person?.employeeID, method: "identity", confidence: claim.confidence,
                    basis: claim.basis, evidence: claim.evidence))
            }
        }
        for (id, values) in proposals where Set(values.map { NameAliases.normalise($0.name) }).count == 1 { assignments[id] = values.max { ($0.confidence ?? 0) < ($1.confidence ?? 0) } }
        result.speakerAttributions = assignments.isEmpty ? nil : assignments
        return result
    }
    /// A punctuation/filler correction need not discard unrelated identities.
    /// Inferences survive only while every cited quote still maps to retained text.
    public static func retainingAfterTextChange(_ assignments: [String: SpeakerAttribution],
                                                segments: [Segment], sourceMap: [String: [String]]) -> [String: SpeakerAttribution] {
        assignments.filter { _, assignment in
            if ["manual", "voice", "source"].contains(assignment.method) { return true }
            guard assignment.method == "identity", !assignment.evidence.isEmpty else { return false }
            return assignment.evidence.allSatisfy { evidence in
                guard let segment = segments.first(where: { $0.id == evidence.segmentID || sourceMap[$0.id]?.contains(evidence.segmentID) == true }) else { return false }
                let text = " " + NameAliases.normalise(TranscriptTurnAssembly.removingFillers(segment.text)) + " "
                let quote = NameAliases.normalise(TranscriptTurnAssembly.removingFillers(evidence.quote))
                return !quote.isEmpty && text.contains(" " + quote + " ")
            }
        }
    }
}

public enum ConservativeTranscriptCleanup {
    /// Delete only a complete, sufficiently long, normalized-exact microphone
    /// copy of simultaneous system speech. Short answers and partial overlap stay.
    public static func exactMicrophoneEchoes(in meeting: Meeting) -> Set<String> {
        let remote = meeting.segments.filter { $0.speaker == "them" || $0.speaker.hasPrefix("them ") }
        var echoes = Set<String>()
        for segment in meeting.segments where segment.speaker == "me" || segment.speaker.hasPrefix("me ") {
            let words = NameAliases.normalise(segment.text)
            guard words.split(separator: " ").count >= 5,
                  meeting.speakerAttributions?[segment.id]?.method != "manual",
                  meeting.speakerNames[segment.speaker]?.isEmpty != false else { continue }
            if remote.contains(where: { other in
                max(segment.startMS, other.startMS) <= min(segment.endMS, other.endMS) + 500 &&
                    words == NameAliases.normalise(other.text) && {
                        guard let local = meeting.attribution(for: segment)?.name, let remote = meeting.attribution(for: other)?.name else { return true }
                        return NameAliases.normalise(local) == NameAliases.normalise(remote)
                    }()
            }) { echoes.insert(segment.id) }
        }
        return echoes
    }
}
