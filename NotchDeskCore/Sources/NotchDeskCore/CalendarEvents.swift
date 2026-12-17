import Foundation

/// Calendar pure logic.
/// Pure Foundation only, no EventKit: the meeting-link detector, the
/// agenda grouping, the time-range text and the create validation run
/// in the Core test suite on Linux as well as on the Mac. The app
/// layer (CalendarService) owns the EKEventStore, the permission
/// state and the mapping from EKEvent to CalendarEvent; this file
/// only knows how to describe an event once it has been read.
/// Calendar data itself lives in EventKit, not in SQLite — there is
/// deliberately no migration for F17 (the precedent: no
/// migration when no schema change is needed).

/// One meeting link found in an event (one-click meeting
/// join — Zoom / Google Meet / Microsoft Teams link detection).
public struct MeetingLink: Sendable, Equatable {
    public enum Provider: String, Sendable { case zoom, googleMeet, teams }

    public var provider: Provider
    public var url: URL

    public init(provider: Provider, url: URL) {
        self.provider = provider; self.url = url
    }

    /// Plain display name for the Join button, e.g. "Join Zoom meeting".
    public var displayName: String {
        switch provider {
        case .zoom: return "Join Zoom meeting"
        case .googleMeet: return "Join Google Meet"
        case .teams: return "Join Teams meeting"
        }
    }
}

/// Detects meeting links in event text. Only the three providers the
/// spec names (Zoom, Google Meet, Microsoft Teams) are recognised —
/// A Webex / generic video URL is not a meeting link here, and the
/// Panel must never offer "Join" for a URL it cannot classify.
public enum MeetingLinkDetector: Sendable {

    /// The first meeting link in an event, in priority order: the
    /// event's URL field first, then its location, then its notes.
    /// The priority matters: a location that pastes a Zoom link and
    /// Notes that paste a Meet link must join the one the organiser
    /// put in the URL field, not whichever text happens to come
    /// first in a scan.
    public static func firstMeetingLink(url: URL?, location: String?, notes: String?) -> MeetingLink? {
        if let url, let link = link(in: url.absoluteString) { return link }
        if let location, let link = link(in: location) { return link }
        if let notes, let link = link(in: notes) { return link }
        return nil
    }

    /// The first meeting link in one free-text string, or nil.
    public static func link(in text: String) -> MeetingLink? {
        for token in text.components(separatedBy: .whitespacesAndNewlines) {
            if let link = link(from: token) { return link }
            // A link glued to a label with a colon —
            // "Meeting:https://zoom.us/j/123" pasted from an
            // invite — is one token whose scheme is the label, not
            // A URL, so link(from:) rejects it. Scan the token for
            // an embedded http(s) URL and try that instead. (A URL
            // glued to trailing text with no space at all is not
            // split — the detector only splits on whitespace and
            // on the label colon.)
            for marker in ["https://", "http://"] {
                var searchFrom = token.startIndex
                while let range = token.range(of: marker, range: searchFrom..<token.endIndex) {
                    if let link = link(from: String(token[range.lowerBound...])) { return link }
                    searchFrom = range.upperBound
                }
            }
        }
        return nil
    }

    /// One whitespace-delimited token, cleaned of the punctuation
    /// people paste around URLs (trailing periods, commas, brackets)
    /// And given an https:// scheme when it has none — a bare
    /// "zoom.us/j/123" in notes is still a joinable link.
    private static func link(from token: String) -> MeetingLink? {
        var cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = cleaned.first, "([<\"'".contains(first) { cleaned.removeFirst() }
        while let last = cleaned.last, ".,);]>\"'".contains(last) { cleaned.removeLast() }
        guard !cleaned.isEmpty else { return nil }
        let candidate = cleaned.contains("://") ? cleaned : "https://" + cleaned
        guard let url = URL(string: candidate),
              let host = url.host?.lowercased(),
              url.scheme == "https" || url.scheme == "http" else { return nil }
        // A bare homepage is not a meeting: zoom.us with no path, or
        // meet.google.com with no code, would open the provider's
        // front page under a "Join" button. Only real meeting paths
        // count — Zoom /j/, /s/ or /w/ (webinar), Meet and Teams
        // any meeting path.
        let path = url.path
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            guard path.hasPrefix("/j/") || path.hasPrefix("/s/") || path.hasPrefix("/w/") else { return nil }
            return MeetingLink(provider: .zoom, url: url)
        }
        if host == "meet.google.com" {
            guard path.count > 1 else { return nil }
            return MeetingLink(provider: .googleMeet, url: url)
        }
        if host == "teams.microsoft.com" || host == "teams.live.com" {
            guard path.count > 1 else { return nil }
            return MeetingLink(provider: .teams, url: url)
        }
        // Teams short links (msteams.link/…) are what a real
        // teams invite uses; teams.microsoft.com/v2/ is already
        // covered by the host check above.
        if host == "msteams.link" {
            guard path.count > 1 else { return nil }
            return MeetingLink(provider: .teams, url: url)
        }
        return nil
    }
}

