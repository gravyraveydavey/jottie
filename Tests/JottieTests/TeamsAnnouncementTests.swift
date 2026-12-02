import Foundation
import Testing
import JottieModels
import JottieLibrary
import JottieKnowledge

private let noticeTime = Date(timeIntervalSince1970: 1_800_000_000)
private let noticeURL = "https://teams.microsoft.com/l/meetup-join/19%3ameeting_synthetic%40thread.v2/0?context=%7B%22Tid%22%3A%22synthetic%22%7D"
private func noticeTarget(at time: Date = noticeTime) -> TeamsMeetingTarget {
    TeamsMeetingTarget(joinURL: noticeURL, start: time, end: time.addingTimeInterval(3600))
}
private func noticeSettings() -> LibrarySettings {
    var settings = LibrarySettings()
    settings.microsoftClientID = "client"; settings.microsoftTenantID = "tenant"
    settings.teamsAnnouncement.enabled = true; settings.teamsAnnouncement.accountID = "account"
    return settings
}
private func noticeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("jottie-teams-test-\(UUID())")
}
private actor NoticeTokens: TeamsTokenProvider {
    var calls = 0
    func teamsToken(accountID: String, tenantID: String) throws -> String {
        calls += 1
        guard accountID == "account", tenantID == "tenant" else { throw JottieError.invalid("Account mismatch") }
        return "synthetic-teams-token"
    }
}
private actor NoticeGraph: GraphTransport {
    var requests: [URLRequest] = []
    var getStatus = 200
    var postStatus: Int
    var throwOnPost: Bool
    var malformedPost: Bool
    var meetingCount: Int
    var returnedURL: String
    var thread: String?
    init(postStatus: Int = 201, throwOnPost: Bool = false, malformedPost: Bool = false,
         meetingCount: Int = 1, returnedURL: String = noticeURL, thread: String? = "19:synthetic@thread.v2") {
        self.postStatus = postStatus; self.throwOnPost = throwOnPost; self.malformedPost = malformedPost
        self.meetingCount = meetingCount; self.returnedURL = returnedURL; self.thread = thread
    }
    func allowPost() { postStatus = 201 }
    var posts: [URLRequest] { requests.filter { $0.httpMethod == "POST" } }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        await Task.yield()
        let status: Int, object: [String: Any]
        if request.httpMethod == "POST" {
            if throwOnPost { throw URLError(.timedOut) }
            status = postStatus; object = malformedPost ? [:] : ["id": "synthetic-message"]
        } else {
            status = getStatus
            var meeting: [String: Any] = ["joinWebUrl": returnedURL]
            if let thread { meeting["chatInfo"] = ["threadId": thread] }
            object = ["value": Array(repeating: meeting, count: meetingCount)]
        }
        return (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Test func teamsNoticeSettingsMigrateValidateAndKeepCustomMessage() async throws {
    let old = try Codec.decode(LibrarySettings.self, from: Data(#"{"schemaVersion":1}"#.utf8))
    #expect(!old.teamsAnnouncement.enabled && old.teamsAnnouncement.accountID.isEmpty)
    #expect(old.teamsAnnouncement.message == TeamsAnnouncementSettings.defaultMessage)
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(root: root)
    var settings = noticeSettings()
    settings.teamsAnnouncement.message = "👋 Jottie is recording this meeting.\nPlease let me know if you have questions."
    // A new tenant/client requires an explicit connection after saving its IDs.
    try await store.saveSettings(settings)
    #expect(try await store.settings().teamsAnnouncement.accountID.isEmpty)
    try await store.saveSettings(settings)
    #expect(try await LibraryStore(root: root).settings() == settings)
    settings.teamsAnnouncement.message = " \n "
    await #expect(throws: JottieError.self) { try await store.saveSettings(settings) }
    settings.teamsAnnouncement.message = String(repeating: "x", count: TeamsAnnouncementSettings.messageLimit + 1)
    await #expect(throws: JottieError.self) { try await store.saveSettings(settings) }
    settings = try await store.settings(); settings.microsoftTenantID = "another-tenant"
    try await store.saveSettings(settings)
    #expect(try await store.settings().teamsAnnouncement.accountID.isEmpty)
}

@Test func teamsNoticeUsesExactCustomPlainTextAndSurvivesRestartAndIndexRebuild() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), tokens = NoticeTokens()
    var settings = noticeSettings()
    settings.teamsAnnouncement.message = "👋 <b>Jottie</b>\nRecording for local transcription & notes."
    let announcer = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    #expect(await announcer.announce(target: noticeTarget(), settings: settings) == .sent)
    #expect(await announcer.announce(target: noticeTarget(), settings: settings) == .alreadySent)
    try await LibraryStore(root: root).rebuildIndex()
    let reopened = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    settings.teamsAnnouncement.message = "A changed message must not announce the same occurrence again."
    #expect(await reopened.announce(target: noticeTarget(), settings: settings) == .alreadySent)
    let posts = await graph.posts
    #expect(posts.count == 1)
    let post = try #require(posts.first)
    #expect(post.url?.path.removingPercentEncoding == "/v1.0/chats/19:synthetic@thread.v2/messages")
    let postData = try #require(post.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: postData) as? [String: [String: String]])
    #expect(body["body"]?["contentType"] == "text")
    #expect(body["body"]?["content"] == "👋 <b>Jottie</b>\nRecording for local transcription & notes.")
    let requests = await graph.requests
    #expect(requests.allSatisfy { $0.url?.host == "graph.microsoft.com" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-teams-token" })
    let lookup = try #require(requests.first?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
    #expect(lookup.queryItems?.first?.value == "JoinWebUrl eq '\(noticeURL)'")
}

@Test func teamsNoticeAnnouncesEachRecurringOccurrence() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), tokens = NoticeTokens()
    for week in 0..<2 {
        let time = noticeTime.addingTimeInterval(Double(week) * 7 * 86400)
        let announcer = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { time })
        #expect(await announcer.announce(target: noticeTarget(at: time), settings: noticeSettings()) == .sent)
    }
    #expect(await graph.posts.count == 2)
}

