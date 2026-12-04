import Foundation

/// Locally generated hints, never unique identifiers. Shared nicknames remain shared.
public enum NameAliases {
    public static func normalise(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
    public static func generated(for name: String) -> [String] {
        let parts = name.split(separator: " ").map(String.init)
        guard let first = parts.first, parts.count > 1, let last = parts.last else { return [name] }
        let groups = [["David", "Dave", "Davey"], ["Fiona", "Fi"], ["Jonathan", "Jonathon", "Jon", "Johnathan"],
                      ["John", "Johnny"], ["James", "Jim", "Jimmy"], ["Robert", "Rob", "Bob"],
                      ["Elizabeth", "Liz", "Beth"], ["Michael", "Mike"], ["Katherine", "Kate", "Katie"]]
        let given = groups.first { $0.contains { normalise($0) == normalise(first) } } ?? [first]
        let surnames = [["Welch", "Welsh"], ["Barrett", "Barret"]].first { $0.contains { normalise($0) == normalise(last) } } ?? [last]
        return Array(Set([name, first, last] + given + surnames + given.flatMap { f in surnames.map { f + " " + $0 } })).sorted()
    }
    public static func all(name: String, aliases: [String]?) -> [String] {
        Array(Set(generated(for: name) + (aliases ?? []))).sorted()
    }
    public static func mentions(_ alias: String, in text: String) -> Bool {
        let needle = normalise(alias)
        return !needle.isEmpty && (" " + normalise(text) + " ").contains(" " + needle + " ")
    }
}

public struct SpeakerAttribution: Codable, Sendable, Equatable {
    public var name: String
    public var jobTitle: String?
    public var employeeID: String?
    public var method: String // manual, source, voice, identity (legacy: analysis)
    public var voiceMatch: VoiceMatch?
    public var confidence: Double?
    public var basis: [String]
    public var evidence: [Evidence]
    public var analysisRevision: String?
    public init(name: String, jobTitle: String? = nil, employeeID: String? = nil, method: String,
                confidence: Double? = nil, basis: [String] = [], evidence: [Evidence] = [], analysisRevision: String? = nil) {
        self.name = name; self.jobTitle = jobTitle; self.employeeID = employeeID; self.method = method
        self.confidence = confidence; self.basis = basis; self.evidence = evidence; self.analysisRevision = analysisRevision
    }
}

public struct ReconciledSpeaker: Identifiable, Sendable {
    public var id: String
    public var label: String
    public var name: String
    public var jobTitle: String?
    public var employeeID: String?
    public var segmentIDs: [String]
    public var sources: [String]
    public var evidence: [Evidence]
    public var inferred: Bool
}

public struct InvitedSpeakerStatus: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var role: String?
    public var mentioned: Bool
}

