import AppKit
import NotchDeskCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared bits

/// empty / error / loading states use ContentUnavailableView (r15).
struct PanelHeader: View {
    var title: String
    var body: some View {
        Text(title)
            .font(.system(size: DesignTokens.titleSize, weight: .semibold, design: .rounded))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 14)
    }
}

// MARK: - Home Dashboard

struct DashboardView: View {
    @ObservedObject var appState: AppState
    /// Observed directly, not through AppState — AppState does not
    /// forward this object's objectWillChange (open), so the
    /// Dashboard would not redraw when the active workspace changes
    /// (same pattern as SnippetsPanelView).
    @ObservedObject private var workspaces: WorkspaceService
    /// Observed directly, like workspaces above: the dashboard
    /// card must redraw when events or the access state change.
    /// (AppState forwards calendar/workspaces since; direct
    /// observation stays correct and costs nothing.)
    @ObservedObject private var calendar: CalendarService
    /// Observed directly: the timer is one of the three
    /// services AppState deliberately does NOT forward (its
    /// remaining publishes every second), so the Focus card
    /// reading appState.timer through AppState alone froze.
    @ObservedObject private var timer: TimerService

    init(appState: AppState) {
        self.appState = appState
        _workspaces = ObservedObject(wrappedValue: appState.workspaces)
        _calendar = ObservedObject(wrappedValue: appState.calendar)
        _timer = ObservedObject(wrappedValue: appState.timer)
    }

    /// The next wall-clock minute boundary, so the
    /// timelineView clock ticks exactly when the minute changes
    /// instead of drifting up to a minute behind real time.
    private var nextMinuteBoundary: Date {
        Calendar.current.nextDate(after: Date(), matching: DateComponents(second: 0),
                                  matchingPolicy: .nextTime) ?? Date()
    }

