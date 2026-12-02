import Foundation
import JottieModels

/// Invitation suggestions and directory autocomplete never assign a speaker automatically.
public struct SpeakerChoice: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var jobTitle: String?
    public var employeeID: String?
    public var email: String?

    public static func calendarCandidates(for meeting: Meeting, people: [DirectoryPerson], query: String = "", lookup: PeopleDirectory.Lookup? = nil) -> [SpeakerChoice] {
        let invitees = (meeting.calendarContext?.invitees ?? []) + meeting.participants
        let matches = (lookup ?? PeopleDirectory.Lookup(people)).match(invitees, company: "", syncedAt: Date())
        var seen = Set<String>()
        let choices: [SpeakerChoice] = invitees.compactMap { invitee in
            let match = matches.first { $0.invitee == invitee }
            let parts = invitee.split(separator: "<", maxSplits: 1).map(String.init)
            let rawName = (parts.first ?? invitee).trimmingCharacters(in: .whitespacesAndNewlines)
            let email = invitee.contains("@") ? (parts.last ?? invitee).replacingOccurrences(of: ">", with: "")
                .replacingOccurrences(of: "mailto:", with: "").trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let name = match?.name ?? (rawName.isEmpty || rawName.contains("@") ? email ?? invitee : rawName)
            let key = match.map { "employee:" + $0.employeeID } ?? "invitee:" + (email?.lowercased() ?? NameAliases.normalise(name))
            guard !name.isEmpty, seen.insert(key).inserted else { return nil }
            return SpeakerChoice(id: key, name: name, jobTitle: match?.jobTitle, employeeID: match?.employeeID,
                email: match?.workEmail ?? email)
        }
        let needle = NameAliases.normalise(query)
        return choices.filter { choice in
            let aliases = people.first { $0.id == choice.employeeID }?.aliases
            return needle.isEmpty || (NameAliases.all(name: choice.name, aliases: aliases) + [choice.email ?? "", choice.jobTitle ?? ""])
                .contains { NameAliases.normalise($0).contains(needle) }
        }
    }

    public static func directoryMatches(_ query: String, people: [DirectoryPerson]) -> [SpeakerChoice] {
        let needle = NameAliases.normalise(query)
        guard !needle.isEmpty else { return [] }
        return people.filter { person in
            let values = NameAliases.all(name: person.name, aliases: person.aliases) + [person.workEmail ?? "", person.jobTitle ?? ""]
            return values.contains { NameAliases.normalise($0).contains(needle) }
        }.sorted { lhs, rhs in
            let left = NameAliases.normalise(lhs.name).hasPrefix(needle)
            let right = NameAliases.normalise(rhs.name).hasPrefix(needle)
            if left != right { return left }
            if lhs.name != rhs.name { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return lhs.id < rhs.id
        }.map { SpeakerChoice(id: "employee:" + $0.id, name: $0.name, jobTitle: $0.jobTitle,
            employeeID: $0.id, email: $0.workEmail) }
    }
}

/// Prepared once per directory revision, rather than per keystroke/view getter.
public struct SpeakerChoiceIndex: Sendable {
    private struct Entry: Sendable {
        var choice: SpeakerChoice
        var name: String
        var terms: [String]
    }
    private var people: [DirectoryPerson]
    private var lookup: PeopleDirectory.Lookup
    private var entries: [Entry]
    public init(people: [DirectoryPerson] = []) {
        self.people = people; lookup = PeopleDirectory.Lookup(people)
        entries = people.map { person in
            Entry(choice: SpeakerChoice(id: "employee:" + person.id, name: person.name, jobTitle: person.jobTitle,
                employeeID: person.id, email: person.workEmail), name: NameAliases.normalise(person.name),
                terms: (NameAliases.all(name: person.name, aliases: person.aliases) + [person.workEmail ?? "", person.jobTitle ?? ""]).map(NameAliases.normalise))
        }
    }
    public func calendarCandidates(for meeting: Meeting, query: String) -> [SpeakerChoice] {
        SpeakerChoice.calendarCandidates(for: meeting, people: people, query: query, lookup: lookup)
    }
    public func directoryMatches(_ query: String) -> [SpeakerChoice] {
        let needle = NameAliases.normalise(query)
        guard !needle.isEmpty else { return [] }
        return entries.filter { $0.terms.contains { $0.contains(needle) } }.sorted {
            let a = $0.name.hasPrefix(needle), b = $1.name.hasPrefix(needle)
            if a != b { return a }
            if $0.choice.name != $1.choice.name { return $0.choice.name.localizedStandardCompare($1.choice.name) == .orderedAscending }
            return $0.choice.id < $1.choice.id
        }.map(\.choice)
    }
}