public extension Meeting {
    /// Identity inputs that can change a summary, excluding directory refresh timestamps
    /// and AI attributions produced by the summary itself.
    var summaryIdentityRevision: String {
        struct Identity: Encodable {
            var name: String; var jobTitle: String?; var employeeID: String?
        }
        struct Person: Encodable {
            var invitee: String; var company: String; var employeeID: String
            var name: String; var jobTitle: String?; var email: String?; var aliases: [String]
        }
        struct Inputs: Encodable {
            var names: [String: String]; var roles: [String: String]; var assignments: [String: Identity]
            var calendar: CalendarEventContext?; var participants: [String]; var people: [Person]
        }
        let manual = (speakerAttributions ?? [:]).filter { ["manual", "voice", "source", "identity"].contains($0.value.method) }
            .mapValues { Identity(name: $0.name, jobTitle: $0.jobTitle, employeeID: $0.employeeID) }
        let people = (participantContext ?? []).sorted {
            ($0.company, $0.employeeID, $0.invitee) < ($1.company, $1.employeeID, $1.invitee)
        }.map { Person(invitee: $0.invitee, company: $0.company, employeeID: $0.employeeID,
            name: $0.name, jobTitle: $0.jobTitle, email: $0.workEmail, aliases: ($0.aliases ?? []).sorted()) }
        let inputs = Inputs(names: speakerNames, roles: speakerRoles ?? [:], assignments: manual,
            calendar: calendarContext, participants: participants.sorted(), people: people)
        return Codec.hash(((try? Codec.encode(inputs)) ?? Data()) + ((try? Codec.encode(recordingContext)) ?? Data()))
    }
    var summaryNeedsIdentityRefresh: Bool {
        guard analysis != nil || importedSummary != nil, let basis = sourceMetadata?["summaryIdentityRevision"] else { return false }
        return basis != summaryIdentityRevision
    }
    func attribution(for segment: Segment) -> SpeakerAttribution? {
        TranscriptSpeakers.attribution(speakerAttributions?[segment.id], label: labelAttribution(segment.speaker))
    }
    internal func labelAttribution(_ label: String) -> SpeakerAttribution? {
        if let name = speakerNames[label], !name.isEmpty {
            return SpeakerAttribution(name: name, jobTitle: speakerRoles?[label], method: "manual")
        }
        return hasNamedSourceLabel(label) ? SpeakerAttribution(name: label, method: "transcript") : nil
    }
    func hasNamedSourceLabel(_ label: String) -> Bool {
        let words = NameAliases.normalise(label).split(separator: " ")
        let reserved = ["speaker", "voice", "them", "me", "remote", "system", "unknown", "unidentified", "participant"]
        let explicitDocumentName = sourceMetadata?["documentParserRevision"] != nil
        return (words.count >= 2 || (explicitDocumentName && !words.isEmpty))
            && !reserved.contains(String(words.first ?? "")) && !label.contains(where: \.isNumber)
    }
    /// Directory lookup candidates are identities, not proof of invitation.
    var directoryIdentityCandidates: [String] {
        var seen = Set<String>()
        let labels = orderedSpeakerLabels.filter(hasNamedSourceLabel)
        let confirmed = Set((speakerAttributions ?? [:]).values.filter { ["manual", "source"].contains($0.method) }.map(\.name)).sorted()
        return (participants + labels + speakerNames.values.sorted() + confirmed).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted
        }
    }
    internal var orderedSpeakerLabels: [String] {
        Set(segments.map(\.speaker)).union((cleanupOriginalSegments ?? []).map(\.speaker)).sorted()
    }
    func unknownSpeakerName(_ label: String) -> String {
        TranscriptSpeakers.fallbackName(label, index: orderedSpeakerLabels.firstIndex(of: label) ?? 0)
    }
    func speakerName(for segment: Segment) -> String { attribution(for: segment)?.name ?? unknownSpeakerName(segment.speaker) }
    var displaySpeakerNames: [String: String] {
        let speakers = TranscriptSpeakers(self)
        return Dictionary(uniqueKeysWithValues: segments.map { ($0.id, speakers.speaker(for: $0).name) })
    }
    var undetectedInvitees: [InvitedSpeakerStatus] {
        let detected = reconciledSpeakers
        var seen = Set<String>()
        let roster = participants.map { invitee in
            let person = participantContext?.first { $0.invitee == invitee }
            let name = person?.name ?? invitee.split(separator: "<").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? invitee
            return (invitee: invitee, person: person, name: name, aliases: Set(NameAliases.all(name: name, aliases: person?.aliases).map(NameAliases.normalise)))
        }
        let transcript = segments.map { " " + NameAliases.normalise($0.text) + " " }.joined(separator: " | ")
        return roster.compactMap { entry in
            let key = entry.person.map { $0.company + ":" + $0.employeeID } ?? entry.invitee
            guard !entry.name.isEmpty, seen.insert(key).inserted else { return nil }
            let identified = detected.contains { row in
                if let id = row.employeeID, let person = entry.person { return id == person.employeeID }
                let possible = roster.filter { $0.aliases.contains(NameAliases.normalise(row.name)) }
                return possible.count == 1 && possible[0].invitee == entry.invitee
            }
            guard !identified else { return nil }
            return InvitedSpeakerStatus(id: key, name: entry.name, role: entry.person?.jobTitle,
                mentioned: entry.aliases.contains { transcript.contains(" " + $0 + " ") })
        }
    }
    var reconciledSpeakerCount: Int {
        let speakers = TranscriptSpeakers(self)
        var directory = SpeakerRosterDirectory(participantContext ?? []), identities = Set<String>()
        for segment in segments {
            let speaker = speakers.speaker(for: segment)
            identities.insert(directory.match(speaker.attribution, label: segment.speaker).key)
        }
        return identities.count
    }
    var reconciledSpeakers: [ReconciledSpeaker] {
        let speakers = TranscriptSpeakers(self)
        var directory = SpeakerRosterDirectory(participantContext ?? [])
        var normalizedTranscript: String?
        func mentioned(_ values: [String]) -> Bool {
            if normalizedTranscript == nil {
                normalizedTranscript = segments.map { " " + NameAliases.normalise($0.text) + " " }.joined(separator: " | ")
            }
            return values.contains { normalizedTranscript!.contains(" " + $0 + " ") }
        }
        var rows: [ReconciledSpeaker] = [], rowIndex: [String: Int] = [:]
        for segment in segments {
            let (name, attribution) = speakers.speaker(for: segment)
            let (match, key) = directory.match(attribution, label: segment.speaker)
            let person = match.map { directory.people[$0] }
            let role = [attribution?.jobTitle, person?.jobTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            if let index = rowIndex[key] {
                rows[index].segmentIDs.append(segment.id)
                if rows[index].jobTitle?.isEmpty != false { rows[index].jobTitle = role }
                if let attribution {
                    let evidence = attribution.evidence.filter { !rows[index].evidence.contains($0) }
                    rows[index].evidence.append(contentsOf: evidence)
                    let source = attribution.method == "manual" ? "User assignment" : attribution.method == "transcript" ? "Transcript label" : attribution.method == "voice" ? "Voice match" : attribution.method == "source" ? "Confirmed microphone setup" : "AI inference"
                    if !rows[index].sources.contains(source) { rows[index].sources.append(source) }
                    rows[index].inferred = rows[index].inferred || ["analysis", "identity"].contains(attribution.method)
                }
                continue
            }
            var sources = [sourceMetadata?["documentSHA256"] != nil ? "Document transcript" : segment.speaker == "me unknown" ? "Unattributed speech" : "Voice detected"]
            if let attribution {
                if person.map({ participants.contains($0.invitee) }) == true || participants.contains(where: { NameAliases.mentions(name, in: $0) }) { sources.append("Meeting invite") }
                if person != nil { sources.append("BambooHR") }
                sources.append(attribution.method == "manual" ? "User assignment" : attribution.method == "transcript" ? "Transcript label" : attribution.method == "voice" ? "Voice match" : attribution.method == "source" ? "Confirmed microphone setup" : "AI inference")
                if mentioned(match.map { directory.aliases[$0] } ?? [NameAliases.normalise(name)]) { sources.append("Name mentioned") }
            }
            rowIndex[key] = rows.count
            rows.append(ReconciledSpeaker(id: key, label: segment.speaker, name: name,
                jobTitle: role, employeeID: attribution?.employeeID ?? person?.employeeID,
                segmentIDs: [segment.id], sources: sources, evidence: attribution?.evidence ?? [], inferred: ["analysis", "identity"].contains(attribution?.method ?? "")))
        }
        return rows
    }
}

