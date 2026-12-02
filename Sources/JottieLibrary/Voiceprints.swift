import Foundation
import JottieModels

extension LibraryStore {
    /// Commit before the capture transcript marker, so a failed evidence write preserves audio for retry.
    public func saveVoiceEvidence(_ evidence: VoiceEvidence) throws {
        try locked {
            let settings = try settings()
            guard settings.voiceLearningEnabled, settings.bambooEnabled, evidence.company == settings.bambooCompany,
                  evidence.generation == settings.voiceLearningGeneration else { return } // consent changed during capture
            try VoiceEvidenceStorage(root: root, testKey: voiceStorageKey).save(evidence)
        }
    }

    public func eraseVoiceprints() async throws {
        var settings = try settings()
        settings.voiceLearningEnabled = false; settings.voiceAutoAssign = false; settings.voiceLearningGeneration = UUID().uuidString
        try saveSettings(settings)
        try locked { try VoiceEvidenceStorage(root: root, testKey: voiceStorageKey).erase() }
        _ = try await applyVoiceMatches(people: [], configuration: try self.settings())
        voiceRefreshRevision = nil; voiceRefreshReport = nil
    }

    /// Rebuild profiles from durable evidence + current explicit corrections. No automatic self-enrollment.
    /// Recomputing makes retraction, restart and interrupted batches idempotent, without a second identity authority.
    @discardableResult public func refreshVoiceMatches(force: Bool = false) async throws -> VoiceprintReport {
        let configuration = try settings()
        var people: [DirectoryPerson] = []
        if configuration.voiceLearningEnabled && configuration.bambooEnabled {
            people = try await peopleDirectory().snapshot(company: configuration.bambooCompany).people
        }
        let revision = try voiceInputFingerprint(configuration: configuration, people: people)
        if !force, revision == voiceRefreshRevision, var report = voiceRefreshReport {
            diagnostics.measure(.voiceCacheHit) { }
            report.changedMeetings = 0
            return report
        }
        let span = diagnostics.begin(.voiceReevaluation); defer { diagnostics.end(span) }
        let report = try await applyVoiceMatches(people: people, configuration: configuration)
        voiceRefreshRevision = revision; voiceRefreshReport = report
        return report
    }

    private func voiceInputFingerprint(configuration: LibrarySettings, people: [DirectoryPerson]) throws -> String {
        let inputs = try overviews().map { "\($0.id):\($0.voiceInputRevision)" }.sorted()
        let evidence = root.appendingPathComponent("Voiceprints")
        let paths = (try? FileManager.default.contentsOfDirectory(at: evidence, includingPropertiesForKeys: nil)) ?? []
        let stamps = paths.sorted { $0.path < $1.path }.map { $0.lastPathComponent + ":" + Self.fileStamp($0) }
        return Codec.hash(try Codec.encode(configuration) + Codec.encode(people) + Data((inputs + stamps).joined(separator: "\n").utf8))
    }
    public func cachedVoiceReport() -> VoiceprintReport? { voiceRefreshReport }

    private struct Enrollment {
        var person: DirectoryPerson
        var company: String
        var modelID: String
        var vectors: [[Float]]
        var references: [String]
        var profileID: String { Codec.hash(company + "\n" + person.id + "\n" + modelID) }
        var revision: String { Codec.hash(references.sorted().joined(separator: "\n")) }
    }

    private struct WindowScore {
        var sample: VoiceSample
        var profile: Enrollment
        var similarity: Double
        var runnerUpName: String?
        var runnerUpSimilarity: Double?
        var margin: Double
        var supportKey: String { track + ":" + profile.profileID }
        var track: String { String(sample.speaker.split(separator: " ").first ?? "") }
    }

    private nonisolated static func score(_ sample: VoiceSample, profiles: [Enrollment]) -> WindowScore? {
        var ranked: [(Enrollment, Double)] = []
        for profile in profiles {
            let scores = profile.vectors.map { VoiceSimilarity.cosine(sample.embedding, $0) }.sorted()
            guard !scores.isEmpty else { continue }
            ranked.append((profile, scores[scores.count / 2]))
        }
        ranked.sort { $0.1 == $1.1 ? $0.0.profileID < $1.0.profileID : $0.1 > $1.1 }
        guard let best = ranked.first else { return nil }
        let second = ranked.dropFirst().first
        return WindowScore(sample: sample, profile: best.0, similarity: best.1,
            runnerUpName: second?.0.person.name, runnerUpSimilarity: second?.1, margin: best.1 - (second?.1 ?? 0))
    }

