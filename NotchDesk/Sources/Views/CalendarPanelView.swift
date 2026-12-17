import AppKit
import NotchDeskCore
import SwiftUI

/// Calendar panel: the agenda — upcoming events for
/// the next 7 days including today, event details, one-click meeting
/// join, create and delete.
/// Content surface: standard materials, never glass-on-glass (spec
/// ) — the glass lives on the panel shell only. Every state is
/// honest: not connected, access off, write-only (can create, cannot
/// list), empty, loading and load-error all have their own copy and
/// action. Nothing is read before the user connects, and no event
/// is ever invented. One sheet only (create or details), so two
/// sheets can never fight over presentation.
struct CalendarPanelView: View {
    @ObservedObject var appState: AppState

    /// Observed directly, not through AppState — AppState does not
    /// forward these objects' objectWillChange (open), so a view
    /// that only observes AppState would not refresh when events or
    /// the access state change (same pattern as SnippetsPanelView).
    @ObservedObject private var calendar: CalendarService
    @ObservedObject private var permissions: PermissionsService

    init(appState: AppState) {
        self.appState = appState
        _calendar = ObservedObject(wrappedValue: appState.calendar)
        _permissions = ObservedObject(wrappedValue: appState.permissions)
    }

    /// The one sheet this panel ever shows: creating an event, or
    /// the details of one event. One optional state, so the sheet
    /// can never be open for an event that no longer exists.
    private enum Sheet: Identifiable {
        case create
        case detail(CalendarEvent)
        case edit(CalendarEvent)
        var id: String {
            switch self {
            case .create: return "create"
            case .detail(let event): return "detail-\(event.id)"
            case .edit(let event): return "edit-\(event.id)"
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var deleteTarget: CalendarEvent?
    @State private var joinError: String?
    /// A failed agenda-row delete, in the panel's own words:
    /// The service's loadError is only set on a remove error, not
    /// when the occurrence is already gone, so the panel keeps its
    /// own message for the not-found path instead of staying silent.
    @State private var deleteError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let loadError = calendar.loadError {
                Text(loadError).font(.caption).foregroundStyle(.red)
            }
            if let deleteError {
                Text(deleteError).font(.caption).foregroundStyle(.red)
            }
            if let joinError {
                Text(joinError).font(.caption).foregroundStyle(.red)
            }
            switch calendar.accessState {
            case .notAsked:
                ContentUnavailableView("Calendar not connected", systemImage: "calendar.badge.plus",
                                       description: Text("Connect your calendar to see upcoming meetings here and join them in one click. NotchDesk only reads your calendar when you connect it, and never edits it without you asking."))
                Button("Connect calendar") { calendar.requestAccess() }
                    .buttonStyle(.borderedProminent)
            case .denied:
                ContentUnavailableView("Calendar access is off", systemImage: "calendar.badge.exclamationmark",
                                       description: Text("NotchDesk can’t read your calendar. Turn Full Access back on in System Settings — Calendar — or re-check if you already did."))
                HStack {
                    Button("Open System Settings") {
                        permissions.openSettings(for: .calendars)
                    }.buttonStyle(.bordered)
                    // , same as the Settings Re-check: sync
                    // PermissionsService too, so Privacy Centre
                    // agrees with this panel about the grant.
                    Button("Re-check") {
                        calendar.refresh()
                        permissions.recheck(.calendars)
                    }.buttonStyle(.bordered)
                }
            case .writeOnly:
                // Write-only can create but not list: the list stays
                // empty with the reason, never a fake "no events".
                Text("Calendar access is write-only — NotchDesk can create events, but it can’t show them until you grant Full Access in System Settings.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Open System Settings") {
                        permissions.openSettings(for: .calendars)
                    }.buttonStyle(.bordered)
                    // , same as the denied branch above.
                    Button("Re-check") {
                        calendar.refresh()
                        permissions.recheck(.calendars)
                    }.buttonStyle(.bordered)
                }
                // No second "New event" button here — the
                // header already has one, and two identical buttons
                // for the same action is a visible duplicate.
            case .granted:
                if calendar.isLoading && calendar.events.isEmpty {
                    ProgressView("Loading events…")
                } else if calendar.events.isEmpty {
                    ContentUnavailableView("No upcoming events", systemImage: "calendar",
                                           description: Text("Nothing in the next 7 days. New events you add in Calendar will appear here."))
                    // No second "New event" button here
                    // either — the header button is the one.
                } else {
                    agendaList
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .onAppear { calendar.refresh() }
        // Time passing alone never fires EKEventStoreChanged,
        // so without this a meeting that starts while the panel is
        // open never gains its "Now" badge, and an event that ended
        // 20 minutes ago stays listed until the user presses
        // refresh. Re-read every 60 seconds while the panel is
        // visible (the.task is cancelled when the panel closes,
        // so nothing polls in the background), and re-read when
        // the app becomes active — e.g. after granting access in
        // System Settings. Never more often than that: EventKit
        // is not polled every second.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                await MainActor.run { calendar.refresh() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            calendar.refresh()
        }
        .sheet(item: $sheet) { target in
            switch target {
            case .create:
                CalendarEventEditorView(calendar: calendar)
            case .detail(let event):
                CalendarEventDetailView(calendar: calendar, event: event) {
                    sheet = .edit(event)
                }
            case .edit(let event):
                CalendarEventEditorView(calendar: calendar, editing: event)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Calendar").font(.headline)
            Spacer()
            if calendar.accessState == .granted {
                // When the fetch hit the 200-event cap, the
                // count is a floor, not a total — say so.
                Text(calendar.didHitCap
                     ? "\(calendar.events.count)+ upcoming — showing the first \(CalendarService.fetchCap)"
                     : "\(calendar.events.count) upcoming")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Refresh") {
                // A fresh read clears both banners: loadError is
                // cleared by refresh itself; deleteError (a
                // Panel-local message about the last failed delete)
                // Would otherwise outlive the refresh that fixed it.
                deleteError = nil
                calendar.refresh()
            }
                .buttonStyle(.bordered)
                .disabled(calendar.accessState != .granted)
            Button("New event") { sheet = .create }
                .buttonStyle(.borderedProminent)
                // Creating works while granted and while write-only
                // (the store can write); it needs a grant of some
                // kind, so it stays disabled until one exists.
                .disabled(calendar.accessState == .notAsked || calendar.accessState == .denied)
        }
    }

    // MARK: - Agenda

    private var agendaList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(CalendarAgenda.group(calendar.events, now: Date()), id: \.title) { section in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(section.title).font(.subheadline).fontWeight(.semibold)
                        ForEach(section.events) { event in
                            eventRow(event)
                            Divider()
                        }
                    }
                }
            }
        }
        // The delete confirmation lives on the list, not on the root
        // VStack: the sheet is on the root, and two presentation
        // modifiers on one view do not both present reliably.
        .confirmationDialog("Delete event?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } })) {
                Button("Delete this event", role: .destructive) {
                    // The result must not be discarded — on
                    // failure say so, instead of staying silent
                    // with a ghost row. Two failure paths:
                    // Not-found (loadError is untouched) — show
                    // the panel's own message and refresh, so the
                    // stale row is cleared (delete returns
                    // before refreshing on that path); remove
                    // error (loadError already set by the service)
                    // The banner explains it, the event still
                    // exists, so the row stays and no refresh
                    // May clear the explanation away.
                    deleteError = nil
                    if let event = deleteTarget, !calendar.delete(event) {
                        if calendar.loadError == nil {
                            deleteError = "That event is no longer in your calendar, so it could not be deleted."
                            calendar.refresh()
                        }
                    }
                    deleteTarget = nil
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: {
                // Recurring events: only this occurrence is deleted,
                // never the whole series — the panel must say so
                // before the user confirms, not after.
                Text("“\(deleteTarget?.title ?? "")” will be deleted. If it repeats, only this occurrence is deleted.")
            }
    }

    private func eventRow(_ event: CalendarEvent) -> some View {
        HStack(alignment: .top) {
            Button {
                sheet = .detail(event)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.title).font(.callout)
                        if event.isHappeningNow() {
                            Text("Now").font(.caption2).fontWeight(.semibold)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.green.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                                .accessibilityLabel("Happening now")
                        }
                    }
                    Text(CalendarAgenda.timeRangeText(for: event))
                        .font(.caption).foregroundStyle(.secondary)
                    if let location = event.location, !location.isEmpty {
                        Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(event.calendarTitle).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if let link = event.meetingLink {
                Button(link.displayName) {
                    // Clear a stale failure first: a join that worked
                    // must not leave last time's error on screen.
                    joinError = nil
                    if !calendar.openMeetingLink(for: event) {
                        joinError = "Couldn’t open the meeting link."
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Button("Delete") { deleteTarget = event }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .foregroundStyle(.red)
        }
        .padding(.vertical, 4)
    }
}

/// The event details sheet: time, calendar, location, notes,
/// reminder and the meeting link, with Edit and Delete.
/// Edit reuses the create editor prefilled and saves one
/// occurrence only; the editor states that for repeating
/// events before the user saves.
private struct CalendarEventDetailView: View {
    @ObservedObject var calendar: CalendarService
    @Environment(\.dismiss) private var dismiss

    private let event: CalendarEvent
    private let onEdit: () -> Void
    @State private var deleteError: String?
    @State private var joinError: String?

    init(calendar: CalendarService, event: CalendarEvent, onEdit: @escaping () -> Void) {
        self.calendar = calendar
        self.event = event
        self.onEdit = onEdit
    }

    var body: some View {
        // , same shape as the editor: long notes scroll; the
        // close/Delete row stays outside the ScrollView so it can
        // never be pushed out of reach.
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(event.title).font(.headline)
                    Text(CalendarAgenda.timeRangeText(for: event))
                        .font(.callout).foregroundStyle(.secondary)
                    Text("Calendar: \(event.calendarTitle)")
                        .font(.callout).foregroundStyle(.secondary)
                    if let location = event.location, !location.isEmpty {
                        Text("Location: \(location)").font(.callout)
                    }
                    if let notes = event.notes, !notes.isEmpty {
                        Text(notes).font(.callout)
                    }
                    if let reminder = CalendarAgenda.reminderText(for: event) {
                        Text(reminder).font(.callout).foregroundStyle(.secondary)
                    }
                    if let link = event.meetingLink {
                        Button(link.displayName) {
                            joinError = nil
                            if !calendar.openMeetingLink(for: event) {
                                joinError = "Couldn’t open the meeting link."
                            }
                        }.buttonStyle(.borderedProminent)
                        if let joinError {
                            Text(joinError).font(.caption).foregroundStyle(.red)
                        }
                    } else if let url = event.url {
                        // A stored URL the detector cannot
                        // classify (Webex, a generic video link)
                        // Is still the user's link — show it as an
                        // "Open link" row, never as a Join button.
                        Button("Open link") {
                            joinError = nil
                            if !NSWorkspace.shared.open(url) {
                                joinError = "Couldn’t open that link."
                            }
                        }.buttonStyle(.bordered)
                        Text(url.absoluteString)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle)
                    }
                    if let deleteError {
                        Text(deleteError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Close", role: .cancel) { dismiss() }
                Button("Edit") { onEdit() }
                Button("Delete", role: .destructive) {
                    if calendar.delete(event) {
                        dismiss()
                    } else if let loadError = calendar.loadError {
                        // The old code always said "no longer
                        // in your calendar" — but delete sets
                        // loadError only on a real remove error, so
                        // that message lied about the cause. Show
                        // the service's own reason instead (same
                        // distinction as the agenda-row path).
                        deleteError = loadError
                    } else {
                        deleteError = "That event is no longer in your calendar, so it could not be deleted."
                        calendar.refresh()
                    }
                }
            }
            .padding(.top, 8)
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 260)
    }
}

/// The create/edit-event sheet (edit reuses this editor
/// prefilled). One reminder (a single EKAlarm) and one optional
/// meeting link, which the service stores on the event and the
/// detector classifies for the Join button.
private struct CalendarEventEditorView: View {
    @ObservedObject var calendar: CalendarService
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var isAllDay = false
    @State private var start = Date().addingTimeInterval(3600)
    @State private var end = Date().addingTimeInterval(7200)
    @State private var calendarIdentifier: String?
    @State private var location = ""
    @State private var notes = ""
    @State private var meetingLinkText = ""
    @State private var alarmMinutes: Int?
    @State private var errorMessage: String?
    /// Shown instead of dismissing when a saved event cannot
    /// appear in the agenda (it starts beyond the 7-day window, or
    /// has already ended). The sheet stays open with the message
    /// and a Done button, so the save is never a silent vanish.
    @State private var savedMessage: String?

    /// The event being edited, nil when creating.
    private let editing: CalendarEvent?

    init(calendar: CalendarService, editing: CalendarEvent? = nil) {
        self.calendar = calendar
        self.editing = editing
        if let editing {
            _title = State(initialValue: editing.title)
            _isAllDay = State(initialValue: editing.isAllDay)
            _start = State(initialValue: editing.startDate)
            _end = State(initialValue: editing.endDate)
            _calendarIdentifier = State(initialValue: editing.calendarIdentifier)
            _location = State(initialValue: editing.location ?? "")
            _notes = State(initialValue: editing.notes ?? "")
            _meetingLinkText = State(initialValue: editing.url?.absoluteString ?? "")
            // The earliest alarm, matching reminderText
            // the old code took.first of the unsorted array,
            // so the editor could open on a different reminder
            // from the one the detail row shows.
            _alarmMinutes = State(initialValue: editing.alarmMinutesBefore.sorted().first)
        } else {
            // Default target: the first writable calendar, in the
            // service's sorted order. The picker below can change it.
            _calendarIdentifier = State(initialValue: calendar.calendars.first?.identifier)
        }
    }

    var body: some View {
        // The fields scroll; Save/Cancel sit outside the
        // scrollView so they can never be pushed out of reach on a
        // small display or with larger text (same class as).
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(editing == nil ? "New event" : "Edit event").font(.headline)
                    if let editing, editing.isRecurring {
                        Text("This event repeats. Saving changes only this one occurrence; the rest of the series is unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let editing, editing.alarmMinutesBefore.count > 1 {
                        Text("This event has \(editing.alarmMinutesBefore.count) reminders. Saving keeps the one chosen below.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                    Toggle("All-day event", isOn: $isAllDay)
                    if isAllDay {
                        DatePicker("Date", selection: $start, displayedComponents: [.date])
                    } else {
                        DatePicker("Starts", selection: $start)
                        DatePicker("Ends", selection: $end)
                    }
                    if let editing,
                       !calendar.calendars.contains(where: { $0.identifier == editing.calendarIdentifier }) {
                        // The event lives on a calendar
                        // NotchDesk cannot write to (or no longer
                        // sees). Show where it lives and do not
                        // offer a move — silently re-defaulting
                        // the picker would relocate the event on
                        // save without the user choosing that.
                        Text("Calendar: \(editing.calendarTitle)")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if calendar.calendars.isEmpty {
                        Text("No writable calendar was found on this Mac, so the event can’t be saved yet. Check that at least one calendar is enabled in Calendar.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Picker("Calendar", selection: $calendarIdentifier) {
                            ForEach(calendar.calendars) { choice in
                                Text(choice.title).tag(Optional(choice.identifier))
                            }
                        }
                    }
                    TextField("Location (optional)", text: $location).textFieldStyle(.roundedBorder)
                    TextField("Meeting link, e.g. a Zoom or Meet URL (optional)", text: $meetingLinkText)
                        .textFieldStyle(.roundedBorder)
                    TextField("Notes (optional)", text: $notes).textFieldStyle(.roundedBorder)
                    Picker("Reminder", selection: $alarmMinutes) {
                        Text("No reminder").tag(nil as Int?)
                        Text("At the start time").tag(0 as Int?)
                        Text("5 minutes before").tag(5 as Int?)
                        Text("15 minutes before").tag(15 as Int?)
                        Text("30 minutes before").tag(30 as Int?)
                        Text("1 hour before").tag(60 as Int?)
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(.red)
                    }
                    if let savedMessage {
                        Text(savedMessage).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            // Once saved, the fields are a record of what was
            // saved, not a live edit — disable them so changing
            // them cannot look like a second, unsaved edit.
            .disabled(savedMessage != nil)
            HStack {
                Spacer()
                if savedMessage == nil {
                    Button("Cancel", role: .cancel) { dismiss() }
                    Button("Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                } else {
                    Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                }
            }
            .padding(.top, 8)
        }
        .padding(20)
        // 480 was the full panel height before sheet chrome
        // on a small display the editor clipped. 440 matches
        // the Automation/Workspace editors (class).
        .frame(minWidth: 460, minHeight: 440)
        // The picker selection is captured once in init, but
        // the writable-calendar list can change while the sheet is
        // open (a refresh, a calendar deleted in the Calendar app).
        // Re-default only when the current selection is no longer
        // in the list — never override a selection the user made
        // that is still valid — and default from nil when the list
        // first arrives.
        .onChange(of: calendar.calendars) { _, newCalendars in
            // Never re-default away from the calendar an
            // edited event already lives on.
            if let editing, calendarIdentifier == editing.calendarIdentifier {
                return
            }
            if let id = calendarIdentifier {
                if !newCalendars.contains(where: { $0.identifier == id }) {
                    calendarIdentifier = newCalendars.first?.identifier
                }
            } else {
                calendarIdentifier = newCalendars.first?.identifier
            }
        }
    }

    /// Save is disabled only when there is nothing valid to save
    /// with: no title, or no writable calendar. Every other problem
    /// (end before start, bad link) is reported by the service on
    /// save, with its exact reason.
    private var canSave: Bool {
        // Editing needs no writable-calendar list: the event
        // already lives somewhere, and saving in place must
        // stay possible.
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (editing != nil || !calendar.calendars.isEmpty)
    }

    private func save() {
        let cleanLink = meetingLinkText.trimmingCharacters(in: .whitespacesAndNewlines)
        var meetingURL: URL?
        if !cleanLink.isEmpty {
            // The same rule as MeetingLinkDetector, which
            // the panel uses everywhere else — a bare
            // "zoom.us/j/123" is a joinable link, and the sheet
            // must not reject it for lacking a scheme. First ask
            // the detector (it also finds a link glued to a label,
            // E.g. "Meeting:https://zoom.us/j/123"); otherwise
            // prepend https:// and accept any parseable web URL —
            // A non-meeting URL is stored visibly, not silently:
            // The detail view shows it as an "Open link" row
            // , never as a Join button.
            if let link = MeetingLinkDetector.link(in: cleanLink) {
                meetingURL = link.url
            } else {
                let candidate = cleanLink.contains("://") ? cleanLink : "https://" + cleanLink
                guard let url = URL(string: candidate),
                      (url.scheme == "https" || url.scheme == "http"),
                      let host = url.host, !host.isEmpty else {
                    errorMessage = "That meeting link doesn’t look like a web link — check it starts with https:// or a provider domain like zoom.us."
                    return
                }
                meetingURL = url
            }
        }
        // The end is passed through as the user set it: if it is at
        // or before the start, the service validation says so
        // ("The end time must be after the start time.") instead of
        // the sheet silently inventing a different end time.
        let result: Result<CalendarEvent, CalendarSaveError>
        if let editing {
            result = calendar.updateEvent(
                editing, title: title, start: start, end: end, isAllDay: isAllDay,
                calendarIdentifier: calendarIdentifier, location: location, notes: notes,
                meetingURL: meetingURL, alarmMinutesBefore: alarmMinutes)
        } else {
            result = calendar.createEvent(
                title: title, start: start, end: end, isAllDay: isAllDay,
                calendarIdentifier: calendarIdentifier, location: location, notes: notes,
                meetingURL: meetingURL, alarmMinutesBefore: alarmMinutes)
        }
        switch result {
        case .success(let created):
            // A saved event clears any earlier error: the sheet
            // stays open for the confirmation below, and a stale
            // error next to it would be two contradictory verdicts.
            errorMessage = nil
            // The agenda only shows the next 7 days
            // including today. An event saved beyond that window
            // or one that has already ended — is in the system
            // Calendar app, but the panel cannot show it, so a
            // silent dismiss reads as a failed save. Say where it
            // went instead of dismissing; the Done button (in
            // place of Save/Cancel while this message shows)
            // Closes the sheet.
            let windowEnd = Calendar.current.date(
                byAdding: .day, value: CalendarService.fetchDaysAhead,
                to: Calendar.current.startOfDay(for: Date()))
            if let windowEnd, created.startDate >= windowEnd {
                savedMessage = "Saved to Calendar — it starts more than 7 days from now, so it will appear here closer to the date."
            } else if created.endDate <= Date() {
                savedMessage = "Saved to Calendar — it has already ended, so it won’t appear in the upcoming list."
            } else {
                dismiss()
            }
        case .failure(let error):
            errorMessage = error.message
        }
    }
}