/// Shared grouping for the detail header count and the evidence-rich Speakers tab.
private struct SpeakerRosterDirectory {
    let people: [ParticipantIdentity]
    private(set) var aliases: [[String]] = []
    private var byAlias: [String: [Int]] = [:], byID: [String: [Int]] = [:]
    private var matches: [String: (index: Int?, key: String)] = [:]

    init(_ context: [ParticipantIdentity]) {
        var seen = Set<String>()
        people = context.filter { seen.insert($0.company + ":" + $0.employeeID).inserted }
        for (index, person) in people.enumerated() {
            let values = Array(Set(NameAliases.all(name: person.name, aliases: person.aliases).map(NameAliases.normalise)))
            aliases.append(values)
            for value in values { byAlias[value, default: []].append(index) }
            byID[person.employeeID, default: []].append(index)
        }
    }

    mutating func match(_ attribution: SpeakerAttribution?, label: String) -> (index: Int?, key: String) {
        guard let attribution else { return (nil, "voice:" + label) }
        let lookup = attribution.employeeID.map { "id:" + $0 } ?? "name:" + attribution.name
        if let cached = matches[lookup] { return cached }
        let name = NameAliases.normalise(attribution.name)
        let candidates = attribution.employeeID.map { byID[$0] ?? [] } ?? byAlias[name] ?? []
        let index = candidates.count == 1 ? candidates.first : nil
        let key = "person:" + (attribution.employeeID ?? index.map { people[$0].employeeID } ?? name)
        matches[lookup] = (index, key)
        return (index, key)
    }
}