@Test func teamsNoticeConcurrentSendersReserveOnlyOnePost() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), tokens = NoticeTokens()
    let first = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    let second = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    async let a = first.announce(target: noticeTarget(), settings: noticeSettings())
    async let b = second.announce(target: noticeTarget(), settings: noticeSettings())
    let results = await [a, b]
    #expect(results.contains(.sent))
    #expect(await graph.posts.count == 1)
}

@Test(arguments: [0, 2]) func teamsNoticeRejectsAmbiguousOrMissingMeetings(count: Int) async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(meetingCount: count)
    let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    let status = await announcer.announce(target: noticeTarget(), settings: noticeSettings())
    guard case .notSent = status else { Issue.record("Unexpected notice result: \(status)"); return }
    #expect(await graph.posts.isEmpty)
}

@Test func teamsNoticeRejectsMismatchedMeetingAndMissingChat() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    for graph in [NoticeGraph(returnedURL: "https://teams.microsoft.com/meet/another"), NoticeGraph(thread: nil)] {
        let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
        let status = await announcer.announce(target: noticeTarget(), settings: noticeSettings())
        guard case .notSent = status else { Issue.record("Unexpected notice result: \(status)"); return }
        #expect(await graph.posts.isEmpty)
    }
}

@Test func teamsNoticeDoesNoNetworkingWithoutOptInAccountValidMessageAndCurrentMeeting() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), tokens = NoticeTokens()
    let announcer = TeamsAnnouncer(tokens: tokens, ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    var off = noticeSettings(); off.teamsAnnouncement.enabled = false
    var noAccount = noticeSettings(); noAccount.teamsAnnouncement.accountID = ""
    var empty = noticeSettings(); empty.teamsAnnouncement.message = "\n "
    for settings in [off, noAccount, empty] {
        _ = await announcer.announce(target: noticeTarget(), settings: settings)
    }
    _ = await announcer.announce(target: noticeTarget(at: noticeTime.addingTimeInterval(-7200)), settings: noticeSettings())
    _ = await announcer.announce(target: noticeTarget(at: noticeTime.addingTimeInterval(3600)), settings: noticeSettings())
    _ = await announcer.announce(target: TeamsMeetingTarget(joinURL: "https://example.test/meet/1", start: noticeTime, end: noticeTime), settings: noticeSettings())
    #expect(await graph.requests.isEmpty)
    #expect(await tokens.calls == 0)
}

@Test(arguments: [400, 401, 403, 404, 429]) func teamsNoticeDefiniteRejectionAllowsLaterAttempt(status: Int) async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(postStatus: status)
    let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    let first = await announcer.announce(target: noticeTarget(), settings: noticeSettings())
    guard case .notSent = first else { Issue.record("Unexpected notice result: \(first)"); return }
    await graph.allowPost()
    #expect(await announcer.announce(target: noticeTarget(), settings: noticeSettings()) == .sent)
    #expect(await graph.posts.count == 2)
}