/// One calendar event, mapped from EKEvent by CalendarService.
/// A plain value type so the panel, the dashboard card and the tests
/// never touch EventKit directly — and so an event from a calendar
/// the user later disconnects is just data, never a live object.
public struct CalendarEvent: Identifiable, Sendable, Equatable {
    /// Unique per occurrence: "<eventIdentifier>-<start epoch
    /// seconds>". Two occurrences of a recurring event share the
    /// EKEvent identifier but start at different times, so the
    /// identifier alone cannot be a SwiftUI id.
    public var id: String
    /// The EKEvent identifier, kept separately so delete can find
    /// the exact occurrence (identifier + start time) to remove.
    public var eventIdentifier: String
    public var title: String
    public var startDate: Date
    public var endDate: Date
    public var isAllDay: Bool
    /// The event's own time zone (EKEvent.timeZone). Times are shown
    /// in this zone; when it differs from the device zone the panel
    /// says so, instead of silently showing the wrong hour.
    public var timeZone: TimeZone
    public var calendarTitle: String
    public var calendarIdentifier: String
    public var location: String?
    public var notes: String?
    public var url: URL?
    /// Alarm offsets in minutes before the start, as the user set
    /// them (EKAlarm.relativeOffset / -60). Empty = no reminder.
    public var alarmMinutesBefore: [Int]
    public var meetingLink: MeetingLink?
    /// True when the event repeats: editing or deleting
    /// from NotchDesk touches this occurrence only, and the UI
    /// must say so before the user saves.
    public var isRecurring: Bool

    public init(id: String, eventIdentifier: String, title: String, startDate: Date, endDate: Date,
                isAllDay: Bool, timeZone: TimeZone, calendarTitle: String,
                calendarIdentifier: String, location: String? = nil, notes: String? = nil,
                url: URL? = nil, alarmMinutesBefore: [Int] = [], meetingLink: MeetingLink? = nil,
                isRecurring: Bool = false) {
        self.id = id; self.eventIdentifier = eventIdentifier; self.title = title; self.startDate = startDate; self.endDate = endDate
        self.isAllDay = isAllDay; self.timeZone = timeZone; self.calendarTitle = calendarTitle
        self.calendarIdentifier = calendarIdentifier; self.location = location; self.notes = notes
        self.url = url; self.alarmMinutesBefore = alarmMinutesBefore; self.meetingLink = meetingLink
        self.isRecurring = isRecurring
    }

    /// True while the event is running now (start <= now < end).
    /// An all-day event is "now" for the whole of its day.
    public func isHappeningNow(now: Date = Date()) -> Bool {
        startDate <= now && now < endDate
    }

    /// True when the event has fully ended. The service filters
    /// past events out of the agenda, except an all-day event
    /// today — this is the predicate it uses, kept here so the
    /// test pins the same rule the service applies. For all-day
    /// events the END date decides: a multi-day all-day event
    /// (a conference running yesterday through tomorrow) is not
    /// past just because it started yesterday.
    public func isPast(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        if isAllDay { return endDate <= calendar.startOfDay(for: now) }
        return endDate <= now
    }
}

/// Agenda grouping and time text (agenda, timezone
/// handling). The caller passes already-filtered upcoming events
/// (CalendarService drops past events first); grouping never
/// resurrects one.
public enum CalendarAgenda: Sendable {

