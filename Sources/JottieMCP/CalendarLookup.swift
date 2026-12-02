import Foundation
import EventKit
import JottieModels

public typealias JottieCalendarLookup = @Sendable ([String], Date, Date) async throws -> [CalendarEventContext]

enum CalendarLookup {
    /// MCP never prompts from a background process or expands the selected calendar scope.
    @MainActor static func events(selectedIDs: [String], after: Date, before: Date) throws -> [CalendarEventContext] {
        guard !selectedIDs.isEmpty else { throw JottieError.invalid("Choose calendars in Jottie Settings → Integrations → Calendars first.") }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw JottieError.unavailable("Calendar access is unavailable to this MCP process. Use a verified connected-calendar snapshot with set_meeting_calendar, or attach the invitation in Jottie's Speakers tab.")
        }
        let store = EKEventStore()
        let calendars = store.calendars(for: .event).filter { selectedIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { throw JottieError.unavailable("Selected calendars are unavailable. Reselect them in Jottie.") }
        return store.events(matching: store.predicateForEvents(withStart: after, end: before, calendars: calendars))
            .filter { !$0.isAllDay && $0.status != .canceled }.sorted { $0.startDate < $1.startDate }.map { event in
                var seen = Set<String>()
                let invitees = ((event.attendees ?? []) + (event.organizer.map { [$0] } ?? [])).compactMap { person -> String? in
                    let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let email = person.url.scheme?.lowercased() == "mailto" ? String(person.url.absoluteString.dropFirst(7)).removingPercentEncoding : nil
                    let value = name.flatMap { $0.isEmpty ? nil : $0 }.map { name in email.map { "\(name) <\($0)>" } ?? name } ?? email
                    guard let value, seen.insert((email ?? value).lowercased()).inserted else { return nil }
                    return value
                }
                return CalendarEventContext(id: (event.eventIdentifier ?? "event") + ":" + String(event.startDate.timeIntervalSince1970),
                    calendarID: event.calendar.calendarIdentifier, calendarTitle: event.calendar.source.title + " — " + event.calendar.title,
                    title: event.title ?? "Meeting", start: event.startDate, end: event.endDate, invitees: invitees)
            }
    }
}
