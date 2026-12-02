import Foundation

public struct GoogleMeetAnnouncementSettings: Codable, Sendable, Equatable {
    public static let defaultMessage = TeamsAnnouncementSettings.defaultMessage
    public static let messageLimit = 2_000
    public var enabled = false
    public var message = defaultMessage
    public init() {}
    public var isValid: Bool {
        message.count <= Self.messageLimit && (!enabled || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

public struct GoogleMeetTarget: Codable, Sendable, Equatable {
    public var joinURL: String
    public var start: Date?
    public var end: Date?
    public var calendarID: String?
    public init(joinURL: String, start: Date, end: Date, calendarID: String = "") {
        self.joinURL = joinURL; self.start = start; self.end = end; self.calendarID = calendarID
    }
    public init?(instantLink: String) {
        guard let url = Self.validatedJoinURL(instantLink.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.joinURL = url
    }
    public var noticeKey: String {
        let url = Self.validatedJoinURL(joinURL) ?? ""
        if let start { return Codec.hash("google-meet-notice-v1\n\(url)\n\(start.timeIntervalSince1970.rounded(.down))") }
        return Codec.hash("google-meet-instant-v1\n\(url)")
    }
    public func isCurrent(at date: Date) -> Bool {
        guard let start, let end else { return start == nil && end == nil && calendarID == nil }
        return calendarID != nil && start.timeIntervalSince1970.isFinite && end.timeIntervalSince1970.isFinite
            && start < end && start <= date.addingTimeInterval(120) && end >= date
    }
    /// Strip account-selection parameters so the invitation and the joined tab match.
    /// Nicknames, redirects, lookalike domains and non-meeting Meet pages are excluded.
    public static func validatedJoinURL(_ value: String) -> String? {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "meet.google.com", url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil,
              url.path.range(of: #"^/[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil
        else { return nil }
        return "https://meet.google.com" + url.path
    }
    public static func uniqueJoinURL(in fields: [String]) -> String? {
        let regex = try! NSRegularExpression(pattern: #"https://meet\.google\.com/[^\s<>"']+"#, options: .caseInsensitive)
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

/// Short-lived local permission to prepare a notice, refreshed by the recorder.
/// Contains no audio, transcripts, invitees or credentials.
public struct GoogleMeetRecordingSnapshot: Codable, Sendable {
    public var sessionID: String
    public var processID: Int32
    public var updatedAt: Date
    public var paused: Bool
    public var target: GoogleMeetTarget
    public var announcement: GoogleMeetAnnouncementSettings
    public var selectedCalendarIDs: [String]
    public init(sessionID: String, processID: Int32, updatedAt: Date, paused: Bool,
                target: GoogleMeetTarget, announcement: GoogleMeetAnnouncementSettings, selectedCalendarIDs: [String]) {
        self.sessionID = sessionID; self.processID = processID; self.updatedAt = updatedAt; self.paused = paused
        self.target = target; self.announcement = announcement; self.selectedCalendarIDs = selectedCalendarIDs
    }
}

public struct GoogleMeetNoticePresentation: Sendable, Equatable {
    public var status: String
    public var message: String
    public init(status: String, message: String) { self.status = status; self.message = message }
    public var label: String {
        switch status {
        case "needs-link": "Instant Google Meet? Link the joined call to send the recording notice."
        case "waiting": "Google Meet notice: waiting for the browser companion in the matching call."
        case "sending": "Sending recording notice to Google Meet…"
        case "sent": "Recording notice sent to Google Meet."
        case "uncertain": "Google Meet notice delivery is uncertain. Check the chat before sending manually; Jottie will not resend automatically."
        case "blocked": "Google Meet notice could not be sent automatically. Copy the notice to the meeting chat."
        case "manual": "Google Meet notice copied. Automatic posting is stopped for this recording."
        default: "Google Meet notice not sent. " + status
        }
    }
    public var canCopy: Bool { status != "sent" && status != "sending" }
    public var canLink: Bool { status == "needs-link" }
}