@Test(arguments: [302, 408, 500, 503]) func teamsNoticeUnknownHTTPResultsNeverAutomaticallyResend(status: Int) async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(postStatus: status)
    let first = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    #expect(await first.announce(target: noticeTarget(), settings: noticeSettings()) == .uncertain)
    let reopened = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    #expect(await reopened.announce(target: noticeTarget(), settings: noticeSettings()) == .uncertain)
    #expect(await graph.posts.count == 1)
}

@Test func teamsNoticeTimeoutOrMalformedSuccessNeverResends() async throws {
    for graph in [NoticeGraph(throwOnPost: true), NoticeGraph(malformedPost: true)] {
        let root = noticeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
        #expect(await announcer.announce(target: noticeTarget(), settings: noticeSettings()) == .uncertain)
        #expect(await announcer.announce(target: noticeTarget(), settings: noticeSettings()) == .uncertain)
        #expect(await graph.posts.count == 1)
    }
}

private actor NoticeSendPermission {
    private var count = 0
    func allowed() -> Bool { count += 1; return count == 1 }
    func shouldCancel() -> Bool { count += 1; return count == 2 }
}

@Test func teamsNoticeCancellationDuringFinalPermissionCheckDoesNotPost() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), permission = NoticeSendPermission()
    let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    let task = Task {
        await announcer.announce(target: noticeTarget(), settings: noticeSettings(), maySend: {
            if await permission.shouldCancel() { withUnsafeCurrentTask { $0?.cancel() } }
            return true
        })
    }
    _ = await task.value
    #expect(await graph.posts.isEmpty)
    #expect(await announcer.announce(target: noticeTarget(), settings: noticeSettings()) == .sent)
}
@Test func teamsNoticeRechecksRecordingBeforePostingAndReleasesUnusedReservation() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let graph = NoticeGraph(), permission = NoticeSendPermission()
    let announcer = TeamsAnnouncer(tokens: NoticeTokens(), ledger: try TeamsNoticeLedger(root: root), transport: graph, now: { noticeTime })
    _ = await announcer.announce(target: noticeTarget(), settings: noticeSettings(), maySend: { await permission.allowed() })
    #expect(await graph.posts.isEmpty)
    #expect(await announcer.announce(target: noticeTarget(), settings: noticeSettings()) == .sent)
}

@Test func teamsNoticeLedgerKeepsAbandonedReservationAndRejectsAnotherOwnersRelease() async throws {
    let root = noticeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try TeamsNoticeLedger(root: root)
    guard case .reserved(let attempt) = try await ledger.claim("occurrence") else { Issue.record("Reservation missing"); return }
    try await ledger.release("occurrence", attempt: "another-process")
    #expect(try await TeamsNoticeLedger(root: root).claim("occurrence") == .uncertain)
    try await ledger.markSent("occurrence", attempt: attempt, messageID: "message")
    #expect(try await TeamsNoticeLedger(root: root).claim("occurrence") == .sent)
}

@Test func teamsInvitationLinksAreExtractedWithoutChoosingBetweenMeetings() {
    #expect(TeamsMeetingTarget.uniqueJoinURL(in: ["Join:\n\(noticeURL)", noticeURL]) == noticeURL)
    #expect(TeamsMeetingTarget.uniqueJoinURL(in: ["Join (https://teams.microsoft.com/meet/123?p=abc&extra=def). "]) == "https://teams.microsoft.com/meet/123?p=abc&extra=def")
    #expect(TeamsMeetingTarget.uniqueJoinURL(in: ["https://teams.cloud.microsoft/meet/123?p=abc&amp;extra=def"]) == "https://teams.cloud.microsoft/meet/123?p=abc&extra=def")
    #expect(TeamsMeetingTarget.uniqueJoinURL(in: [noticeURL, "https://teams.microsoft.com/meet/another"]) == nil)
    for bad in ["https://teams.microsoft.com.evil.test/meet/1", "http://teams.microsoft.com/meet/1", "https://user:password@teams.microsoft.com/meet/1", "https://teams.microsoft.com:444/meet/1", "https://teams.microsoft.com/meet/1#other", "https://teams.microsoft.com/other/1"] {
        #expect(TeamsMeetingTarget.validatedJoinURL(bad) == nil)
    }
}
