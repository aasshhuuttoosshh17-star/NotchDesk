import AppKit
import Combine
import EventKit
import Foundation
import NotchDeskCore

/// The seam CalendarService talks to, so tests can inject a fake
/// store and the production code can use the real EKEventStore.
/// EKEventStore conforms below; the fake in CalendarServiceTests
/// holds events in memory and answers from them.
/// The service filters the returned events itself (range, past,
/// sort, cap) instead of trusting the store to have filtered —
/// the real store's predicate narrows first, the fake returns
/// everything, and the result is identical either way. That is
/// what makes the fake honest: a test that only passed because
/// the fake pre-filtered would prove nothing about the service.
protocol CalendarStore: AnyObject {
    func authorizationStatus() -> EKAuthorizationStatus
    func requestFullAccess(completion: @escaping (Bool, Error?) -> Void)
    func calendars(for entityType: EKEntityType) -> [EKCalendar]
    func predicateForEvents(withStart start: Date, end: Date, calendars: [EKCalendar]?) -> NSPredicate
    func events(matching predicate: NSPredicate) -> [EKEvent]
    var defaultCalendarForNewEvents: EKCalendar? { get }
    func save(_ event: EKEvent, span: EKSpan) throws
    func remove(_ event: EKEvent, span: EKSpan) throws
    func makeEvent() -> EKEvent
}

extension EKEventStore: CalendarStore {
    func authorizationStatus() -> EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    func requestFullAccess(completion: @escaping (Bool, Error?) -> Void) {
        // MacOS 14+: the old requestAccess(to:.event) is deprecated
        // and cannot return Full Access on macOS 26.
        requestFullAccessToEvents(completion: completion)
    }

    func makeEvent() -> EKEvent { EKEvent(eventStore: self) }
}

/// What went wrong creating or deleting an event, in plain words
/// for the panel — never a raw NSError description.
public enum CalendarSaveError: Error, Equatable {
    case validation(String)
    case noWritableCalendar
    /// The caller explicitly picked a calendar that no longer
    /// exists. This must never silently fall back to the
    /// default calendar — the event would land in a different
    /// Calendar from the one the user picked, with no warning.
    /// Only a nil identifier (no pick made) falls back to the
    /// default.
    case unknownCalendar
    case saveFailed(String)
    case eventNotFound
    case deleteFailed(String)

    public var message: String {
        switch self {
        case .validation(let text): return text
        case .noWritableCalendar:
            return "No calendar on this Mac can be written to. Check that at least one calendar is enabled in Calendar."
        case .unknownCalendar:
            return "The calendar you picked is no longer available. Pick another calendar and try again."
        case .saveFailed(let detail):
            return "The event could not be saved. \(detail)"
        case .eventNotFound:
            return "That event is no longer in your calendar."
        case .deleteFailed(let detail):
            return "The event could not be deleted. \(detail)"
        }
    }
}

/// One calendar the user can create events in (the picker in the
/// create sheet). Only writable calendars are offered — a read-only
/// subscribed calendar must never appear as a target and then fail
/// on save.
public struct CalendarChoice: Identifiable, Equatable, Sendable {
    public var id: String { identifier }
    public var identifier: String
    public var title: String
}

/// Calendar. Opt-in EventKit calendar: the service never
/// requests access on its own — nothing is read until the user
/// taps Connect (panel or Settings) — and it never reads
/// anything when the grant is not Full Access.
/// NOT @MainActor-isolated, like every other service (TimerService,
/// AutomationService, WorkspaceService, ClipboardService are plain
/// classes) and like AppState itself: AppState.init constructs this
/// service, and under Swift 6 a main-actor-isolated initializer
/// cannot be called from non-isolated code — the @MainActor
/// declaration made the app target fail to compile (
/// ). All callers are MainActor UI contexts (panel, Settings,
/// Dashboard, AppState.init on the main thread), and the two
/// background arrivals — the EKEventStoreChanged observer and the
/// requestAccess completion — hop via `Task { @MainActor in … }`
/// Before touching @Published state, so no non-main @Published
/// write is introduced by removing the isolation. Proof is CI
/// compiling the app target on Xcode 26 — this fix must NOT be
/// marked proven until that green run exists.
/// The Notification Centre does
/// NOT auto-post a row per upcoming event — event reminders are the
/// user-chosen EKAlarm offsets on the event, delivered by the system
/// Calendar app, and a second in-app alert would double-notify every
/// event (including ones the user set to "No reminder"). `events`
/// Stays the read source for the dashboard and the Calendar panel;
/// `AppNotification.Kind.calendar` rows are decoded and listed by
/// the centre if any ever exist, but no v1 producer writes them.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
public final class CalendarService: ObservableObject, @unchecked Sendable {

