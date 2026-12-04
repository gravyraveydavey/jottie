import Foundation

/// Resolves the same speaker for the transcript, a summary prompt, and an MCP
/// page. Numbering includes original labels retained after transcript editing.
public struct TranscriptSpeakers: Sendable {
    private let assignments: [String: SpeakerAttribution]
    private let namedLabels: [String: SpeakerAttribution]
    private let unknownLabels: [String: String]

    public init(_ meeting: Meeting) {
        assignments = meeting.speakerAttributions ?? [:]
        var named: [String: SpeakerAttribution] = [:], unknown: [String: String] = [:]
        for (index, label) in meeting.orderedSpeakerLabels.enumerated() {
            named[label] = meeting.labelAttribution(label)
            unknown[label] = Self.fallbackName(label, index: index)
        }
        namedLabels = named
        unknownLabels = unknown
    }

    static func fallbackName(_ label: String, index: Int) -> String {
        if label == "me unknown" { return "Unattributed microphone speech" }
        return "Speaker \(index + 1)" + (label == "me" ? " (you)" : "")
    }

    func unknownName(_ label: String) -> String { unknownLabels[label] ?? Self.fallbackName(label, index: 0) }

    public func speaker(for segment: Segment) -> (name: String, attribution: SpeakerAttribution?) {
        let attribution = Self.attribution(assignments[segment.id], label: namedLabels[segment.speaker])
        return (attribution?.name ?? unknownName(segment.speaker), attribution)
    }

    static func attribution(_ passage: SpeakerAttribution?, label: @autoclosure () -> SpeakerAttribution?) -> SpeakerAttribution? {
        if let passage, passage.method == "manual" { return passage.name.isEmpty ? nil : passage }
        return label() ?? passage.flatMap { $0.name.isEmpty ? nil : $0 }
    }
}