    private nonisolated static func matchWindows(meeting: Meeting, record: VoiceEvidence, profiles: [Enrollment], tuning: VoiceTuning)
        -> (matches: [String: SpeakerAttribution], diagnostics: [VoiceDiagnostic]) {
        let independent = Self.independent(record.samples.filter { !record.passages(for: $0).isEmpty })
        let usable = independent.filter { !record.passages(for: $0).isEmpty }
        let compatible = profiles.filter { $0.modelID == record.modelID }
        let scores = usable.compactMap { score($0, profiles: compatible) }
        let sharedSources = meeting.sharedReconstructionSourceIDs
        func protected(_ score: WindowScore) -> Bool {
            if meeting.speakerNames[score.sample.speaker]?.isEmpty == false || meeting.hasNamedSourceLabel(score.sample.speaker) { return true }
            return record.passages(for: score.sample).contains { passage in
                guard let assignment = meeting.speakerAttributions?[passage.id], ["manual", "source"].contains(assignment.method) else { return false }
                return assignment.name.isEmpty || assignment.employeeID != score.profile.person.id
            }
        }
        let eligible = scores.filter { $0.similarity >= tuning.matchSimilarity && $0.margin >= tuning.matchMargin && !protected($0) }
        // Agreeing windows can support one another across over-split labels on the same track.
        // Window identities are still decided individually; a neighbouring label cannot force a match.
        let support = Dictionary(grouping: eligible, by: \.supportKey)
        var matches: [String: SpeakerAttribution] = [:]
        var matchedLabels = Set<String>()
        for group in support.values where group.count >= tuning.minimumMatchingWindows {
            guard let first = group.first else { continue }
            let covered = record.coveredPassageIDs(by: group.map(\.sample))
            var attribution = SpeakerAttribution(name: first.profile.person.name, jobTitle: first.profile.person.jobTitle,
                employeeID: first.profile.person.id, method: "voice", basis: ["local_voice_match"])
            attribution.voiceMatch = VoiceMatch(profileID: first.profile.profileID, company: first.profile.company,
                modelID: record.modelID, profileRevision: first.profile.revision,
                similarity: group.map(\.similarity).min() ?? 0, margin: group.map(\.margin).min() ?? 0, sampleCount: group.count)
            for segment in meeting.segments {
                let sourceIDs = meeting.transcriptSourceSegmentIDs?[segment.id] ?? [segment.id]
                guard !sourceIDs.isEmpty, sharedSources.isDisjoint(with: sourceIDs), sourceIDs.allSatisfy(covered.contains),
                      !["manual", "source"].contains(meeting.speakerAttributions?[segment.id]?.method ?? ""),
                      meeting.speakerNames[segment.speaker]?.isEmpty != false, !meeting.hasNamedSourceLabel(segment.speaker) else { continue }
                matches[segment.id] = attribution; matchedLabels.insert(segment.speaker)
            }
        }
        var diagnostics: [VoiceDiagnostic] = []
        for label in Set(meeting.originalTranscript.map(\.speaker)).sorted() {
            let raw = record.samples.filter { $0.speaker == label }
            let own = scores.filter { $0.sample.speaker == label }
            let accepted = eligible.filter { $0.sample.speaker == label }
            var item = VoiceDiagnostic(speaker: label, storedWindows: raw.count,
                usableWindows: usable.filter { $0.speaker == label }.count, reason: "No usable saved windows")
            if let first = own.first {
                let names = Set(own.map { $0.profile.person.name })
                item.bestName = names.count == 1 ? first.profile.person.name : "Different candidates across windows"
                item.similarity = own.map(\.similarity).min()
                let strongestCompetitor = own.max { ($0.runnerUpSimilarity ?? -1) < ($1.runnerUpSimilarity ?? -1) }
                item.runnerUpName = strongestCompetitor?.runnerUpName
                item.runnerUpSimilarity = strongestCompetitor?.runnerUpSimilarity
                item.margin = own.map(\.margin).min()
                item.supportingWindows = accepted.map { support[$0.supportKey]?.count ?? 0 }.max() ?? 0
                if own.allSatisfy(protected) { item.reason = "Manual correction retained" }
                else if accepted.isEmpty {
                    item.reason = own.allSatisfy({ $0.similarity < tuning.matchSimilarity }) ? "Below voice-match similarity" : "Similarity or lead over next person is too small"
                } else if item.supportingWindows < tuning.minimumMatchingWindows {
                    item.reason = "Too few independent supporting windows (need \(tuning.minimumMatchingWindows))"
                } else { item.reason = matchedLabels.contains(label) ? "Matched covered passages" : "Only manual or insufficiently covered passages remain" }
            } else if item.usableWindows > 0 {
                item.reason = profiles.isEmpty ? "No enrolled profile: assign at least two usable windows to a directory person" : "No enrolled profile for this embedding model"
            }
            diagnostics.append(item)
        }
        return (matches, diagnostics)
    }

