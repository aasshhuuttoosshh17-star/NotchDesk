import SwiftUI

/// Notification Centre panel. The in-app history for
/// Timer alerts and automation results — the ONLY notifications
/// NotchDesk shows. System notifications from other apps never
/// appear here: macOS offers no sanctioned API to intercept them
/// (BLOCKED), and the empty state says so in plain words.
/// Glass lives on the panel shell only; this list is content
/// and uses standard materials. One presentation modifier per view
/// (the lesson): the single confirmationDialog below serves
/// both clear actions, distinguished by `clearScope`.
/// Observed directly, not through AppState (open): the badge
/// and the list must update when the service posts, and AppState
/// does not forward objectWillChange.
struct NotificationsPanelView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var centre: NotificationService

    init(appState: AppState) {
        self.appState = appState
        _centre = ObservedObject(wrappedValue: appState.notifications)
    }

    /// Nil = all kinds.
    @State private var filter: AppNotification.Kind?
    /// Which clear the confirmation dialog is asking about. One
    /// state, one dialog modifier — never a dialog per button.
    @State private var clearScope: ClearScope?

    private enum ClearScope { case all, read }

    private var filtered: [AppNotification] {
        guard let filter else { return centre.notifications }
        return centre.notifications.filter { $0.kind == filter }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            filterChips
            if let error = centre.saveError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .accessibilityLabel("Error: \(error)")
            }
            if centre.loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t load notifications", systemImage: "bell.slash")
                } description: {
                    Text("The notification history couldn’t be read. Your notifications are still saved — try again.")
                } actions: {
                    Button("Retry") { centre.reload() }.buttonStyle(.bordered)
                }
            } else if centre.notifications.isEmpty {
                ContentUnavailableView {
                    Label("No notifications yet", systemImage: "bell")
                } description: {
                    Text("Timer alerts and automation results will appear here. Notifications from other apps never appear here — macOS does not let any app read them.")
                }
            } else if filtered.isEmpty, let kind = filter {
                ContentUnavailableView {
                    Label("No \(kind.label) notifications", systemImage: kind.symbol)
                } description: {
                    Text("Nothing from \(kind.label) yet. Choose All to see every kind.")
                }
            } else {
                List(filtered) { note in
                    notificationRow(note)
                        .contentShape(Rectangle())
                        .onTapGesture { open(note) }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                _ = centre.delete(note.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .accessibilityLabel("Delete notification “\(note.title)”")
                        }
                }
                .listStyle(.plain)
            }
            if centre.corruptCount > 0 {
                Text("\(centre.corruptCount) notification\(centre.corruptCount == 1 ? "" : "s") couldn’t be read and \(centre.corruptCount == 1 ? "is" : "are") hidden.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
        }
        .confirmationDialog("Clear notifications?", isPresented: Binding(
            get: { clearScope != nil },
            set: { if !$0 { clearScope = nil } }
        ), presenting: clearScope) { scope in
            Button(scope == .all ? "Clear all" : "Clear read", role: .destructive) {
                if scope == .all { _ = centre.clearAll() } else { _ = centre.clearRead() }
            }
            Button("Cancel", role: .cancel) { }
        } message: { scope in
            Text(scope == .all
                 ? "Every notification will be deleted. This can’t be undone."
                 : "Notifications you’ve already read will be deleted. Unread ones stay.")
        }
    }

    // MARK: - Header + filters

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Notifications")
                    .font(.title2).bold()
                Spacer()
                Text(centre.unreadCount == 0 ? "All read" : "\(centre.unreadCount) unread")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(centre.unreadCount == 0 ? "All notifications read" : "\(centre.unreadCount) unread notifications")
            }
            HStack(spacing: 8) {
                Button("Mark all read") { _ = centre.markAllRead() }
                    .buttonStyle(.bordered)
                    .disabled(centre.unreadCount == 0)
                Button("Clear read") { clearScope = .read }
                    .buttonStyle(.bordered)
                    .disabled(!centre.notifications.contains { $0.isRead })
                Button("Clear all", role: .destructive) { clearScope = .all }
                    .buttonStyle(.bordered)
                    .disabled(centre.notifications.isEmpty)
            }
        }
        .padding()
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(label: "All", count: centre.notifications.count, selected: filter == nil) {
                    filter = nil
                }
                ForEach(AppNotification.Kind.allCases.filter(\.hasProducer), id: \.self) { kind in
                    chip(label: kind.label, count: centre.count(for: kind), selected: filter == kind) {
                        filter = kind
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private func chip(label: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("\(label) · \(count)")
                .font(.callout)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(selected ? Color.accentColor.opacity(0.2) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label), \(count) notifications")
    }

    // MARK: - Rows

    private func notificationRow(_ note: AppNotification) -> some View {
        HStack(alignment: .top, spacing: 10) {
            // Unread dot: the only unread signal, and it never relies
            // on bold text alone (contrast + Reduce Motion safe).
            Circle()
                .fill(note.isRead ? Color.clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
            Image(systemName: note.kind.symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title)
                    .font(.body)
                    .fontWeight(note.isRead ? .regular : .semibold)
                if !note.body.isEmpty {
                    Text(note.body)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    Text(note.kind.label)
                    Text("·")
                    Text(note.createdAt, style: .relative)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if note.actionPanel != nil {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(note.kind.label): \(note.title), \(note.isRead ? "read" : "unread")")
        .accessibilityHint(note.actionPanel != nil ? "Opens the related panel." : "Marks as read.")
    }

    /// Tap marks the notification read first, then opens the panel
    /// it points at — a tap must never navigate away leaving the
    /// row unread, and must never mark read without navigating when
    /// the row promises to open something. An actionPanel value no
    /// Panel knows is treated as "no destination" (mark read only),
    /// never a crash or a wrong panel.
    private func open(_ note: AppNotification) {
        _ = centre.markRead(note.id)
        guard let raw = note.actionPanel, let panel = Panel(rawValue: raw) else { return }
        appState.activePanel = panel
    }
}