/// Applies validated, passage-scoped identity inferences without changing acoustic labels or utterances.
public enum SpeakerReconciliation {
    public static func applying(_ revision: AnalysisRevision, to meeting: Meeting) -> Meeting {
        var result = meeting
        // User corrections survive regeneration; previous AI assignments are replaced, not accumulated.
        var assignments = (meeting.speakerAttributions ?? [:]).filter { ["manual", "voice", "source", "identity"].contains($0.value.method) }
        var seenPeople = Set<String>()
        let people = (meeting.participantContext ?? []).filter { seenPeople.insert($0.company + ":" + $0.employeeID).inserted }
        let segments = Dictionary(uniqueKeysWithValues: meeting.segments.map { ($0.id, $0) })
        var proposed: [String: [SpeakerAttribution]] = [:]
        for candidate in revision.analysis.speakerCandidates ?? [] {
            guard let confidence = candidate.confidence, confidence >= 0.85, confidence <= 1,
                  let ids = candidate.segmentIDs, !ids.isEmpty,
                  let basis = candidate.basis, basis.contains("self_introduction") || basis.contains("direct_address_response") else { continue }
            let matches = people.filter { person in NameAliases.all(name: person.name, aliases: person.aliases).contains { NameAliases.normalise($0) == NameAliases.normalise(candidate.name) } }
            guard matches.count <= 1 else { continue }
            let person = matches.first
            // Without a directory match, only an unambiguous full invited name or a self-introduction is eligible.
            let invited = meeting.participants.map { $0.split(separator: "<").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? $0 }
                .filter { NameAliases.normalise($0) == NameAliases.normalise(candidate.name) }
            guard person != nil || invited.count == 1 || (basis.contains("self_introduction") && candidate.name.split(separator: " ").count > 1) else { continue }
            let aliases = (person.map { NameAliases.all(name: $0.name, aliases: $0.aliases) } ?? [candidate.name]).filter { alias in
                // Even a canonical candidate cannot make a shared nickname unique evidence.
                people.filter { NameAliases.all(name: $0.name, aliases: $0.aliases).contains { NameAliases.normalise($0) == NameAliases.normalise(alias) } }.count <= 1
            }
            func anchored(_ segment: Segment) -> Bool {
                let selfIntro = basis.contains("self_introduction") && candidate.evidence.contains { evidence in
                    guard evidence.segmentID == segment.id else { return false }
                    let text = NameAliases.normalise(evidence.quote)
                    return aliases.contains { alias in
                        let name = NameAliases.normalise(alias)
                        return ["i m " + name, "i am " + name, "my name is " + name, "this is " + name, name + " here"].contains { (" " + text + " ").contains(" " + $0 + " ") }
                    }
                }
                let index = meeting.segments.firstIndex { $0.id == segment.id }!
                let prior = index > 0 ? meeting.segments[index - 1] : nil
                let addressed = basis.contains("direct_address_response") && prior.map { prior in
                    prior.speaker != segment.speaker && candidate.evidence.contains { evidence in
                        guard evidence.segmentID == prior.id else { return false }
                        let text = NameAliases.normalise(prior.text)
                        let question = prior.text.contains("?") || ["can", "could", "would", "will", "what", "how", "why"].contains { NameAliases.mentions($0, in: prior.text) }
                        let direct = aliases.contains { alias in
                            let name = NameAliases.normalise(alias)
                            return text.hasPrefix(name + " ") || text.hasSuffix(" " + name) || ["can", "could", "would", "will"].contains { text.contains(" " + name + " " + $0 + " ") }
                        }
                        return question && direct && aliases.contains { NameAliases.mentions($0, in: evidence.quote) }
                    } && candidate.evidence.contains { $0.segmentID == segment.id }
                } == true
                return selfIntro || addressed
            }
            let own = meeting.segments.filter { $0.speaker == candidate.label }
            let anchors = Set(own.filter(anchored).map(\.id))
            let separated = candidate.label.hasPrefix("them ") || candidate.label.hasPrefix("speaker ")
                || (candidate.label.hasPrefix("me ") && candidate.label != "me unknown")
            let competing = (revision.analysis.speakerCandidates ?? []).contains { other in
                guard other.label == candidate.label else { return false }
                if let person { return !NameAliases.all(name: person.name, aliases: person.aliases).contains { NameAliases.normalise($0) == NameAliases.normalise(other.name) } }
                return NameAliases.normalise(other.name) != NameAliases.normalise(candidate.name)
            }
            for id in ids {
                guard let segment = segments[id], segment.speaker == candidate.label, assignments[id] == nil,
                      meeting.speakerNames[segment.speaker]?.isEmpty != false, !meeting.hasNamedSourceLabel(segment.speaker) else { continue }
                guard anchors.contains(id) || (separated && !competing && !anchors.isEmpty && basis.contains("voice_consistency")) else { continue }
                proposed[id, default: []].append(SpeakerAttribution(name: person?.name ?? invited.first ?? candidate.name,
                    jobTitle: person?.jobTitle, employeeID: person?.employeeID, method: "analysis", confidence: confidence,
                    basis: basis, evidence: candidate.evidence, analysisRevision: revision.id))
            }
        }
        for (id, values) in proposed {
            let names = Set(values.map { NameAliases.normalise($0.name) })
            if names.count == 1 { assignments[id] = values.max { ($0.confidence ?? 0) < ($1.confidence ?? 0) } }
        }
        result.speakerAttributions = assignments.isEmpty ? nil : assignments
        return result
    }
}
