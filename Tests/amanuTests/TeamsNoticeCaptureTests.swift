import Foundation
import Testing
import JottieModels
@testable import amanu

@Test func teamsNoticeRequiresNativeTeamsActivityWithoutOtherCallApps() {
    func result(_ families: [String], active: Bool = true) -> MicActivityMonitor.Result {
        .init(active: active, names: [], families: families, allHolders: [])
    }
    #expect(result(["com.microsoft.teams"]).isNativeTeamsOnly)
    #expect(result(["com.microsoft.teams2", "com.microsoft.teams2.helper"]).isNativeTeamsOnly)
    #expect(!result(["com.microsoft.teams"], active: false).isNativeTeamsOnly)
    for families in [[], ["com.google.Chrome"], ["us.zoom.xos"], ["com.microsoft.teams", "com.google.Chrome"], ["com.microsoft.teams.fake", "us.zoom.xos"], ["com.microsoft.teams-fake"]] {
        #expect(!result(families).isNativeTeamsOnly)
    }
}

@Test @MainActor func teamsCaptureCalendarCarriesOnlyAnUnambiguousInvitationTarget() {
    let start = Date(), url = "https://teams.microsoft.com/meet/synthetic"
    var meeting = CalendarWatcher.Meeting(id: "event", title: "Synthetic", start: start, end: start.addingTimeInterval(3600),
                                         attendees: [], link: "London office", looksLikeCall: true)
    #expect(meeting.teamsTarget == nil)
    meeting.teamsJoinURL = TeamsMeetingTarget.uniqueJoinURL(in: ["\(url)\nJoin this Teams meeting"])
    let target = meeting.teamsTarget
    #expect(target == TeamsMeetingTarget(joinURL: url, start: meeting.start, end: meeting.end))
    meeting.teamsJoinURL = TeamsMeetingTarget.uniqueJoinURL(in: [url, "https://teams.microsoft.com/meet/another"])
    #expect(meeting.teamsTarget == nil)
}

@Test @MainActor func teamsNoticeDoesNotChooseTheFirstOfOverlappingCalendarCalls() {
    let start = Date()
    var first = CalendarWatcher.Meeting(id: "first", title: "Synthetic A", start: start, end: start.addingTimeInterval(3600),
                                       attendees: [], link: nil, looksLikeCall: true)
    first.teamsJoinURL = "https://teams.microsoft.com/meet/first"
    var second = first; second.teamsJoinURL = "https://teams.microsoft.com/meet/second"
    #expect(CalendarWatcher.bestMatch(in: [first, second], for: start)?.teamsTarget == nil)
    #expect(CalendarWatcher.bestMatch(in: [first], for: start)?.teamsTarget?.joinURL == first.teamsJoinURL)
    second = CalendarWatcher.Meeting(id: "solo", title: "A personal block", start: start, end: start.addingTimeInterval(3600),
                                    attendees: [], link: nil, looksLikeCall: false)
    #expect(CalendarWatcher.bestMatch(in: [first, second], for: start)?.teamsTarget?.joinURL == first.teamsJoinURL)
}