    /// The access state, in the user's words. Deliberately NOT the
    /// PermissionsService mapping: PermissionsService has its own
    /// `.writeOnly` state ("can create, can't read"), but this
    /// service must not claim it can read — a write-only grant can
    /// create events but cannot list them, and the panel has to
    /// say so.
    public enum AccessState: Equatable {
        case notAsked
        case granted
        /// Can create events, cannot read them. Events list stays
        /// empty with an honest explanation, never a fake list.
        case writeOnly
        /// .denied and.restricted both land here: either way
        /// NotchDesk cannot read the calendar.
        case denied
    }

    /// How far ahead the agenda looks: the next 7 days including
    /// today — the half-open window [today 00:00, today+7d 00:00),
    /// I.e. today plus the next 6 days. An event starting exactly
    /// 7 days from today is NOT listed. (Decided in,
    /// the old comment said "today plus the next 7 days",
    /// which reads as 8 days; the code always gave 7 total, and
    /// the panel copy "Nothing in the next 7 days" matches it.)
    /// The fetch is capped at 200 events so a very full calendar
    /// cannot blow the panel's memory or the <150 ms search budget
    /// the panel shares.
    public static let fetchDaysAhead = 7
    public static let fetchCap = 200

    @Published public private(set) var accessState: AccessState = .notAsked
    @Published public private(set) var events: [CalendarEvent] = []
    @Published public private(set) var calendars: [CalendarChoice] = []
    @Published public private(set) var isLoading = false
    /// True when the fetch hit the 200-event cap: the
    /// agenda then shows the earliest 200 events only, and the
    /// Panel/Settings must say so instead of reporting "200
    /// upcoming" as if it were the total. Set on every refresh.
    @Published public private(set) var didHitCap = false
    /// Plain-language load failure, or nil. A failed refresh leaves
    /// the previous events on screen (stale but visible) and shows
    /// this — it never silently empties the agenda.
    @Published public private(set) var loadError: String?

    private let store: CalendarStore
    /// Written once in init; read in deinit to remove the observer.
    private var changeObserver: NSObjectProtocol?
    /// Event fetching runs on this serial queue, never on
    /// the main thread — a very full calendar (thousands of
    /// events in the 7-day window) froze panel expansion while
    /// events(matching:) + mapping ran synchronously in
    /// refresh. Serial, so fetches never overlap each other.
    private let fetchQueue = DispatchQueue(label: "com.notchdesk.calendar-fetch",
                                           qos: .userInitiated)
    /// Bumped on every refresh; a fetch publishes only if its
    /// generation is still current, so a slow fetch can never
    /// overwrite a newer one's results (or resurrect events
    /// after access was revoked mid-fetch).
    private var fetchGeneration = 0
    /// The in-flight fetch, for waitForPendingRefresh.
    private var pendingFetch: Task<Void, Never>?
    /// One fetch store for the service's life, not a fresh
    /// EKEventStore per refresh — a new store per refresh
    /// re-reads calendars and re-registers change tracking on
    /// every panel open.
    private lazy var fetchStore: CalendarStore = (store is EKEventStore) ? EKEventStore() : store

    init(store: CalendarStore = EKEventStore()) {
        self.store = store
        self.accessState = Self.state(for: store.authorizationStatus())
        // The panel re-reads when the calendar changes elsewhere
        // (Calendar app, another device syncing): the notification
        // is the only sanctioned signal, and refresh never writes,
        // so it cannot loop.
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store as? EKEventStore, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        if accessState == .granted { refresh() }
        // The writable-calendar list is loaded here regardless
        // of the grant — refresh only runs it when granted, so on
        // A write-only grant (the one that most needs the list,
        // because create is its only capability) `calendars` stayed
        // empty until the panel was opened. Reading the list reads
        // no events, so there is nothing to gate on access.
        refreshWritableCalendars()
    }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    // MARK: Access

    public static func state(for status: EKAuthorizationStatus) -> AccessState {
        switch status {
        case .notDetermined: return .notAsked
        case .fullAccess: return .granted
        case .writeOnly: return .writeOnly
        case .denied, .restricted: return .denied
        @unknown default:
            // A future status we do not understand must never be
            // treated as a grant — deny, and the panel explains.
            return .denied
        }
    }

