import Foundation

public struct TeamsAnnouncementSettings: Codable, Sendable, Equatable {
    public static let defaultMessage = "👋 Jottie: I’m recording this meeting for transcription. Audio transcription runs locally on my device."
    public static let messageLimit = 2_000
    public var enabled = false
    public var message = defaultMessage
    /// The account explicitly connected for chat notices, independent of folder publication.
    public var accountID = ""
    public init() {}
    public var isValid: Bool {
        message.count <= Self.messageLimit && (!enabled || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

public struct TeamsMeetingTarget: Sendable, Equatable {
    public let joinURL: String
    public let start: Date
    public let end: Date
    public let calendarID: String
    public init(joinURL: String, start: Date, end: Date, calendarID: String = "") {
        self.joinURL = joinURL; self.start = start; self.end = end; self.calendarID = calendarID
    }
    public func isCurrent(at date: Date) -> Bool {
        start.timeIntervalSince1970.isFinite && end.timeIntervalSince1970.isFinite
            && start <= end && start <= date.addingTimeInterval(120) && end >= date.addingTimeInterval(-120)
    }
    public static func validatedJoinURL(_ value: String) -> String? {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https",
              ["teams.microsoft.com", "teams.cloud.microsoft"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              url.path.hasPrefix("/l/meetup-join/") || url.path.hasPrefix("/meet/") else { return nil }
        return url.absoluteString
    }
    /// Invitations often put the join link only in their notes. Multiple distinct links
    /// are ambiguous: never choose a chat merely because it was the first link found.
    public static func uniqueJoinURL(in fields: [String]) -> String? {
        let pattern = #"https://(?:teams\.microsoft\.com|teams\.cloud\.microsoft)/(?:l/meetup-join/|meet/)[^\s<>"']+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        var urls = Set<String>()
        for field in fields {
            let text = field.replacingOccurrences(of: "&amp;", with: "&")
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text),
                      let url = validatedJoinURL(String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ").,;"))) else { continue }
                urls.insert(url)
            }
        }
        return urls.count == 1 ? urls.first : nil
    }
}

public enum TeamsAnnouncementStatus: Sendable, Equatable {
    case waiting, sending, sent, alreadySent, uncertain
    case notSent(String)

    public var label: String {
        switch self {
        case .waiting: "Teams notice: waiting for Teams microphone activity."
        case .sending: "Sending recording notice to Teams…"
        case .sent: "Recording notice sent to Teams."
        case .alreadySent: "A recording notice was already sent for this meeting."
        case .uncertain: "Teams notice delivery is uncertain. Check the meeting chat before sending manually; Jottie will not resend automatically."
        case .notSent(let reason): "Teams notice not sent. " + reason
        }
    }
    public var canCopy: Bool {
        switch self {
        case .waiting, .notSent, .uncertain: true
        default: false
        }
    }
}

public struct TeamsAnnouncementPresentation: Sendable, Equatable {
    public var status: TeamsAnnouncementStatus
    public var message: String
    public init(status: TeamsAnnouncementStatus, message: String) {
        self.status = status; self.message = message
    }
}