    private func applyVoiceMatches(people: [DirectoryPerson], configuration: LibrarySettings) async throws -> VoiceprintReport {
        let input = try voiceInputFingerprint(configuration: configuration, people: people)
        let all = try meetings(), root = self.root, key = voiceStorageKey
        let diagnostics = self.diagnostics
        let (updates, report) = try await Task.detached(priority: .utility) {
            let span = diagnostics.begin(.voiceScoring); defer { diagnostics.end(span) }
            let storage = VoiceEvidenceStorage(root: root, testKey: key)
            var records: [UUID: VoiceEvidence] = [:]
            if configuration.voiceLearningEnabled && configuration.bambooEnabled {
                for meeting in all {
                    guard let record = try storage.load(meeting.sourceID), record.company == configuration.bambooCompany,
                          record.generation == configuration.voiceLearningGeneration, record.originalSegments == meeting.originalTranscript else { continue }
                    records[meeting.id] = record
                }
            }
            return Self.calculateVoiceMatches(all: all, records: records, people: people, settings: configuration)
        }.value
        let latest = try voiceInputFingerprint(configuration: configuration, people: people)
        let token = try overviewRevision()
        try locked {
            guard try settings() == configuration, latest == input,
                  try overviewRevision() == token else {
                throw JottieError.conflict("Voice inputs changed during re-evaluation. Retry with the current corrections.")
            }
            for update in updates {
                // Preserve analyses, filing and other changes saved while scoring.
                var current = try meeting(update.id)
                guard current.speakerAttributions != update.speakerAttributions || current.voiceSuggestions != update.voiceSuggestions else { continue }
                current.speakerAttributions = update.speakerAttributions; current.voiceSuggestions = update.voiceSuggestions
                try commit(current)
            }
        }
        return report
    }
    private nonisolated static func calculateVoiceMatches(all: [Meeting], records: [UUID: VoiceEvidence], people: [DirectoryPerson], settings: LibrarySettings) -> ([Meeting], VoiceprintReport) {
            let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
            var updates: [Meeting] = []
            var profiles: [String: Enrollment] = [:]
            for meeting in all {
                guard let record = records[meeting.id] else { continue }
                for sample in Self.independent(record.samples.filter { !record.passages(for: $0).isEmpty }) {
                    let passages = record.passages(for: sample)
                    guard !passages.isEmpty else { continue }
                    let assignments = passages.compactMap { meeting.speakerAttributions?[$0.id] }
                    guard assignments.count == passages.count, assignments.allSatisfy({ $0.method == "manual" && !$0.name.isEmpty }),
                          let employeeID = assignments.first?.employeeID, assignments.allSatisfy({ $0.employeeID == employeeID }),
                          let person = byID[employeeID] else { continue }
                    let id = Codec.hash(record.company + "\n" + employeeID + "\n" + record.modelID)
                    var profile = profiles[id] ?? Enrollment(person: person, company: record.company, modelID: record.modelID, vectors: [], references: [])
                    guard profile.vectors.count < 32 else { continue }
                    profile.vectors.append(sample.embedding)
                    profile.references.append(meeting.sourceID + ":" + sample.id)
                    profiles[id] = profile
                }
            }
            // Independent windows, not overlapping copies of the same utterance.
            profiles = profiles.filter { $0.value.vectors.count >= 2 }
            var report = VoiceprintReport()
            report.usableWindows = records.mapValues { record in Self.independent(record.samples.filter { !record.passages(for: $0).isEmpty }).count }
            report.recordings = records.count; report.enrolledPeople = Set(profiles.values.map { $0.person.id }).count
            for meeting in all {
                var updated = meeting
                var assignments = (meeting.speakerAttributions ?? [:]).filter { $0.value.method != "voice" }
                var suggestions = (meeting.voiceSuggestions ?? [:]).filter { id, _ in meeting.speakerAttributions?[id]?.basis.contains("personal_microphone_voice_conflict") == true }
                if let record = records[meeting.id] {
                    let result = matchWindows(meeting: meeting, record: record, profiles: Array(profiles.values), tuning: settings.voiceTuning)
                    report.diagnostics[meeting.id] = result.diagnostics
                    report.captureTuning[meeting.id] = record.captureTuning
                    report.matchedPassages += result.matches.count
                    if settings.voiceAutoAssign { assignments.merge(result.matches) { _, voice in voice } }
                    else { suggestions.merge(result.matches) { _, fresh in fresh } }
                } else if settings.voiceLearningEnabled {
                    report.diagnostics[meeting.id] = [VoiceDiagnostic(speaker: "recording", storedWindows: 0, usableWindows: 0,
                        reason: "No compatible saved voice evidence. Deleted audio cannot be separated again.")]
                }
                updated.speakerAttributions = assignments.isEmpty ? nil : assignments
                updated.voiceSuggestions = suggestions.isEmpty ? nil : suggestions
                if updated.speakerAttributions != meeting.speakerAttributions || updated.voiceSuggestions != meeting.voiceSuggestions {
                    updates.append(updated); report.changedMeetings += 1
                }
            }
            return (updates, report)
    }

    /// Deterministic, non-overlapping selection per audio track, retaining source contribution IDs.
    private static func independent(_ samples: [VoiceSample]) -> [VoiceSample] {
        var ends: [String: Int] = [:]
        return samples.sorted { $0.startMS == $1.startMS ? $0.id < $1.id : $0.startMS < $1.startMS }.filter { sample in
            guard sample.isValid, sample.startMS >= ends[String(sample.speaker.split(separator: " ").first ?? ""), default: 0] else { return false }
            ends[String(sample.speaker.split(separator: " ").first ?? "")] = sample.endMS
            return true
        }
    }
}
