import AppKit
import NotchDeskCore
import SwiftUI

/// Workspaces panel: save / edit / restore workspaces. Unlimited.
/// Content surface: standard materials, never glass-on-glass —
/// the glass lives on the panel shell only. Every action is
/// real: Restore really launches the workspace's apps and opens its
/// folders and reports what actually happened; a missing app is
/// named, never hidden. Window positions are restored when a
/// layout was captured and Accessibility allows — the panel says
/// exactly which of those is missing when they are not restored.
struct WorkspacesPanelView: View {
    @ObservedObject var appState: AppState

    /// Observed directly, not through AppState, so the view
    /// refreshes when workspaces or notes change.
    @ObservedObject private var workspaces: WorkspaceService
    @ObservedObject private var notes: NotesService

    init(appState: AppState) {
        self.appState = appState
        _workspaces = ObservedObject(wrappedValue: appState.workspaces)
        _notes = ObservedObject(wrappedValue: appState.notes)
    }

    /// What the editor sheet is doing. One optional state, so the
    /// sheet can never be open for a workspace that no longer exists.
    enum EditorTarget: Identifiable {
        case create
        case edit(Workspace)
        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let workspace): return workspace.id.uuidString
            }
        }
    }

    @State private var editorTarget: EditorTarget?
    @State private var deleteTarget: Workspace?

    /// Notes that still exist, for the counts and the editor. A note
    /// deleted after being linked leaves its id in the workspace
    /// until the next edit; it is never counted or shown as if it
    /// still existed.
    func existingNotes(for workspace: Workspace) -> [Note] {
        // A deleted note's id simply resolves to nothing.
        workspace.noteIDs.compactMap { id in notes.notes.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let saveError = workspaces.saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }
            if let result = workspaces.lastRestore {
                restoreBanner(result)
            }
            if workspaces.loadFailed {
                ContentUnavailableView("Couldn’t load workspaces", systemImage: "exclamationmark.triangle",
                                       description: Text("Your workspaces are still saved on this Mac. Try loading them again."))
                Button("Try again") { workspaces.reload() }.buttonStyle(.bordered)
            } else if workspaces.workspaces.isEmpty {
                ContentUnavailableView("No workspaces yet", systemImage: "square.grid.2x2",
                                       description: Text("Save a working context — its apps, folders, notes and project — then bring it back in one click."))
                Button("New workspace") { editorTarget = .create }.buttonStyle(.borderedProminent)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(workspaces.workspaces) { workspace in
                            workspaceRow(workspace)
                            Divider()
                        }
                    }
                }
                // The delete alert lives on the list, not on the root
                // VStack: two.alert modifiers on one view do not both
                // present reliably, so each presentation modifier sits
                // on a different view (the sheet is on the root).
                .alert("Delete workspace?", isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } })) {
                        Button("Delete", role: .destructive) {
                            if let workspace = deleteTarget { _ = workspaces.delete(workspace) }
                            deleteTarget = nil
                        }
                        Button("Cancel", role: .cancel) { deleteTarget = nil }
                    } message: {
                        Text("“\(deleteTarget?.name ?? "")” will be deleted. Its apps, folders and notes are not deleted — only the saved workspace. This can’t be undone.")
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .sheet(item: $editorTarget) { target in
            WorkspaceEditorView(appState: appState, target: target)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Workspaces").font(.headline)
            Spacer()
            Text(countText).font(.caption).foregroundStyle(.secondary)
            Button("New workspace") { editorTarget = .create }
                .buttonStyle(.borderedProminent)
        }
    }

    private var countText: String {
        let builtIns = workspaces.workspaces.filter(\.isBuiltIn).count
        return "\(builtIns) built-in · \(workspaces.customCount) custom"
    }

    private func restoreBanner(_ result: WorkspaceService.RestoreResult) -> some View {
        HStack(alignment: .top) {
            Text(result.summary).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Dismiss") { workspaces.clearLastRestore() }.buttonStyle(.bordered)
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Rows

    private func workspaceRow(_ workspace: Workspace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(workspace.name).font(.callout).fontWeight(.semibold)
                if workspace.isBuiltIn {
                    Text("Built-in").font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                }
                if workspaces.activeWorkspace?.id == workspace.id {
                    Text("Active").font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                }
                if let shortcut = workspace.shortcut {
                    Text(shortcut.description).font(.caption).monospaced()
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
            }
            if appState.failedWorkspaceShortcutIDs.contains(workspace.id),
               let shortcut = workspace.shortcut {
                // The chip above must not look functional
                // when registration failed (another app owns the
                // combination). Settings/onboarding state it too;
                // the row is where the user sees the chip.
                Label("\(shortcut.description) couldn’t be registered — another app may already use it. Change it in Edit.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let context = workspace.contextNote, !context.isEmpty {
                Text(context).font(.caption).foregroundStyle(.secondary)
            }
            Text(countsLine(for: workspace)).font(.caption).foregroundStyle(.secondary)
            // Linked notes are listed by title, tap to open
            // (the editor copy promises this listing). Opening
            // uses the same pendingNoteID path as search results.
            ForEach(existingNotes(for: workspace).sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }) { note in
                Button {
                    appState.pendingNoteID = note.id
                    appState.activePanel = .notes
                } label: {
                    Label(note.title, systemImage: "note.text")
                        .font(.caption)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Open this note")
            }
            Text(gitLine(for: workspace)).font(.caption).foregroundStyle(.secondary)
            if let lastUsed = workspace.lastUsedAt {
                Text("Last restored \(lastUsed, style: .relative)").font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                Button("Restore") { _ = workspaces.restore(workspace) }
                    .buttonStyle(.borderedProminent)
                if workspaces.activeWorkspace?.id != workspace.id {
                    Button("Make active") { workspaces.setActive(workspace) }
                        .buttonStyle(.bordered)
                }
                Button("Edit") { editorTarget = .edit(workspace) }
                    .buttonStyle(.bordered)
                Button("Delete") { deleteTarget = workspace }
                    .buttonStyle(.bordered)
                    .foregroundStyle(.red)
                    .disabled(workspace.isBuiltIn)
                    .help(workspace.isBuiltIn ? "Built-in workspaces can’t be deleted." : "")
            }
        }
        .padding(.vertical, 8)
    }

    private func countsLine(for workspace: Workspace) -> String {
        var parts: [String] = []
        parts.append("\(workspace.appBundleIDs.count) app\(workspace.appBundleIDs.count == 1 ? "" : "s")")
        parts.append("\(workspace.folders.count) folder\(workspace.folders.count == 1 ? "" : "s")")
        let noteCount = existingNotes(for: workspace).count
        parts.append("\(noteCount) note\(noteCount == 1 ? "" : "s")")
        if !workspace.windowLayout.isEmpty {
            parts.append("layout saved")
        }
        return parts.joined(separator: " · ")
    }

    /// Git line: the captured snapshot, or the honest reason there is
    /// none. A repo path with no branch/status means the last read
    /// failed (folder moved, not a repo, git missing) — the row says
    /// so instead of showing a stale branch.
    private func gitLine(for workspace: Workspace) -> String {
        guard let repoPath = workspace.gitRepoPath, !repoPath.isEmpty else {
            return "No project folder linked."
        }
        let name = URL(fileURLWithPath: repoPath).lastPathComponent
        // GitStatus is GitStatus.summary, which already
        // contains the branch ("On main · Clean") — prefixing
        // gitBranch printed it twice. Show the summary alone; a
        // branch with no summary (legacy row) states the status
        // is unknown instead of implying a complete snapshot.
        if let status = workspace.gitStatus {
            return "\(name): \(status)"
        }
        if let branch = workspace.gitBranch {
            return "\(name): On \(branch) · status unknown"
        }
        if FileManager.default.fileExists(atPath: repoPath) {
            return "\(name): Git info unavailable — refresh to try again."
        }
        return "\(name): Folder not found — it may have moved."
    }
}

/// Recorder state for one workspace shortcut. A class (not @State in
/// the View): the NSEvent monitor closure must mutate live state, and
/// A struct View captured by the closure would be a stale copy whose
/// `message` never reaches the screen. Same pattern as the Settings
/// hotkeyRecorder (Panels2.swift), but the validation and the result
/// are callbacks: the workspace editor owns the rules (service
/// shortcutError) and the picked shortcut.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class WorkspaceShortcutRecorder: ObservableObject, @unchecked Sendable {
    @Published var recording = false
    @Published var message: String?
    private var monitor: Any?
    private var validate: ((HotkeyConflict.Shortcut) -> String?)?
    private var onPicked: ((HotkeyConflict.Shortcut) -> Void)?

    func start(validate: @escaping (HotkeyConflict.Shortcut) -> String?,
               onPicked: @escaping (HotkeyConflict.Shortcut) -> Void) {
        self.validate = validate
        self.onPicked = onPicked
        message = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.handleKeyDown(event)
            return nil // Swallow the keypress while recording
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    deinit { stop() }

    private func handleKeyDown(_ event: NSEvent) {
        // Esc cancels the recording without changing anything.
        if event.keyCode == 53 { stop(); return }
        guard let key = HotkeyManager.keyName(forKeyCode: UInt32(event.keyCode),
                                              characters: event.charactersIgnoringModifiers) else {
            message = "That key can't be used as a hotkey. Try a letter, number, space, arrow or function key."
            return // Keep recording so the user can try another key
        }
        let flags = event.modifierFlags
        let proposed = HotkeyConflict.Shortcut(
            command: flags.contains(.command), option: flags.contains(.option),
            control: flags.contains(.control), shift: flags.contains(.shift), key: key)
        guard flags.contains(.command) || flags.contains(.option)
                || flags.contains(.control) || flags.contains(.shift) else {
            message = "A hotkey needs at least one modifier (⌘, ⌥, ⌃ or ⇧) — a bare key would steal normal typing."
            return
        }
        if let reason = validate?(proposed) {
            message = reason
            return // Keep recording so the user can try another combination
        }
        onPicked?(proposed)
        stop()
    }
}

/// One workspace shortcut row in the editor: the current shortcut,
/// record / Change / Clear, and the validation message.
struct WorkspaceShortcutRecorderView: View {
    @Binding var shortcut: HotkeyConflict.Shortcut?
    var validate: (HotkeyConflict.Shortcut) -> String?
    @StateObject private var recorder = WorkspaceShortcutRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Restore shortcut")
                Spacer()
                if recorder.recording {
                    Text("Press a key combination…").foregroundStyle(.secondary)
                    Button("Cancel") { recorder.stop() }.buttonStyle(.bordered)
                } else {
                    Text(shortcut?.description ?? "None").monospaced()
                    Button(shortcut == nil ? "Record" : "Change") {
                        recorder.start(validate: validate) { shortcut = $0 }
                    }.buttonStyle(.bordered)
                    if shortcut != nil {
                        Button("Clear") { shortcut = nil }.buttonStyle(.bordered)
                    }
                }
            }
            if let message = recorder.message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear { recorder.stop() }
    }
}