    /// Whether the active workspace shows a widget. With no active
    /// workspace the dashboard shows every widget; an active
    /// workspace shows only its own set, in its stored order (the
    /// sections below are fixed in that order — per-workspace
    /// ordering is customisation work, not claimed here).
    private func shows(_ widget: WorkspaceWidget) -> Bool {
        guard let ids = workspaces.activeWorkspace?.widgetIDs else { return true }
        return ids.contains(widget.rawValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader(title: "Good \(daypart), \(displayName)")
            if let active = workspaces.activeWorkspace {
                HStack {
                    Text("Workspace: \(active.name)").font(.caption).foregroundStyle(.secondary)
                    Button("Change") { appState.activePanel = .workspaces }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
            }
            if shows(.clock) || shows(.focus) {
                HStack(spacing: 12) {
                    if shows(.clock) {
                        // The clock used to render Date
                        // once in the body and never update — an
                        // open idle dashboard showed a stale time.
                        // TimelineView redraws every minute, aligned
                        // to the wall-clock minute boundary.
                        TimelineView(.periodic(from: nextMinuteBoundary, by: 60)) { context in
                            VStack(alignment: .leading) {
                                Text(context.date, style: .date).font(.system(size: DesignTokens.bodySize))
                                Text(context.date, style: .time).font(.system(size: 28, weight: .bold, design: .rounded)).monospacedDigit()
                            }
                        }
                    }
                    Spacer()
                    if shows(.focus) {
                        // Render in idle too — a focus-only
                        // workspace dashboard was blank until a
                        // session was already running.
                        VStack(alignment: .trailing) {
                            Text("Focus").font(.caption)
                            if timer.phase == .idle {
                                Button("Start focus") { timer.startWork() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            } else if timer.phase == .stopwatch {
                                // The stopwatch counts up — "0
                                // min left" would be a lie.
                                Text("Stopwatch · \(Int(timer.stopwatchElapsed / 60)) min")
                                    .font(.system(size: DesignTokens.bodySize, weight: .semibold))
                            } else if timer.phase == .paused, timer.pausedPhase == .stopwatch {
                                Text("Stopwatch paused · \(Int(timer.stopwatchElapsed / 60)) min")
                                    .font(.system(size: DesignTokens.bodySize, weight: .semibold))
                            } else {
                                Text(timer.phase == .paused
                                     ? "Paused · \(Int(timer.remaining / 60)) min left"
                                     : "\(Int(timer.remaining / 60)) min left")
                                    .font(.system(size: DesignTokens.bodySize, weight: .semibold))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            if shows(.overdueTasks), !appState.tasks.overdueTasks.isEmpty {
                // Proper plural — "1 overdue task", never
                // "1 overdue task(s)".
                let overdueCount = appState.tasks.overdueTasks.count
                Label("\(overdueCount) overdue \(overdueCount == 1 ? "task" : "tasks")", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            if shows(.calendar) {
                calendarCard
            }
            if shows(.recent) {
                Text("Recent").font(.headline).padding(.horizontal, 16)
                if appState.clipboard.items.isEmpty && appState.notes.notes.isEmpty {
                    ContentUnavailableView("Nothing yet", systemImage: "tray",
                                           description: Text("Copy something or write a note — it will show up here."))
                } else {
                    List {
                        ForEach(appState.clipboard.items.prefix(3)) { item in
                            // Recent rows are tappable — a
                            // Clipboard row opens the Clipboard panel
                            // scrolled to that item (pendingClipboardItemID),
                            // A note row opens Notes with it selected.
                            Button {
                                appState.pendingClipboardItemID = item.id
                                appState.activePanel = .clipboard
                            } label: {
                                Text(item.preview).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                        }
                        ForEach(appState.notes.notes.prefix(3)) { note in
                            Button {
                                appState.pendingNoteID = note.id
                                appState.activePanel = .notes
                            } label: {
                                Text(note.title).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                        }
                    }.listStyle(.plain)
                }
            }
            Spacer()
            if shows(.quickActions) {
                HStack {
                    Button("Clipboard") { appState.activePanel = .clipboard }
                    // "New note" only switched panels. It
                    // now creates and selects a note, like the
                    // Search command and onboarding do.
                    Button("New note") {
                        let note = appState.notes.create(body: "")
                        appState.pendingNoteID = note.id
                        appState.activePanel = .notes
                    }
                    Button("Focus") { appState.activePanel = .timer }
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The dashboard card had no refresh on appear at all,
        // so its "Now" badges and past events went stale the same
        // way as the panel's. Re-read when the dashboard is shown.
        .onAppear { calendar.refresh() }
    }

    /// The dashboard calendar card: the next 3
    /// upcoming events when connected, or the honest not-connected
    /// / access-off state with a way to the Calendar panel, which
    /// owns the Connect / System Settings actions. The card never
    /// blocks the dashboard: every state renders, and the card is
    /// hidden entirely when the active workspace turns the widget
    /// off. Event rows name the day ("Tomorrow · 09:00 – 10:30")
    /// Because the next 3 events can span several days and a bare
    /// time would be ambiguous.
    private var calendarCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Upcoming").font(.headline)
                Spacer()
                Button("View all") { appState.activePanel = .calendar }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            switch calendar.accessState {
            case .notAsked:
                Text("Connect your calendar to see meetings here.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Connect calendar") { appState.activePanel = .calendar }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            case .denied:
                Text("Calendar access is off — upcoming meetings can’t be shown.")
                    .font(.callout).foregroundStyle(.secondary)
            case .writeOnly:
                Text("Calendar access is write-only — events can’t be shown here.")
                    .font(.callout).foregroundStyle(.secondary)
            case .granted:
                if calendar.events.isEmpty {
                    Text("No upcoming events").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(calendar.events.prefix(3)) { event in
                        Button {
                            appState.activePanel = .calendar
                        } label: {
                            HStack(spacing: 6) {
                                Text("\(CalendarAgenda.sectionTitle(for: CalendarAgenda.sectionDate(for: event, now: Date()), now: Date())) · \(CalendarAgenda.timeRangeText(for: event))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(event.title).font(.callout).lineLimit(1)
                                if event.isHappeningNow() {
                                    Text("Now").font(.caption2).fontWeight(.semibold)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.green.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var daypart: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour { case 5..<12: return "morning"; case 12..<17: return "afternoon"; case 17..<22: return "evening"; default: return "night" }
    }

    /// The macOS account holder's first name.
    /// Falls back to "there" when unavailable.
    private var displayName: String {
        let full = NSFullUserName()
        let first = full.components(separatedBy: " ").first ?? ""
        return first.isEmpty ? "there" : first
    }
}

// MARK: - Universal Search + Launcher

struct SearchPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly (open): the file-index state lines
    /// must update when gathering finishes.
    @ObservedObject private var search: SearchService
    @Binding var query: String
    @State private var selection: String?
    /// Result of the last action, shown in the panel (
    /// failed opens and whitespace copies used to look done,
    /// and a successful copy gave no feedback at all).
    @State private var actionMessage: String?
    /// Results are computed once per query change, not in the
    /// view body per render (body evaluated the search
    /// twice per render, and any unrelated state change
    /// re-ran it).
    @State private var results: [SearchService.Result] = []

    init(appState: AppState, query: Binding<String>) {
        self.appState = appState
        _search = ObservedObject(wrappedValue: appState.search)
        _query = query
    }

    private func recompute() {
        results = appState.search.search(
            query, notes: appState.notes.notes,
            clipboard: appState.clipboard.items, snippets: appState.snippets.snippets,
            tasks: appState.tasks.tasks, workspaces: appState.workspaces.workspaces,
            recipes: appState.automation.recipes,
            events: appState.calendar.events)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search apps, files, notes, tasks…", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: DesignTokens.bodySize))
                .padding(.horizontal, 16)
                .padding(.top, 14)
            if let actionMessage {
                Label(actionMessage, systemImage: "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 16)
            }
            if search.fileIndexGathering {
                Text("Indexing files… file results may be incomplete for a moment.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            } else if search.fileIndexTruncated {
                Text("File results are limited to the first \(SearchService.fileCacheCap) files.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if query.isEmpty {
                ContentUnavailableView("Search everything", systemImage: "magnifyingglass",
                                       description: Text("Type to search apps, files, notes, tasks, snippets, workspaces and clipboard. Try a calculation like 12*34."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                List(results, id: \.id, selection: $selection) { result in
                    Button { perform(result) } label: {
                        VStack(alignment: .leading) {
                            Text(result.title).lineLimit(1)
                            if let sub = result.subtitle { Text(sub).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                // Arrow-key selection used to do nothing —
                // the binding was never read. Return now runs the
                // selected result, so keyboard-only search works.
                .onSubmit {
                    guard let id = selection,
                          let result = results.first(where: { $0.id == id }) else { return }
                    perform(result)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // The query is NOT cleared here — it lives in
            // the parent (NotchPanelView) and survives panel
            // switches, so returning to Search shows the last
            // Search. The old `query = ""` wiped it on every
            // switch, forcing a retype.
            actionMessage = nil
            // A newly installed app appears without a
            // relaunch (stale-checked, not per open).
            appState.search.refreshInstalledAppsIfStale()
            recompute()
        }
        .onChange(of: query) { _, _ in recompute() }
    }

    private func perform(_ result: SearchService.Result) {
        actionMessage = nil
        let succeeded = appState.search.perform(result, appState: appState)
        switch result.action {
        case .pasteClipboard:
            if succeeded {
                appState.collapsePanel()
            } else {
                // Auto-paste was requested but Accessibility is
                // denied: say so plainly instead of
                // pretending it worked.
                actionMessage = "Auto-paste needs Accessibility — the item was copied instead. Press ⌘V to paste, or enable it in Privacy Centre."
            }
        case .copyText:
            // Stay open with feedback: collapsing would
            // hide whether anything was copied.
            actionMessage = succeeded
                ? "Copied — press ⌘V to paste."
                : "Nothing to copy — that text is empty. Your clipboard is unchanged."
        case .openNote:
            appState.activePanel = .notes
        case .openPanel, .runCommand, .restoreWorkspace:
            // The action already switched the panel (or quit);
            // stay open so the user sees the result. A failed
            // restore or command must still say so —
            // perform no longer reports success for a workspace
            // that is gone or a command that never ran.
            if !succeeded {
                switch result.action {
                case .restoreWorkspace:
                    actionMessage = "That workspace no longer exists."
                case .runCommand:
                    actionMessage = "That command couldn’t run."
                default:
                    break
                }
            }
        case .launchApp, .openFile:
            if succeeded {
                appState.collapsePanel()
            } else {
                actionMessage = "Couldn’t open “\(result.title)” — it may have been moved or deleted."
            }
        }
    }
}

// MARK: - Clipboard Manager

struct ClipboardPanelView: View {
    @ObservedObject var appState: AppState
    @State private var query = ""
    @State private var showClearConfirm = false
    /// The item a dashboard Recent tap asked for — the
    /// row is highlighted until the timer below clears it.
    @State private var highlightedItemID: UUID?
    @State private var highlightTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PanelHeader(title: "Clipboard")
                Spacer()
                Button("Clear") { showClearConfirm = true }
                    .buttonStyle(.bordered)
                    .padding(.trailing, 12)
                    .confirmationDialog("Clear clipboard history?", isPresented: $showClearConfirm) {
                        Button("Clear all", role: .destructive) { appState.clipboard.clearAll() }
                    } message: {
                        Text("Items move to trash for 30 days. Pinned items are kept.")
                    }
            }
            TextField("Search clipboard", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
            ServiceErrorBanner(loadFailed: appState.clipboard.loadFailed,
                               loadMessage: "Couldn’t load clipboard history. It is still saved on this Mac.",
                               saveError: appState.clipboard.saveError) { appState.clipboard.reload() }
            if let message = appState.clipboardActionMessage {
                Label(message, systemImage: "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 16)
            }
            if appState.clipboard.isPaused {
                Label("Capture paused", systemImage: "pause.circle").padding(.horizontal, 16)
            }
            let items = appState.clipboard.search(query)
            if items.isEmpty {
                // An empty search and an empty history are
                // different states — they used to share one
                // message, so searching a full history for
                // something absent claimed the history was empty.
                if query.isEmpty || appState.clipboard.items.isEmpty {
                    ContentUnavailableView("Clipboard is empty", systemImage: "doc.on.clipboard",
                                           description: Text("Copy something and it appears here. Passwords and codes are never stored."))
                } else {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                           description: Text("Nothing in your clipboard history matches \"\(query)\"."))
                }
                // Trash below the empty state — with no List
                // there is nothing to overflow.
                if !appState.clipboard.trashedItems.isEmpty {
                    trashGroup
                        .padding(.horizontal, 16)
                }
            } else {
                // ScrollViewReader so a dashboard Recent tap
                // can scroll the panel to the item it asked for.
                ScrollViewReader { proxy in
                    List {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.preview).lineLimit(2)
                                    if let app = item.sourceApp { Text(app).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                if index < 9 {
                                    Text("⌘\(index + 1)").font(.caption2).foregroundStyle(.secondary)
                                }
                                Button { appState.clipboard.pin(item) } label: {
                                    Image(systemName: item.pinned ? "pin.fill" : "pin")
                                }.buttonStyle(.plain).accessibilityLabel(item.pinned ? "Unpin" : "Pin")
                                // Paste itself, plus ⌘1–9 sequential
                                // paste on the first nine rows. The panel
                                // used to offer Copy only, so "paste" meant
                                // copy, switch app, ⌘V by hand.
                                Button("Paste") { paste(item) }
                                    .buttonStyle(.borderedProminent)
                                    .keyboardShortcut(index < 9
                                        ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                                        : nil)
                                Button("Copy") { appState.clipboard.copy(item) }.buttonStyle(.bordered)
                            }
                            .listRowBackground(Group {
                                if highlightedItemID == item.id { Color.accentColor.opacity(0.15) }
                            })
                            .contextMenu {
                                Button("Paste") { paste(item) }
                                Button("Paste as plain text") { paste(item, plainText: true) }
                                    .disabled(item.text == nil)
                                Button("Copy") { appState.clipboard.copy(item) }
                                Button("Copy as plain text") {
                                    if !appState.clipboard.copyPlainText(item) {
                                        appState.clipboardActionMessage = "That item has no plain-text form. Your clipboard is unchanged."
                                    }
                                }
                                .disabled(item.text == nil)
                                Button("Delete", role: .destructive) { appState.clipboard.delete(item) }
                            }
                        }
                        // Trash lives INSIDE the List now, as
                        // A trailing section — it used to sit below
                        // the List in the fixed-height panel, where
                        // the List took all the room and the trash
                        // overflowed past the bottom instead of
                        // scrolling. Inside the List it scrolls
                        // with the items and can never overflow.
                        if !appState.clipboard.trashedItems.isEmpty {
                            Section {
                                trashGroup
                            }
                        }
                    }
                    .listStyle(.plain)
                    .onAppear { scrollToPendingItem(proxy: proxy) }
                    .onChange(of: appState.pendingClipboardItemID) { _, _ in scrollToPendingItem(proxy: proxy) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { appState.clipboard.loadTrashed() }
        .onDisappear { appState.clipboardActionMessage = nil }
    }

    /// Paste from the panel: success collapses the panel
    /// (the paste lands in the frontmost app); denial stays open
    /// with the copy-then-⌘V explanation at the point of use.
    private func paste(_ item: ClipboardItem, plainText: Bool = false) {
        if appState.clipboard.paste(item, plainText: plainText) {
            appState.clipboardActionMessage = nil
            appState.collapsePanel()
        } else if plainText && item.text == nil {
            appState.clipboardActionMessage = "That item has no plain-text form. Your clipboard is unchanged."
        } else {
            appState.clipboardActionMessage = "Copied — press ⌘V to paste. Auto-paste needs Accessibility; turn it on in Privacy Centre."
        }
    }

    /// Trash (30 days, restorable). Used
    /// twice: below the empty state when there is no List, and
    /// as a trailing List section when there is one —
    /// one definition so the two can never drift.
    private var trashGroup: some View {
        DisclosureGroup("Trash (\(appState.clipboard.trashedItems.count))") {
            ForEach(appState.clipboard.trashedItems) { item in
                HStack {
                    Text(item.preview).lineLimit(1)
                    Spacer()
                    Button("Restore") { appState.clipboard.restore(item) }.buttonStyle(.bordered)
                }
            }
        }
    }

    /// Scrolls to the clipboard item a dashboard Recent
    /// tap asked for (AppState.pendingClipboardItemID) and
    /// highlights it briefly. Consumes the ID either way, so a
    /// stale or trashed item never scrolls on a later visit
    /// (pattern). The search query is cleared first — a
    /// filtered list may not contain the row at all — and the
    /// scroll waits a runloop turn so the unfiltered list has
    /// rendered before the row is looked up.
    private func scrollToPendingItem(proxy: ScrollViewProxy) {
        guard let id = appState.consumePendingClipboardItemID() else { return }
        guard appState.clipboard.items.contains(where: { $0.id == id }) else { return }
        query = ""
        highlightedItemID = id
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(id, anchor: .center) }
        }
        highlightTask?.cancel()
        highlightTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            highlightedItemID = nil
        }
    }
}

// MARK: - Notes Manager

struct NotesPanelView: View {
    @ObservedObject var appState: AppState
    @State private var query = ""
    @State private var selectedID: UUID?
    @State private var draft = ""
    /// Keyboard focus for the editor — set only when a
    /// note arrives via pendingNoteID (quick-note hotkey,
    /// Search, dashboard), never on a plain list tap, so
    /// browsing the list does not steal the focus.
    @FocusState private var editorFocused: Bool
    /// Debounce task for autosave: the old code wrote to
    /// SQLite on every keystroke. Now saves run 0.5 s after the user
    /// stops typing.
    @State private var saveTask: Task<Void, Never>?
    /// Tag filter (tags come from `#tag` words in note
    /// bodies — NoteParsing.tags). Nil = all notes.
    @State private var selectedTag: String?
    /// Editor selection, so "Make task" uses the selected
    /// text or the line the cursor is on — the old code always
    /// passed the note's FIRST line. Reset on every note switch
    /// so a stale selection from the previous note can never be
    /// read against the new draft.
    @State private var selection: TextSelection?
    /// Import/export result, shown under the search field.
    /// A failed export/import must be visible, never silent.
    @State private var ioMessage: String?

    private var allTags: [String] {
        Array(Set(appState.notes.notes.flatMap(\.tags))).sorted()
    }

    private var visibleNotes: [Note] {
        let searched = appState.notes.search(query)
        // A tag that no longer exists (its last note was edited)
        // Filters nothing instead of hiding every note.
        guard let tag = selectedTag, allTags.contains(tag) else { return searched }
        return searched.filter { $0.tags.contains(tag) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PanelHeader(title: "Notes")
                Spacer()
                // Markdown/plain-text export + import were
                // missing from the UI (exportMarkdown had zero
                // call sites, import did not exist).
                Menu("Export / Import") {
                    Button("Export as Markdown…") { exportNotes(markdown: true) }
                    Button("Export as plain text…") { exportNotes(markdown: false) }
                    Divider()
                    Button("Import notes…") { importNotes() }
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                Button("New") { let n = appState.notes.create(); selectedID = n.id; draft = ""; selection = nil }
                    .buttonStyle(.bordered)
                    .padding(.trailing, 12)
            }
            TextField("Search notes", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
            if let ioMessage {
                Text(ioMessage).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            // Tag filter chips. Tags are `#tag` words in
            // note bodies; tapping one filters the list.
            if !allTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("All") { selectedTag = nil }
                            .buttonStyle(.bordered)
                            .tint(selectedTag == nil ? .accentColor : nil)
                        ForEach(allTags, id: \.self) { tag in
                            Button("#\(tag)") { selectedTag = tag }
                                .buttonStyle(.bordered)
                                .tint(selectedTag == tag ? .accentColor : nil)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            ServiceErrorBanner(loadFailed: appState.notes.loadFailed,
                               loadMessage: "Couldn’t load your notes. They are still saved on this Mac.",
                               saveError: appState.notes.saveError) { appState.notes.reload() }
            HStack(alignment: .top, spacing: 0) {
                List(visibleNotes, selection: $selectedID) { note in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.title).lineLimit(1)
                        if !note.tags.isEmpty {
                            Text(note.tags.map { "#\($0)" }.joined(separator: " "))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(note.id)
                }
                .listStyle(.plain)
                .frame(width: 150)
                if let id = selectedID, let note = appState.notes.notes.first(where: { $0.id == id }) {
                    VStack(alignment: .leading) {
                        TextEditor(text: $draft, selection: $selection)
                            .font(.system(size: DesignTokens.bodySize))
                            .focused($editorFocused)
                            .onChange(of: draft) { _, new in
                                saveTask?.cancel()
                                // Re-register on every draft change so the
                                // terminate/resign-active flush
                                // always captures the current draft; this
                                // runs before the guard below so the
                                // closure is never stale from a previous
                                // note, even when the draft was just reset
                                // to the persisted body.
                                registerDraftFlush()
                                // Only schedule a save when the
                                // draft actually differs from the persisted
                                // body. The draft is reset programmatically
                                // to note.body on every selection change
                                // (and onAppear), and that reset fires this
                                // handler — scheduling an unguarded update
                                // that bumped updatedAt and reordered the
                                // list ~500 ms after every switch. The
                                // service-level guard in NotesService.
                                // Update is the backstop; this guard
                                // avoids scheduling the task at all.
                                guard new != note.body else { return }
                                saveTask = Task {
                                    try? await Task.sleep(for: .milliseconds(500))
                                    guard !Task.isCancelled else { return }
                                    appState.notes.update(note, body: new)
                                }
                            }
                            .onAppear { draft = note.body }
                        HStack {
                            // The task comes from the selected
                            // text or the cursor's line (⌘⏎), not
                            // always the note's first line.
                            Button("Make task") {
                                _ = appState.tasks.createFromNote(note, selectedLine: selectedLineForTask())
                            }
                            .buttonStyle(.bordered)
                            .keyboardShortcut(.return, modifiers: .command)
                            .help("Make a task from the selected text or the line the cursor is on (⌘⏎)")
                            Button(note.pinned ? "Unpin" : "Pin") { appState.notes.togglePin(note) }.buttonStyle(.bordered)
                            Spacer()
                            Button("Delete", role: .destructive) { appState.notes.trash(note); selectedID = nil }.buttonStyle(.bordered)
                        }.padding(.horizontal, 8)
                    }
                } else {
                    ContentUnavailableView("Pick a note", systemImage: "note.text",
                                           description: Text("Or create a new one. Notes save automatically."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Reset the draft from the NEWLY selected note: the
            // old onChange was attached to the TextEditor and captured the
            // old `note`, so switching notes could overwrite the draft
            // with the previous note's body.
            // Flush the pending autosave for the OUTGOING note FIRST
            // : the debounce task is cancelled when the
            // selection changes, so without this synchronous flush the
            // keystrokes typed within 500 ms of switching notes were
            // never written to SQLite — silent content loss. `oldID`
            // (not the already-updated `selectedID` state) identifies
            // the outgoing note; a trashed note is no longer in
            // `notes.notes`, so the flush correctly skips it instead of
            // resurrecting it.
            .onChange(of: selectedID) { oldID, newID in
                saveTask?.cancel()
                saveTask = nil
                // The editor selection belongs to the outgoing
                // note's draft — never read it against the new one.
                selection = nil
                if let oldID, let oldNote = appState.notes.notes.first(where: { $0.id == oldID }),
                   oldNote.body != draft {
                    appState.notes.update(oldNote, body: draft)
                }
                if let newID, let note = appState.notes.notes.first(where: { $0.id == newID }) {
                    draft = note.body
                }
                // The draft now belongs to the newly selected
                // note — re-register the terminate flush so it captures
                // this note and draft, not the outgoing one. (The draft
                // reset above also fires onChange(of: draft), which
                // re-registers; this call covers the case where the
                // reset value equals the previous draft and that
                // handler does not fire.)
                registerDraftFlush()
            }
            // Backstop for the same loss: if the panel is left
            // while a debounced save is still pending, write the draft
            // now instead of dropping it.
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                if let id = selectedID, let note = appState.notes.notes.first(where: { $0.id == id }),
                   note.body != draft {
                    appState.notes.update(note, body: draft)
                }
                // The draft is flushed (or was already
                // persisted), so no pending draft remains for the
                // terminate/resign-active flush to write.
                appState.flushPendingNoteDraft = nil
            }
            // Trash (30 days, restorable —,; mirror
            // of the clipboard trash). Before this, Delete set
            // trashed_at and the note was gone from the UI for
            // good, though the row stayed on disk forever.
            if !appState.notes.trashedNotes.isEmpty {
                DisclosureGroup("Trash (\(appState.notes.trashedNotes.count))") {
                    ForEach(appState.notes.trashedNotes) { note in
                        HStack {
                            Text(note.title).lineLimit(1)
                            Spacer()
                            Button("Restore") { appState.notes.restore(note) }.buttonStyle(.bordered)
                        }
                    }
                    Text("Trashed notes are kept for 30 days, then deleted.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            appState.notes.loadTrashed()
            selectPendingNoteIfNeeded()
            // Register the flush as soon as the panel exists,
            // so a quit before any keystroke still finds a (no-op)
            // Closure rather than a stale one from a previous visit.
            registerDraftFlush()
        }
        .onChange(of: appState.pendingNoteID) { _, _ in selectPendingNoteIfNeeded() }
    }

    /// Registers the current draft with AppState so an app quit (or the
    /// app resigning active) can flush it. The draft lives in
    /// this view's @State and the autosave is debounced 0.5 s, so typing
    /// then quitting inside the window would otherwise lose the
    /// keystrokes —.onDisappear is not guaranteed to run before
    /// termination. The closure captures the draft and selection as
    /// values, so it is re-registered on every draft and selection
    /// change; it captures appState weakly so the closure AppState
    /// holds cannot form a retain cycle with AppState itself.
    private func registerDraftFlush() {
        let draft = draft
        let selectedID = selectedID
        appState.flushPendingNoteDraft = { [weak appState] in
            guard let appState else { return }
            if let id = selectedID,
               let note = appState.notes.notes.first(where: { $0.id == id }),
               note.body != draft {
                appState.notes.update(note, body: draft)
            }
        }
    }

    /// Selects the note a search result asked for:
    /// SearchService sets AppState.pendingNoteID when the user picks an
    /// "open note" result; this panel consumes it here.
    /// ConsumePendingNoteID clears it either way and returns
    /// nil for an expired ID, so a stale pending ID can
    /// neither retry forever nor reselect on an unrelated visit.
    private func selectPendingNoteIfNeeded() {
        guard let id = appState.consumePendingNoteID() else { return }
        guard appState.notes.notes.contains(where: { $0.id == id }) else { return }
        selectedID = id
        // A note that arrives via pendingNoteID (quick-note
        // Hotkey, search, dashboard) is one the user wants to
        // TYPE in — focus the editor, so capture is one step.
        editorFocused = true
    }

    /// The line "Make task" should use: the selected text
    /// (its first non-empty line) when there is a selection, else
    /// the line the cursor is on, else nil — NotesService then
    /// falls back to the note title. The selection is reset on
    /// every note switch, and the bounds guard means a stale
    /// selection can only ever yield nil, never a crash.
    private func selectedLineForTask() -> String? {
        guard let selection else { return nil }
        let range: Range<String.Index>?
        switch selection.indices {
        case .selection(let r): range = r
        case .multiSelection(let set): range = set.ranges.first
        @unknown default: range = nil
        }
        guard let range,
              range.lowerBound >= draft.startIndex,
              range.upperBound <= draft.endIndex else { return nil }
        if !range.isEmpty {
            let selected = String(draft[range])
            return selected.components(separatedBy: .newlines)
                .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let offset = draft.distance(from: draft.startIndex, to: range.lowerBound)
        return NoteParsing.line(in: draft, atCharacterOffset: offset)
    }

    /// Exports every note as Markdown or plain text.
    /// A write failure is shown, never swallowed; cancelling
    /// the save panel shows nothing.
    private func exportNotes(markdown: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = markdown ? "notchdesk-notes.md" : "notchdesk-notes.txt"
        panel.allowedContentTypes = markdown
            ? [UTType(filenameExtension: "md") ?? .plainText]
            : [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = markdown ? appState.notes.exportMarkdown() : appState.notes.exportPlainText()
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            ioMessage = "Exported \(appState.notes.notes.count) note(s) to \(url.lastPathComponent)."
        } catch {
            ioMessage = "Couldn’t export notes: \(error.localizedDescription)"
        }
    }

    /// Imports notes from Markdown/plain-text files:
    /// Each file's `---`-separated chunks become notes (the
    /// export format), a file without separators becomes one
    /// note. Unreadable files are named in the result message.
    private func importNotes() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK else { return }
        var imported = 0
        var failures: [String] = []
        for url in panel.urls {
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                imported += appState.notes.importNotes(from: text)
            } catch {
                failures.append(url.lastPathComponent)
            }
        }
        if failures.isEmpty {
            ioMessage = imported == 0
                ? "Nothing to import — the file was empty."
                : "Imported \(imported) note(s)."
        } else {
            ioMessage = "Imported \(imported) note(s). Couldn’t read: \(failures.joined(separator: ", "))."
        }
    }
}

// MARK: - Tasks + Reminders

struct TasksPanelView: View {
    @ObservedObject var appState: AppState
    @State private var newTitle = ""
    /// The task being edited (due date / recurrence /
    /// title). Nil = no editor sheet.
    @State private var editingTask: TaskItem?
    /// The trashed task awaiting the permanent-delete
    /// confirmation. Nil = no dialog.
    @State private var deleteForeverTask: TaskItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelHeader(title: "Tasks")
            HStack {
                TextField("Add a task…", text: $newTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addTask() }
                Button("Add") { addTask() }.buttonStyle(.bordered)
            }.padding(.horizontal, 16)
            ServiceErrorBanner(loadFailed: appState.tasks.loadFailed,
                               loadMessage: "Couldn’t load your tasks. They are still saved on this Mac.",
                               saveError: appState.tasks.saveError) { appState.tasks.reload() }
            // TodaysTasks was dead code — due-today is the
            // glance the panel should lead with.
            if !appState.tasks.todaysTasks.isEmpty {
                Label("\(appState.tasks.todaysTasks.count) due today", systemImage: "calendar.badge.clock")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            // The empty state keys on ALL tasks. It used to
            // key on openTasks while the list showed every task,
            // so with everything completed the history was hidden
            // and undeletable behind "No open tasks".
            if appState.tasks.tasks.isEmpty {
                ContentUnavailableView("No tasks yet", systemImage: "checklist",
                                       description: Text("Add a task above, or make one from a note. Tasks with a due date remind you at the due time."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !appState.tasks.openTasks.isEmpty {
                        Section("Open") {
                            ForEach(appState.tasks.openTasks) { task in taskRow(task) }
                        }
                    }
                    let completed = appState.tasks.tasks.filter(\.isCompleted)
                    if !completed.isEmpty {
                        Section("Completed") {
                            ForEach(completed) { task in taskRow(task) }
                        }
                    }
                }.listStyle(.plain)
            }
            // Trash (30 days, restorable —,; mirror
            // of the notes trash). Deleting a task now moves it
            // here instead of destroying it on one tap.
            if !appState.tasks.trashedTasks.isEmpty {
                DisclosureGroup("Trash (\(appState.tasks.trashedTasks.count))") {
                    ForEach(appState.tasks.trashedTasks) { task in
                        HStack {
                            Text(task.title).lineLimit(1)
                            Spacer()
                            Button("Restore") { appState.tasks.restore(task) }.buttonStyle(.bordered)
                            Button(role: .destructive) { deleteForeverTask = task } label: {
                                Image(systemName: "trash")
                            }.buttonStyle(.plain).accessibilityLabel("Delete forever")
                        }
                    }
                    Text("Trashed tasks are kept for 30 days, then deleted.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { appState.tasks.loadTrashed() }
        .confirmationDialog("Delete this task forever?",
                            isPresented: Binding(get: { deleteForeverTask != nil },
                                                 set: { if !$0 { deleteForeverTask = nil } })) {
            Button("Delete forever", role: .destructive) {
                if let task = deleteForeverTask { appState.tasks.delete(task) }
                deleteForeverTask = nil
            }
            Button("Cancel", role: .cancel) { deleteForeverTask = nil }
        } message: {
            Text("This cannot be undone. The task and its reminder are gone for good.")
        }
        .sheet(item: $editingTask) { task in
            TaskEditorView(appState: appState, task: task)
        }
    }

    private func addTask() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        _ = appState.tasks.create(title: title)
        newTitle = ""
    }

    private func taskRow(_ task: TaskItem) -> some View {
        HStack {
            Button { appState.tasks.toggleComplete(task) } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
            }.buttonStyle(.plain).accessibilityLabel(task.isCompleted ? "Mark incomplete" : "Mark complete")
            VStack(alignment: .leading) {
                Text(task.title).strikethrough(task.isCompleted)
                if let due = task.dueAt {
                    Text(dueText(due, recurrence: task.recurrence)).font(.caption)
                        .foregroundStyle(task.isOverdue ? .red : .secondary)
                } else if task.recurrence != .none {
                    Text(recurrenceLabel(task.recurrence)).font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { editingTask = task } label: {
                Image(systemName: "pencil")
            }.buttonStyle(.plain).accessibilityLabel("Edit task")
            Button(role: .destructive) { appState.tasks.trash(task) } label: {
                Image(systemName: "trash")
            }.buttonStyle(.plain).accessibilityLabel("Move to trash")
        }
    }

    private func dueText(_ due: Date, recurrence: TaskItem.Recurrence) -> String {
        let base = due.formatted(date: .abbreviated, time: .shortened)
        return recurrence == .none ? base : "\(base) · \(recurrenceLabel(recurrence))"
    }

    private func recurrenceLabel(_ recurrence: TaskItem.Recurrence) -> String {
        switch recurrence {
        case .none: return ""
        case .daily: return "Repeats daily"
        case .weekly: return "Repeats weekly"
        case .monthly: return "Repeats monthly"
        }
    }
}

/// Task editor: title, due date (with reminder) and
/// recurrence. Choosing a recurrence with no due date sets one
/// (tomorrow 09:00) so the repeat has something to repeat from;
/// the service also handles a due-date-less recurrence for old
/// data. Saving goes through TasksService.update, which
/// reschedules the system reminder.
struct TaskEditorView: View {
    @ObservedObject var appState: AppState
    let task: TaskItem
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var hasDueDate: Bool
    @State private var dueAt: Date
    @State private var recurrence: TaskItem.Recurrence

    init(appState: AppState, task: TaskItem) {
        self.appState = appState
        self.task = task
        _title = State(initialValue: task.title)
        _hasDueDate = State(initialValue: task.dueAt != nil)
        _dueAt = State(initialValue: task.dueAt
            ?? Calendar.current.date(bySettingHour: 9, minute: 0, second: 0,
                                     of: Date().addingTimeInterval(86_400)) ?? Date())
        _recurrence = State(initialValue: task.recurrence)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit task").font(.headline)
            TextField("Title", text: $title)
                .textFieldStyle(.roundedBorder)
            Toggle("Due date", isOn: $hasDueDate)
            if hasDueDate {
                DatePicker("Due", selection: $dueAt)
                    .datePickerStyle(.field)
                Text("NotchDesk reminds you at the due time.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Repeat", selection: $recurrence) {
                Text("Never").tag(TaskItem.Recurrence.none)
                Text("Daily").tag(TaskItem.Recurrence.daily)
                Text("Weekly").tag(TaskItem.Recurrence.weekly)
                Text("Monthly").tag(TaskItem.Recurrence.monthly)
            }
            .onChange(of: recurrence) { _, new in
                if new != .none && !hasDueDate { hasDueDate = true }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.bordered)
                Button("Save") {
                    appState.tasks.update(task, title: title,
                                          dueAt: hasDueDate ? dueAt : nil,
                                          recurrence: recurrence)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}

// MARK: - Focus Timer

struct TimerPanelView: View {
    @ObservedObject var appState: AppState
    /// Observed directly: AppState does not forward the
    /// Timer (1 Hz remaining), so this panel — which read
    /// AppState.timer.phase/remaining through AppState alone —
    /// never re-rendered as the countdown ticked.
    @ObservedObject private var timer: TimerService

    init(appState: AppState) {
        self.appState = appState
        _timer = ObservedObject(wrappedValue: appState.timer)
    }

    var body: some View {
        VStack(spacing: 16) {
            PanelHeader(title: "Focus")
            // The stopwatch counts up, so it shows its own
            // elapsed time, not the countdown's remaining time.
            Text(format(appState.timer.phase == .stopwatch
                        ? appState.timer.stopwatchElapsed
                        : appState.timer.remaining))
                .font(.system(size: 56, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(phaseLabel).font(.headline)
            HStack(spacing: 12) {
                switch appState.timer.phase {
                case .idle:
                    Button("Start focus") { appState.timer.startWork() }.buttonStyle(.borderedProminent)
                    // Stopwatch — counts up with no
                    // end, never a Pomodoro session.
                    Button("Stopwatch") { appState.timer.startStopwatch() }.buttonStyle(.bordered)
                case .paused:
                    Button("Resume") { appState.timer.resume() }.buttonStyle(.borderedProminent)
                    // Same action as the running phase's
                    // "Skip" — it used to say "Stop" here, which
                    // is a different word for the same skip.
                    Button("Skip") { appState.timer.skip() }.buttonStyle(.bordered)
                case .stopwatch:
                    Button("Pause") { appState.timer.pause() }.buttonStyle(.bordered)
                    Button("Stop") { appState.timer.stopStopwatch() }.buttonStyle(.bordered)
                default:
                    Button("Pause") { appState.timer.pause() }.buttonStyle(.bordered)
                    Button("Skip") { appState.timer.skip() }.buttonStyle(.bordered)
                }
            }
            Text("Sessions today: \(appState.timer.completedSessionsToday)")
                .font(.caption).foregroundStyle(.secondary)
            // Session history — today's completed
            // work sessions with start–end times, newest first.
            // Only the last five fit comfortably under the count;
            // the count above is the full total.
            if !appState.timer.sessionsToday.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(appState.timer.sessionsToday.prefix(5)) { session in
                        HStack {
                            Text(sessionTime(session.startedAt))
                            Text("–")
                            Text(sessionTime(session.endedAt))
                            Spacer()
                            Text("\(session.minutes) min")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 24)
            }
            // Durations come from the live timer config (Settings), never
            // hard-coded text (the old text always said
            // "25 min work · 5 min break" even after the user changed it).
            Text("\(appState.timer.config.workSeconds / 60) min work · \(appState.timer.config.shortBreakSeconds / 60) min break · long break after \(appState.timer.config.sessionsBeforeLongBreak) sessions")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var phaseLabel: String {
        switch appState.timer.phase {
        case .idle: return "Ready when you are"
        case .work: return "Focus — no distractions"
        case .shortBreak: return "Short break"
        case .longBreak: return "Long break — well earned"
        case .paused: return "Paused"
        case .stopwatch: return "Stopwatch"
        }
    }

    private func sessionTime(_ date: Date) -> String {
        // Short clock time ("09:00") — no date, these are all today.
        // One shared formatter: creating one per row is wasteful.
        Self.timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