    /// Asks for Full Access, but only when the user has not been
    /// asked before. After a denial macOS will not show the prompt
    /// again — calling request would silently return denied, so
    /// the panel instead offers System Settings. Never called at
    /// launch and never from init.
    public func requestAccess() {
        guard store.authorizationStatus() == .notDetermined else {
            refresh()
            return
        }
        isLoading = true
        store.requestFullAccess { [weak self] _, _ in
            // The completion may arrive on any queue; @Published
            // writes and the refresh must happen on the main actor.
            Task { @MainActor in
                self?.isLoading = false
                self?.refresh()
            }
        }
    }

    /// Re-reads the authorisation status and, when granted, the
    /// events. The status and writable-calendar list update
    /// synchronously (cheap reads); the event fetch itself runs
    /// on a background queue and publishes on the main actor
    /// (the synchronous fetch froze panel expansion on
    /// very full calendars; `isLoading` covers the gap, and the
    /// previous events stay on screen until the new ones land).
    /// A generation guard means only the latest refresh ever
    /// publishes. Must be called from the main thread: it writes
    /// @Published state, and every caller is a MainActor UI
    /// context (panel, Settings, dashboard, AppState.init at
    /// launch). The two background arrivals — the
    /// EKEventStoreChanged observer and the requestAccess
    /// completion — hop via `Task { @MainActor in … }` before
    /// calling it. Safe to call repeatedly: it never prompts
    /// and never writes. (EventKit's fetch has no failure
    /// signal, so a genuinely empty result and a failed read
    /// look the same — the panel shows the empty state either
    /// way, and Re-check re-reads.)
    public func refresh() {
        // Main-thread only — the old code only said so in
        // A comment and every caller happened to be on main. Hop
        // instead of trusting it: a background caller (a future
        // observer, a test) used to write @Published state
        // off-main. Not @MainActor: init calls refresh
        // synchronously, and a main-actor-isolated initializer
        // cannot be called from non-isolated AppState.init.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refresh() }
            return
        }
        accessState = Self.state(for: store.authorizationStatus())
        // A stale error (e.g. a failed delete) must not survive a
        // fresh read — the panel shows loadError as a banner, and
        // A banner about a problem that no longer exists is a lie.
        loadError = nil
        refreshWritableCalendars()
        // Cancel the in-flight fetch first — the old code
        // left it running, so rapid refreshes (panel open +
        // EKEventStoreChanged + requestAccess completion) piled
        // EK fetches up on the serial queue and each one did the
        // full read before the generation guard discarded it.
        pendingFetch?.cancel()
        fetchGeneration += 1
        let generation = fetchGeneration
        guard accessState == .granted else {
            events = []
            // No fetch ran, so no cap was hit — a stale
            // true from an earlier granted refresh must not
            // survive an access change. The generation bump
            // above also invalidates any in-flight fetch, so it
            // cannot resurrect events after revocation.
            didHitCap = false
            isLoading = false
            return
        }
        isLoading = true
        let now = Date()
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: Self.fetchDaysAhead, to: start) ?? now
        // Fetch through a dedicated EKEventStore when the store
        // is the real one: EventKit stores are not documented
        // for concurrent use from several queues, and create/
        // delete keep using `store` on the main thread. The
        // test fake is used as-is (its reads are array copies).
        // The shared fetchStore, created once — not a new
        // EKEventStore per refresh.
        let fetchStore = self.fetchStore
        let queue = fetchQueue
        // The box lets the queued fetch see its own task's
        // cancellation: a superseded fetch bails before the EK
        // read instead of doing the work and discarding it.
        // (Best-effort: if the box is not yet filled when the
        // block runs, the fetch proceeds and the generation
        // guard still stops it publishing.)
        final class FetchTaskBox: @unchecked Sendable { var task: Task<Void, Never>? }
        let taskBox = FetchTaskBox()
        let task = Task { @MainActor [weak self] in
            let fetched: [CalendarEvent] = await withCheckedContinuation { continuation in
                queue.async {
                    if taskBox.task?.isCancelled == true {
                        continuation.resume(returning: [])
                        return
                    }
                    let predicate = fetchStore.predicateForEvents(withStart: start, end: end, calendars: nil)
                    let mapped = fetchStore.events(matching: predicate)
                        .map { Self.map($0) }
                        // The window is enforced here, not just by the store's
                        // predicate: a store that returns everything (the test
                        // fake, or a future store) must still yield only the
                        // next 7 days including today. Overlap, not
                        // containment: an event that started yesterday and ends
                        // today belongs in the agenda.
                        .filter { $0.endDate > start && $0.startDate < end }
                        .filter { !$0.isPast(now: now) }
                        .sorted {
                            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
                            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                        }
                    continuation.resume(returning: mapped)
                }
            }
            guard let self, generation == self.fetchGeneration else { return }
            self.events = Array(fetched.prefix(Self.fetchCap))
            // The cap is silent unless the panel says so — the
            // fetch was sorted earliest-first, so the survivors are
            // the earliest 200 and the rest (day 6–7 on a very full
            // Calendar) are dropped without a trace unless this flag
            // is shown.
            self.didHitCap = fetched.count > Self.fetchCap
            self.isLoading = false
        }
        taskBox.task = task
        pendingFetch = task
    }

    /// Awaits the in-flight fetch, if any. Test seam:
    /// Refresh is asynchronous, so tests that assert on
    /// `events` wait for the publish instead of racing it.
    func waitForPendingRefresh() async {
        await pendingFetch?.value
    }

    private func refreshWritableCalendars() {
        calendars = store.calendars(for: .event)
            .filter { $0.allowsContentModifications }
            .map { CalendarChoice(identifier: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    // MARK: Create / delete

    /// creates an event. All-day events are normalised (start =
    /// start of day, end = the next day) before saving — the sheet
    /// never asks the user for an end date on an all-day event, and
    /// the validation never rejects one for its end time.
    /// A reminder is a single EKAlarm `minutesBefore` before the
    /// start; nil means no reminder. Returns the created event
    /// (mapped from the saved EKEvent) on success.
    public func createEvent(title: String, start: Date, end: Date, isAllDay: Bool,
                            calendarIdentifier: String?, location: String?,
                            notes: String?, meetingURL: URL?,
                            alarmMinutesBefore: Int?) -> Result<CalendarEvent, CalendarSaveError> {
        if let message = CalendarCreateValidation.validate(title: title, start: start, end: end, isAllDay: isAllDay) {
            return .failure(.validation(message))
        }
        let target: EKCalendar?
        if let identifier = calendarIdentifier {
            // An explicitly picked identifier that matches
            // nothing is an error, not a silent fall back to the
            // default — the event would land in a different
            // Calendar from the one the user picked. Only a nil
            // identifier (no pick made) falls back to the default.
            guard let found = store.calendars(for: .event).first(where: { $0.calendarIdentifier == identifier }) else {
                return .failure(.unknownCalendar)
            }
            target = found
        } else {
            target = store.defaultCalendarForNewEvents
        }
        guard let target, target.allowsContentModifications else {
            return .failure(.noWritableCalendar)
        }
        let event = store.makeEvent()
        event.calendar = target
        event.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        event.isAllDay = isAllDay
        if isAllDay {
            let day = Calendar.current.startOfDay(for: start)
            event.startDate = day
            event.endDate = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        } else {
            event.startDate = start
            event.endDate = end
        }
        event.timeZone = TimeZone.current
        if let location, !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            event.location = location
        }
        if let notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            event.notes = notes
        }
        event.url = meetingURL
        if let alarmMinutesBefore {
            event.alarms = [EKAlarm(relativeOffset: -TimeInterval(alarmMinutesBefore * 60))]
        }
        do {
            try store.save(event, span: .thisEvent)
        } catch {
            return .failure(.saveFailed(error.localizedDescription))
        }
        refresh()
        return .success(Self.map(event))
    }

    /// Deletes one event. For a recurring event only that one
    /// occurrence is removed (span.thisEvent) — deleting a whole
    /// series from a glanceable panel would be a destructive
    /// surprise, and the panel's confirmation says so.
    /// Returns false when the occurrence is already gone.
    /// Finds the live EKEvent for one mapped occurrence
    /// (identifier + start time), shared by delete and edit
    /// so both act on exactly the occurrence shown.
    private func occurrence(for event: CalendarEvent) -> EKEvent? {
        let windowStart = event.startDate.addingTimeInterval(-60)
        let windowEnd = event.endDate.addingTimeInterval(60)
        let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)
        return store.events(matching: predicate).first(where: { candidate in
            guard candidate.eventIdentifier == event.eventIdentifier,
                  let candidateStart = candidate.startDate else { return false }
            return abs(candidateStart.timeIntervalSince(event.startDate)) < 1
        })
    }

    /// Edits one event. Same validation as create;
    /// saves with span.thisEvent, so editing one occurrence
    /// of a repeating event changes only that occurrence —
    /// the editor says so when the event repeats. Empty
    /// location/notes/link clear the stored values (unlike
    /// create, where empty means "not set"). The reminder
    /// picker replaces the alarm set with the one chosen
    /// reminder; the editor warns when the event had several.
    /// Moving to another calendar is attempted only when the
    /// picked identifier differs, and a save failure is
    /// reported, never silently kept in the old calendar.
    public func updateEvent(_ event: CalendarEvent, title: String, start: Date, end: Date,
                            isAllDay: Bool, calendarIdentifier: String?,
                            location: String?, notes: String?,
                            meetingURL: URL?,
                            alarmMinutesBefore: Int?) -> Result<CalendarEvent, CalendarSaveError> {
        if let message = CalendarCreateValidation.validate(title: title, start: start, end: end, isAllDay: isAllDay) {
            return .failure(.validation(message))
        }
        guard let occurrence = occurrence(for: event) else {
            return .failure(.eventNotFound)
        }
        if let identifier = calendarIdentifier, identifier != event.calendarIdentifier {
            guard let target = store.calendars(for: .event).first(where: { $0.calendarIdentifier == identifier }) else {
                return .failure(.unknownCalendar)
            }
            guard target.allowsContentModifications else {
                return .failure(.noWritableCalendar)
            }
            occurrence.calendar = target
        }
        occurrence.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        occurrence.isAllDay = isAllDay
        if isAllDay {
            let day = Calendar.current.startOfDay(for: start)
            occurrence.startDate = day
            occurrence.endDate = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        } else {
            occurrence.startDate = start
            occurrence.endDate = end
        }
        let cleanLocation = location?.trimmingCharacters(in: .whitespacesAndNewlines)
        occurrence.location = (cleanLocation?.isEmpty == false) ? cleanLocation : nil
        let cleanNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        occurrence.notes = (cleanNotes?.isEmpty == false) ? cleanNotes : nil
        occurrence.url = meetingURL
        occurrence.alarms = alarmMinutesBefore.map {
            [EKAlarm(relativeOffset: -TimeInterval($0 * 60))]
        }
        do {
            try store.save(occurrence, span: .thisEvent)
        } catch {
            return .failure(.saveFailed(error.localizedDescription))
        }
        refresh()
        return .success(Self.map(occurrence))
    }

    @discardableResult
    public func delete(_ event: CalendarEvent) -> Bool {
        guard let occurrence = occurrence(for: event) else {
            return false
        }
        do {
            try store.remove(occurrence, span: .thisEvent)
        } catch {
            loadError = CalendarSaveError.deleteFailed(error.localizedDescription).message
            return false
        }
        refresh()
        return true
    }

    /// Opens the detected meeting link in the user's browser / app.
    /// Only ever opens the classified meeting URL — never a raw
    /// location or notes string, and never when there is no link.
    /// Returns false when there is nothing to join.
    @discardableResult
    public func openMeetingLink(for event: CalendarEvent) -> Bool {
        guard let url = event.meetingLink?.url else { return false }
        return NSWorkspace.shared.open(url)
    }

    // MARK: Mapping

    /// maps a live EKEvent to the plain value the panel shows.
    /// The id is unique per occurrence (recurring events share one
    /// identifier), and the meeting link is detected once here so
    /// the panel never re-scans text.
    public static func map(_ event: EKEvent) -> CalendarEvent {
        let start = event.startDate ?? Date()
        let end = event.endDate ?? start.addingTimeInterval(3600)
        let identifier = event.eventIdentifier ?? "unknown-\(Int(start.timeIntervalSince1970))"
        let id = "\(identifier)-\(Int(start.timeIntervalSince1970))"
        let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let alarms = (event.alarms ?? []).compactMap { alarm -> Int? in
            // Only alarms before the start are shown; an alarm set
            // after the start (positive offset) is not a reminder
            // for this event and is dropped from the display.
            // Round to the NEAREST minute, do not truncate —
            // A 30-second alarm truncated to 0 minutes read "at
            // the start time", which is wrong by 30 seconds and
            // indistinguishable from a real at-start alarm. The
            // create sheet only ever writes whole minutes, so this
            // only affects alarms another app created with odd
            // seconds; rounding keeps them honest to the minute.
            guard alarm.relativeOffset <= 0 else { return nil }
            return Int((-alarm.relativeOffset / 60).rounded())
        }
        let location = event.location?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CalendarEvent(
            id: id,
            eventIdentifier: identifier,
            title: title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled event",
            startDate: start,
            endDate: end,
            isAllDay: event.isAllDay,
            timeZone: event.timeZone ?? TimeZone.current,
            calendarTitle: event.calendar?.title ?? "Calendar",
            calendarIdentifier: event.calendar?.calendarIdentifier ?? "",
            location: location?.isEmpty == false ? location : nil,
            notes: notes?.isEmpty == false ? notes : nil,
            url: event.url,
            alarmMinutesBefore: alarms,
            meetingLink: MeetingLinkDetector.firstMeetingLink(url: event.url, location: location, notes: notes),
            isRecurring: event.hasRecurrenceRules
        )
    }
}