/// The create / edit sheet. One view for both: an edit pre-fills from
/// the workspace, a create starts blank (or with the running apps, via
/// "Add running apps" — which adds to the selection, never replaces it).
private struct WorkspaceEditorView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var workspaces: WorkspaceService
    @ObservedObject private var notes: NotesService
    @Environment(\.dismiss) private var dismiss

    private let editing: Workspace?
    private let runningApps: [(bundleID: String, name: String)]

    @State private var name = ""
    @State private var contextNote = ""
    @State private var selectedApps: Set<String> = []
    @State private var folders: [String] = []
    @State private var selectedNotes: Set<UUID> = []
    @State private var gitRepoPath = ""
    @State private var shortcut: HotkeyConflict.Shortcut?
    @State private var selectedWidgets: Set<String> = Set(WorkspaceWidget.all.map(\.rawValue))
    @State private var errorMessage: String?

    init(appState: AppState, target: WorkspacesPanelView.EditorTarget) {
        self.appState = appState
        _workspaces = ObservedObject(wrappedValue: appState.workspaces)
        _notes = ObservedObject(wrappedValue: appState.notes)
        self.runningApps = appState.workspaces.runningApps()
        switch target {
        case .create:
            self.editing = nil
        case .edit(let workspace):
            self.editing = workspace
            _name = State(initialValue: workspace.name)
            _contextNote = State(initialValue: workspace.contextNote ?? "")
            _selectedApps = State(initialValue: Set(workspace.appBundleIDs))
            _folders = State(initialValue: workspace.folders)
            _selectedNotes = State(initialValue: Set(workspace.noteIDs))
            _gitRepoPath = State(initialValue: workspace.gitRepoPath ?? "")
            _shortcut = State(initialValue: workspace.shortcut)
            _selectedWidgets = State(initialValue: Set(workspace.widgetIDs))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(editing == nil ? "New workspace" : "Edit workspace").font(.headline)
                TextField("Name, e.g. College", text: $name).textFieldStyle(.roundedBorder)
                TextField("What is this workspace for? (optional)", text: $contextNote)
                    .textFieldStyle(.roundedBorder)

                Group {
                    Text("Apps").font(.subheadline).fontWeight(.semibold)
                    Text("The apps Restore opens. Adds the apps running now — apps already saved here stay saved, even when they are not running.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Add running apps") {
                        // Union, don't replace — replacing the
                        // whole selection silently dropped saved apps
                        // that happen to be closed right now, against
                        // this editor's own rule (see the
                        // saved-but-not-running list below).
                        selectedApps.formUnion(runningApps.map(\.bundleID))
                    }.buttonStyle(.bordered)
                    if runningApps.isEmpty {
                        Text("No apps are running right now.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(runningApps, id: \.bundleID) { app in
                            Toggle(app.name, isOn: appBinding(for: app.bundleID))
                        }
                    }
                    // Apps saved in the workspace that are not running
                    // now: still listed, with Remove — editing must
                    // never silently drop an app just because it is
                    // closed at the moment.
                    ForEach(savedButNotRunningApps, id: \.self) { bundleID in
                        HStack {
                            Text(WorkspaceService.displayName(for: bundleID))
                            Text("Not running").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Remove") { selectedApps.remove(bundleID) }.buttonStyle(.bordered)
                        }
                    }
                }

                Group {
                    Text("Folders").font(.subheadline).fontWeight(.semibold)
                    Text("Restore opens these folders in Finder.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(folders, id: \.self) { folder in
                        HStack {
                            Text(URL(fileURLWithPath: folder).lastPathComponent)
                            Text(folder).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Remove") { folders.removeAll { $0 == folder } }.buttonStyle(.bordered)
                        }
                    }
                    Button("Add folder…") { pickFolder { if let path = $0, !folders.contains(path) { folders.append(path) } } }
                        .buttonStyle(.bordered)
                }

                Group {
                    Text("Notes").font(.subheadline).fontWeight(.semibold)
                    Text("Notes linked to this workspace. Restore does not open them — they are listed on the workspace row.")
                        .font(.caption).foregroundStyle(.secondary)
                    if notes.notes.isEmpty {
                        Text("No notes yet.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(notes.notes) { note in
                            Toggle(note.title, isOn: noteBinding(for: note.id))
                        }
                    }
                }

                Group {
                    Text("Project").font(.subheadline).fontWeight(.semibold)
                    HStack {
                        Text(gitRepoPath.isEmpty ? "No project folder linked." : gitRepoPath)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { pickFolder { if let path = $0 { gitRepoPath = path } } }
                            .buttonStyle(.bordered)
                        if !gitRepoPath.isEmpty {
                            Button("Clear") { gitRepoPath = "" }.buttonStyle(.bordered)
                        }
                    }
                    if let editing, !gitRepoPath.isEmpty {
                        // Refresh acts on the SAVED repo path.
                        // When the editor's path differs, refreshing
                        // would silently re-read the old folder while
                        // the editor shows the new one — disable it
                        // and say saving reads the new folder. The
                        // snapshot shown is the live workspace (not
                        // the stale `editing` copy), so a refresh
                        // result actually appears here.
                        let pathChanged = gitRepoPath != (editing.gitRepoPath ?? "")
                        HStack {
                            Text(pathChanged
                                 ? "Git info for the new folder is read when you save."
                                 : gitLineForEditor(currentEditing ?? editing))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh Git status") {
                                if let currentEditing { workspaces.refreshGitInfo(for: currentEditing) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(pathChanged)
                            .help(pathChanged ? "Save first — Refresh reads the saved folder." : "")
                        }
                        Text("Git info is a snapshot from the last save or refresh — it never checks out a branch or changes your repo.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Group {
                    Text("Dashboard widgets").font(.subheadline).fontWeight(.semibold)
                    Text("The widgets the dashboard shows while this workspace is active. At least one stays on.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(WorkspaceWidget.allCases, id: \.self) { widget in
                        Toggle(widget.displayName, isOn: widgetBinding(for: widget))
                            .disabled(selectedWidgets.count == 1 && selectedWidgets.contains(widget.rawValue))
                    }
                }

                WorkspaceShortcutRecorderView(shortcut: $shortcut) { proposed in
                    workspaces.shortcutError(proposed, excluding: editing?.id)?.localizedDescription
                }

                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                    Button("Save") { save() }.buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                }
            }
            .padding(20)
        }
        // (same fix as the Automation editor): the expanded panel
        // is 560×480 — a 520 minimum height asked for more than the
        // Panel it is presented from. 440 fits inside 480pt; the
        // editor scrolls, so Save stays reachable.
        .frame(minWidth: 480, minHeight: 440)
    }

    /// The live workspace being edited, re-read from the service:
    /// `editing` is the snapshot the sheet opened with, so it
    /// never shows a Git refresh result or another edit.
    private var currentEditing: Workspace? {
        guard let editing else { return nil }
        return workspaces.workspaces.first { $0.id == editing.id }
    }

    /// Apps in the workspace that are not running now.
    private var savedButNotRunningApps: [String] {
        let running = Set(runningApps.map(\.bundleID))
        return selectedApps.filter { !running.contains($0) }.sorted()
    }

    private func appBinding(for bundleID: String) -> Binding<Bool> {
        Binding(
            get: { selectedApps.contains(bundleID) },
            set: { if $0 { selectedApps.insert(bundleID) } else { selectedApps.remove(bundleID) } })
    }

    private func noteBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { selectedNotes.contains(id) },
            set: { if $0 { selectedNotes.insert(id) } else { selectedNotes.remove(id) } })
    }

    private func widgetBinding(for widget: WorkspaceWidget) -> Binding<Bool> {
        Binding(
            get: { selectedWidgets.contains(widget.rawValue) },
            set: {
                if $0 { selectedWidgets.insert(widget.rawValue) }
                else if selectedWidgets.count > 1 { selectedWidgets.remove(widget.rawValue) }
            })
    }

    private func gitLineForEditor(_ workspace: Workspace) -> String {
        // The summary already contains the branch; a
        // branch-only snapshot says the status is unknown.
        if let status = workspace.gitStatus {
            return status
        }
        if let branch = workspace.gitBranch {
            return "On \(branch) · status unknown"
        }
        return "Git info not captured yet — it is read when you save."
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        // Selections live in Sets, whose Array order is
        // arbitrary — pass deterministic orders (apps/notes
        // sorted, widgets in WorkspaceWidget.all order) so an
        // unchanged save is a true no-op and stored order never
        // scrambles. The service canonicalises the same way and
        // set-compares as a backstop.
        let appIDs = selectedApps.sorted()
        let noteIDs = selectedNotes.sorted { $0.uuidString < $1.uuidString }
        let widgetIDs = WorkspaceWidget.all.map(\.rawValue).filter { selectedWidgets.contains($0) }
        let result: Result<Workspace, WorkspaceService.WorkspaceSaveError>
        if let editing {
            result = workspaces.update(editing, name: name, appBundleIDs: appIDs,
                                       folders: folders, noteIDs: noteIDs,
                                       gitRepoPath: gitRepoPath, contextNote: contextNote,
                                       shortcut: shortcut, widgetIDs: widgetIDs)
        } else {
            result = workspaces.create(name: name, appBundleIDs: appIDs,
                                       folders: folders, noteIDs: noteIDs,
                                       gitRepoPath: gitRepoPath, contextNote: contextNote,
                                       shortcut: shortcut, widgetIDs: widgetIDs)
        }
        switch result {
        case .success:
            dismiss()
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    /// A single-folder picker. The completion runs on the main queue
    /// (NSOpenPanel.begin calls back on the main thread).
    private func pickFolder(completion: @escaping (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.begin { response in
            completion(response == .OK ? panel.url?.path : nil)
        }
    }
}