    /// Groups events into day sections, in chronological order:
    /// "Today", "Tomorrow", then one section per later date
    /// ("Friday, 19 December"). Events inside a section are sorted
    /// by start time, then title — two events at the same time
    /// never swap order between refreshes. Sections are keyed by
    /// the day, not the title string: two different dates must
    /// never merge into one section because their titles happen
    /// to match.
    public static func group(_ events: [CalendarEvent], now: Date,
                             calendar: Calendar = .current) -> [(title: String, events: [CalendarEvent])] {
        let sorted = events.sorted {
            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        var sections: [(title: String, day: Date, events: [CalendarEvent])] = []
        for event in sorted {
            let date = sectionDate(for: event, now: now, calendar: calendar)
            let day = calendar.startOfDay(for: date)
            let title = sectionTitle(for: date, now: now, calendar: calendar)
            if let index = sections.firstIndex(where: { $0.day == day }) {
                sections[index].events.append(event)
            } else {
                sections.append((title: title, day: day, events: [event]))
            }
        }
        return sections.map { (title: $0.title, events: $0.events) }
    }

    /// The day an event belongs to in the agenda: its start day,
    /// except an event that started earlier and is still running
    /// belongs to today — a 3-day conference must not sit under
    /// yesterday's date in the agenda or on the dashboard card.
    public static func sectionDate(for event: CalendarEvent, now: Date,
                                   calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        return event.startDate < today ? now : event.startDate
    }

    public static func sectionTitle(for date: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) { return "Tomorrow" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = .current
        formatter.dateFormat = "EEEE, d MMMM"
        return formatter.string(from: date)
    }

    /// Plain time text for one event. All-day events read "All day".
    /// Same-day events read "09:00 – 10:30" in the event's own time
    /// zone; multi-day events name their dates, so a 3-day all-day
    /// conference reads "All day · Fri 16 – Sun 18 Jan" and a timed
    /// multi-day event reads "Fri 16 Jan 09:00 – Sat 17 Jan 10:30"
    /// (the old text said just "All day" for a 3-day event
    /// and "Mon 09:00 – Mon 10:30" for a Monday-to-next-Monday one,
    /// so the user could not tell when it ended). When the event's
    /// zone differs from the device zone, the zone is named
    /// ("09:00 – 10:30 (IST)") instead of silently showing a time
    /// the user will misread as local (the abbreviation, not
    /// the raw IANA identifier).
    public static func timeRangeText(for event: CalendarEvent, calendar: Calendar = .current) -> String {
        let day = DateFormatter()
        day.calendar = calendar
        day.locale = .current
        day.timeZone = event.timeZone
        day.dateFormat = "EEE d MMM"
        if event.isAllDay {
            // An all-day event's endDate is the start of the day
            // AFTER its last day, so the last day is endDate − 1
            // Calendar day — computed with the calendar, not by
            // subtracting 86,400 seconds, so a DST transition
            // cannot land it a day early or late.
            var eventCalendar = calendar
            eventCalendar.timeZone = event.timeZone
            let lastDay = eventCalendar.date(byAdding: .day, value: -1, to: event.endDate)
                ?? event.endDate.addingTimeInterval(-86_400)
            if eventCalendar.isDate(event.startDate, inSameDayAs: lastDay) {
                return "All day"
            }
            return "All day · \(day.string(from: event.startDate)) – \(day.string(from: lastDay))"
        }
        let time = DateFormatter()
        time.calendar = calendar
        time.locale = .current
        time.timeZone = event.timeZone
        time.timeStyle = .short
        time.dateStyle = .none
        let zoneSuffix: String
        if event.timeZone.identifier == calendar.timeZone.identifier {
            zoneSuffix = ""
        } else {
            zoneSuffix = " (\(event.timeZone.abbreviation(for: event.startDate) ?? event.timeZone.localizedName(for: .shortStandard, locale: .current) ?? event.timeZone.identifier))"
        }
        // "Same day" is judged in the event's own time zone, not
        // the device zone: an event running 23:00–01:00 in a zone
        // five hours ahead spans two days there even when the
        // device clock sees one.
        var eventCalendar = calendar
        eventCalendar.timeZone = event.timeZone
        if eventCalendar.isDate(event.startDate, inSameDayAs: event.endDate) {
            return "\(time.string(from: event.startDate)) – \(time.string(from: event.endDate))\(zoneSuffix)"
        }
        return "\(day.string(from: event.startDate)) \(time.string(from: event.startDate)) – " +
            "\(day.string(from: event.endDate)) \(time.string(from: event.endDate))\(zoneSuffix)"
    }

    /// The reminder line for an event, e.g. "Reminder: 15 min
    /// before". Empty when the event has no alarms — the panel
    /// shows nothing rather than "No reminder" on every row.
    public static func reminderText(for event: CalendarEvent) -> String? {
        guard let minutes = event.alarmMinutesBefore.sorted().first else { return nil }
        if minutes <= 0 { return "Reminder: at the start time" }
        if minutes < 60 { return "Reminder: \(minutes) min before" }
        // 90 minutes is "1 hour 30 min before", not
        // "90 min before" — the old branch only fired when the
        // minutes divided evenly by 60.
        let hours = minutes / 60
        let rest = minutes % 60
        if rest == 0 { return "Reminder: \(hours) hour\(hours == 1 ? "" : "s") before" }
        return "Reminder: \(hours) hour\(hours == 1 ? "" : "s") \(rest) min before"
    }
}

/// Create-event validation. Returns the plain error
/// message, or nil when the draft is valid. The service normalises
/// all-day events (start = start of day, end = next day) before
/// saving, so validation never rejects an all-day draft for its
/// end time — only a blank title or an end at/before the start
/// (for timed events) can fail here.
public enum CalendarCreateValidation: Sendable {
    public static func validate(title: String, start: Date, end: Date, isAllDay: Bool) -> String? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Give the event a title."
        }
        if !isAllDay && end <= start {
            return "The end time must be after the start time."
        }
        return nil
    }
}
