import Foundation
import JottieModels
import JottieLibrary

public protocol TeamsTokenProvider: Sendable {
    func teamsToken(accountID: String, tenantID: String) async throws -> String
}

public protocol TeamsAnnouncing: Sendable {
    func announce(target: TeamsMeetingTarget, settings: LibrarySettings,
                  maySend: @escaping @Sendable () async -> Bool) async -> TeamsAnnouncementStatus
}

public actor TeamsAnnouncer: TeamsAnnouncing {
    private let tokens: any TeamsTokenProvider
    private let transport: any GraphTransport
    private let ledger: TeamsNoticeLedger
    private let now: @Sendable () -> Date
    public init(tokens: any TeamsTokenProvider, ledger: TeamsNoticeLedger,
                transport: any GraphTransport = URLGraphTransport(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.tokens = tokens; self.ledger = ledger; self.transport = transport; self.now = now
    }
    private struct Meetings: Decodable {
        struct OnlineMeeting: Decodable {
            struct Chat: Decodable { var threadId: String? }
            var joinWebUrl: String
            var chatInfo: Chat?
        }
        var value: [OnlineMeeting]
        var nextLink: String?
        enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink" }
    }
    private struct Message: Decodable { var id: String }

    public func announce(target: TeamsMeetingTarget, settings: LibrarySettings,
                         maySend: @escaping @Sendable () async -> Bool = { true }) async -> TeamsAnnouncementStatus {
        guard settings.teamsAnnouncement.enabled, settings.teamsAnnouncement.isValid else {
            return .notSent("Enable announcements and save a valid message in Settings → Integrations → Microsoft.")
        }
        guard !settings.teamsAnnouncement.accountID.isEmpty else {
            return .notSent("Connect your Microsoft account for Teams notices in Settings → Integrations → Microsoft.")
        }
        guard let joinURL = TeamsMeetingTarget.validatedJoinURL(target.joinURL), target.isCurrent(at: now()) else {
            return .notSent("No current Teams invitation could be confirmed.")
        }
        var token: String
        var chatID: String
        do {
            try Task.checkCancellation()
            guard await maySend() else { return .notSent("Recording or announcement settings changed.") }
            token = try await tokens.teamsToken(accountID: settings.teamsAnnouncement.accountID, tenantID: settings.microsoftTenantID)
            var url = URLComponents(string: "https://graph.microsoft.com/v1.0/me/onlineMeetings")!
            url.queryItems = [URLQueryItem(name: "$filter", value: "JoinWebUrl eq '\(joinURL.replacingOccurrences(of: "'", with: "''"))'")]
            let (data, response) = try await transport.send(request(url.url!, token: token))
            guard response.statusCode == 200 else { return .notSent(reason(response.statusCode)) }
            let meetings = try JSONDecoder().decode(Meetings.self, from: data)
            guard meetings.nextLink == nil, meetings.value.count == 1,
                  let meeting = meetings.value.first,
                  TeamsMeetingTarget.validatedJoinURL(meeting.joinWebUrl) == joinURL,
                  let thread = meeting.chatInfo?.threadId, !thread.isEmpty, thread.utf8.count <= 2_000 else {
                return .notSent("The invitation did not resolve to one accessible Teams meeting chat.")
            }
            chatID = thread
            try Task.checkCancellation()
        } catch {
            return .notSent(Task.isCancelled ? "Recording ended before a notice was sent." : "Microsoft access or meeting lookup failed. Reconnect Teams notices in Settings, or copy the notice.")
        }

        // Recurring meetings reuse their chat; every scheduled occurrence gets its own notice.
        let key = Codec.hash("teams-notice-v1\n\(settings.microsoftTenantID)\n\(settings.teamsAnnouncement.accountID)\n\(chatID)\n\(target.start.timeIntervalSince1970.rounded(.down))")
        let attempt: String
        do {
            switch try await ledger.claim(key) {
            case .sent: return .alreadySent
            case .uncertain: return .uncertain
            case .reserved(let value): attempt = value
            }
        } catch { return .notSent("Jottie could not save the notice reservation. Copy the notice to send it manually.") }

        // From this point on, any unknown result must retain its reservation.
        // A cancellation/timeout after POST may still have created a message.
        do {
            let permitted = await maySend()
            guard permitted, !Task.isCancelled, target.isCurrent(at: now()) else {
                try await ledger.release(key, attempt: attempt)
                return .notSent("Recording or announcement settings changed before the notice was sent.")
            }
            let encodedChat = chatID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
            var post = request(URL(string: "https://graph.microsoft.com/v1.0/chats/\(encodedChat)/messages")!, token: token)
            post.httpMethod = "POST"
            post.setValue("application/json", forHTTPHeaderField: "Content-Type")
            post.httpBody = try JSONSerialization.data(withJSONObject: ["body": ["contentType": "text", "content": settings.teamsAnnouncement.message]])
            let (data, response) = try await transport.send(post)
            if [400, 401, 403, 404, 405, 413, 415, 422, 429].contains(response.statusCode) {
                try await ledger.release(key, attempt: attempt)
                return .notSent(reason(response.statusCode))
            }
            guard response.statusCode == 201 else { return .uncertain }
            let message = try JSONDecoder().decode(Message.self, from: data)
            guard !message.id.isEmpty else { return .uncertain }
            try await ledger.markSent(key, attempt: attempt, messageID: message.id)
            return .sent
        } catch { return .uncertain }
    }
    private func request(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20; request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }
    private func reason(_ status: Int) -> String {
        switch status {
        case 401: "Microsoft sign-in needs renewing. Reconnect Teams notices in Settings."
        case 403: "Microsoft denied access. Check Teams permissions, chat membership and your organisation’s policies."
        case 404: "The meeting chat could not be found or is unavailable to this account."
        case 429: "Microsoft is limiting requests. Copy the notice to send it manually."
        default: "Microsoft could not complete the request. Copy the notice to send it manually."
        }
    }
}
