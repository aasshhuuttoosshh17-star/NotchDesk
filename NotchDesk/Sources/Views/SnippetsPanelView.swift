import AppKit
import SwiftUI

/// Snippets panel: save / edit / organise / search / reuse
/// code + text snippets, and expand them by trigger. Unlimited.
/// Content surface: standard materials, never glass-on-glass —
/// the glass lives on the panel shell only. Every action is
/// real: expansion really pastes when Accessibility allows and says
/// so plainly when it only copied; empty / no-result / load-error
/// states all have copy, an action and a way back; nothing fakes a
/// result.
struct SnippetsPanelView: View {
    @ObservedObject var appState: AppState

    /// Observed directly, not through AppState, so the view
    /// refreshes when snippets change.
    @ObservedObject private var snippets: SnippetsService

    init(appState: AppState) {
        self.appState = appState
        _snippets = ObservedObject(wrappedValue: appState.snippets)
    }

    private enum Sort: String, CaseIterable {
        case recent = "Recent", mostUsed = "Most used", name = "A–Z"
    }

    private enum FolderFilter: Hashable {
        case all, unfiled, folder(String)
        var label: String {
            switch self {
            case .all: return "All folders"
            case .unfiled: return "Unfiled"
            case .folder(let name): return name
            }
        }
    }

    /// What the editor sheet is doing. One optional state, so the
    /// sheet can never be open for a snippet that no longer exists.
    /// Internal (not private): SnippetEditorView in this file takes it.
    enum EditorTarget: Identifiable {
        case create(prefillBody: String?)
        case edit(Snippet)
        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let snippet): return snippet.id.uuidString
            }
        }
    }

    @State private var searchText = ""
    @State private var folderFilter: FolderFilter = .all
    @State private var sort: Sort = .recent
    @State private var editorTarget: EditorTarget?
    @State private var deleteTarget: Snippet?
    @State private var expandText = ""
    @State private var expandMessage: String?
    @State private var expandNeedsAccessibility = false
    @State private var showingRenameFolder = false
    @State private var renameFolderText = ""
    @State private var showingDeleteFolder = false
    @State private var folderError: String?

    private var visibleSnippets: [Snippet] {
        var list = snippets.search(searchText)
        switch folderFilter {
        case .all: break
        case .unfiled: list = list.filter { $0.folder == nil }
        case .folder(let name): list = list.filter { $0.folder?.lowercased() == name.lowercased() }
        }
        switch sort {
        case .recent: break // The service already orders newest first
        case .mostUsed: list.sort { ($0.useCount, $0.updatedAt) > ($1.useCount, $1.updatedAt) }
        case .name: list.sort { $0.title.lowercased() < $1.title.lowercased() }
        }
        return list
    }

    /// Latest non-empty clipboard text, for "New from clipboard".
    private var latestClipboardText: String? {
        appState.clipboard.items.compactMap(\.text)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The delete-folder dialog sits on the header, the
            // rename alert on filterRow below — one presentation
            // modifier per view, so no view carries two that SwiftUI
            // must arbitrate between (they could never both be true
            // from this UI, but the combination was unverified).
            header
                .confirmationDialog("Delete folder?", isPresented: $showingDeleteFolder, titleVisibility: .visible) {
                    Button("Move snippets to Unfiled", role: .destructive) {
                        if case .folder(let name) = folderFilter {
                            _ = snippets.deleteFolder(name)
                            folderFilter = .all
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The folder is removed, but its snippets are kept — they move to Unfiled.")
                }
            if let saveError = snippets.saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }
            expandRow
            if let message = expandMessage {
                expandResult(message)
            }
            filterRow
                .alert("Rename folder", isPresented: $showingRenameFolder) {
                    TextField("Folder name", text: $renameFolderText)
                    Button("Rename") {
                        if case .folder(let old) = folderFilter {
                            let clean = renameFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
                            // Captured before the attempt: renameFolder
                            // also returns false on a write failure
                            // , and only a pre-existing duplicate
                            // May be reported as one — a save failure
                            // is already stated by the saveError banner.
                            let duplicate = snippets.folders.contains {
                                $0.lowercased() == clean.lowercased()
                            }
                            if snippets.renameFolder(old, to: clean) {
                                folderFilter = .folder(clean)
                                folderError = nil
                            } else if duplicate {
                                folderError = "A folder called “\(clean)” already exists."
                            } else {
                                folderError = nil
                                // A partial rename may have moved every
                                // snippet out of the old folder on disk;
                                // do not keep filtering on a folder that
                                // no longer exists.
                                if !snippets.folders.contains(old) {
                                    folderFilter = .all
                                }
                            }
                        }
                    }
                    .disabled(renameFolderText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Renames the folder on every snippet in it.")
                }
            if let folderError {
                Text(folderError).font(.caption).foregroundStyle(.red)
            }
            if snippets.loadFailed {
                ContentUnavailableView("Couldn’t load snippets", systemImage: "exclamationmark.triangle",
                                       description: Text("Your snippets are still saved on this Mac. Try loading them again."))
                Button("Try again") { snippets.reload() }.buttonStyle(.bordered)
            } else if snippets.snippets.isEmpty {
                ContentUnavailableView("No snippets yet", systemImage: "text.quote",
                                       description: Text("Save code and text you reuse — a reply, a command, a signature — then expand it anywhere with its trigger."))
                Button("New snippet") { editorTarget = .create(prefillBody: nil) }.buttonStyle(.borderedProminent)
            } else if visibleSnippets.isEmpty {
                ContentUnavailableView("No matching snippets", systemImage: "magnifyingglass",
                                       description: Text("Nothing matches this search or folder."))
                Button("Clear search and filters") {
                    searchText = ""; folderFilter = .all
                }.buttonStyle(.bordered)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleSnippets) { snippet in
                            snippetRow(snippet)
                            Divider()
                        }
                    }
                }
                // The delete alert lives on the list, not on the root
                // VStack: two.alert modifiers on one view do not both
                // present reliably, so each presentation modifier sits
                // on a different view (delete-folder dialog on
                // the header, rename alert on filterRow, this alert
                // on the list, the sheet on the root).
                .alert("Delete snippet?", isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } })) {
                        Button("Delete", role: .destructive) {
                            if let snippet = deleteTarget { snippets.delete(snippet) }
                            deleteTarget = nil
                        }
                        Button("Cancel", role: .cancel) { deleteTarget = nil }
                    } message: {
                        Text("“\(deleteTarget?.title ?? "")” will be deleted. This can’t be undone.")
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .sheet(item: $editorTarget) { target in
            SnippetEditorView(snippets: snippets, target: target)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Snippets").font(.headline)
            Spacer()
            Text("\(snippets.snippets.count) snippets")
                .font(.caption).foregroundStyle(.secondary)
            Button("New from clipboard") {
                editorTarget = .create(prefillBody: latestClipboardText)
            }
            .buttonStyle(.bordered)
            .disabled(latestClipboardText == nil)
            Button("New snippet") { editorTarget = .create(prefillBody: nil) }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Expand by trigger

    private var expandRow: some View {
        HStack {
            TextField("Type a trigger, e.g. ;sig", text: $expandText)
                .textFieldStyle(.roundedBorder)
                .onSubmit { runExpand() }
            Button("Expand") { runExpand() }
                .buttonStyle(.bordered)
                .disabled(expandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func runExpand() {
        let typed = expandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        switch snippets.expand(typedText: typed) {
        case .pasted(let snippet):
            expandMessage = "Pasted “\(snippet.title)”."
            expandNeedsAccessibility = false
        case .copied(let snippet):
            expandMessage = "“\(snippet.title)” is copied — press ⌘V to paste it. NotchDesk can paste for you once Accessibility is granted."
            expandNeedsAccessibility = true
        case .notFound:
            expandMessage = "No snippet uses the trigger “\(typed)”."
            expandNeedsAccessibility = false
        case .emptyBody:
            expandMessage = "That snippet has no text to expand."
            expandNeedsAccessibility = false
        }
        expandText = ""
    }

    private func expandResult(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).font(.caption).foregroundStyle(.secondary)
            if expandNeedsAccessibility {
                Button("Open Accessibility Settings") {
                    NSWorkspace.shared.open(PermissionsService.Permission.accessibility.settingsURL)
                }.buttonStyle(.link)
            }
        }
    }

    // MARK: - Filters

    private var filterRow: some View {
        HStack {
            TextField("Search snippets", text: $searchText)
                .textFieldStyle(.roundedBorder)
            Menu(folderFilter.label) {
                Button("All folders") { folderFilter = .all }
                Button("Unfiled") { folderFilter = .unfiled }
                ForEach(snippets.folders, id: \.self) { folder in
                    Button(folder) { folderFilter = .folder(folder) }
                }
                if case .folder(let name) = folderFilter {
                    Divider()
                    Button("Rename “\(name)”…") {
                        renameFolderText = name
                        showingRenameFolder = true
                    }
                    Button("Delete folder…", role: .destructive) {
                        showingDeleteFolder = true
                    }
                }
            }
            .buttonStyle(.bordered)
            Picker("Sort", selection: $sort) {
                ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 210)
        }
    }

    // MARK: - Rows

    private func snippetRow(_ snippet: Snippet) -> some View {
        HStack(alignment: .top) {
            Button {
                editorTarget = .edit(snippet)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(snippet.title).font(.callout)
                        if let trigger = snippet.trigger {
                            Text(trigger).font(.caption).monospaced()
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        }
                        if let language = snippet.language {
                            Text(language).font(.caption).foregroundStyle(.secondary)
                        }
                        if let folder = snippet.folder {
                            Text(folder).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(snippet.body).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                    if snippet.useCount > 0 {
                        Text("Used \(snippet.useCount) time\(snippet.useCount == 1 ? "" : "s")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            Button("Copy") {
                // Never touch the pasteboard for a whitespace-only
                // body: clearing the clipboard to copy nothing
                // would destroy what the user copied. say so
                // instead of returning silently — a Copy button
                // that does nothing looks broken.
                guard !snippet.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    expandMessage = "“\(snippet.title)” has no text to copy."
                    expandNeedsAccessibility = false
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(snippet.body, forType: .string)
            }.buttonStyle(.bordered)
            Button("Expand") { expandOne(snippet) }.buttonStyle(.bordered)
            Button("Delete") { deleteTarget = snippet }
                .buttonStyle(.bordered)
                .foregroundStyle(.red)
        }
        .padding(.vertical, 6)
    }

    private func expandOne(_ snippet: Snippet) {
        switch snippets.expand(snippet) {
        case .pasted:
            expandMessage = "Pasted “\(snippet.title)”."
            expandNeedsAccessibility = false
        case .copied:
            expandMessage = "“\(snippet.title)” is copied — press ⌘V to paste it. NotchDesk can paste for you once Accessibility is granted."
            expandNeedsAccessibility = true
        case .notFound:
            expandMessage = "That snippet no longer exists."
            expandNeedsAccessibility = false
        case .emptyBody:
            expandMessage = "“\(snippet.title)” has no text to expand."
            expandNeedsAccessibility = false
        }
    }
}

/// The create / edit sheet. One view for both: an edit pre-fills from
/// the snippet, a create starts blank (or with clipboard text).
private struct SnippetEditorView: View {
    @ObservedObject var snippets: SnippetsService
    @Environment(\.dismiss) private var dismiss

    private let editing: Snippet?
    @State private var title = ""
    @State private var bodyText = ""
    @State private var language = "Plain text"
    /// A snippet whose language is outside the fixed
    /// list used to show as "Plain text" and lose the value
    /// on save — the real language rides along as an extra
    /// picker option instead.
    @State private var extraLanguage: String?
    @State private var trigger = ""
    @State private var tagsText = ""
    /// The folder picker used to be a plain String with
    /// "Unfiled" / "New folder…" as values — a real folder
    /// named "Unfiled" collided with the sentinel and the
    /// snippet silently became unfiled. A typed choice cannot
    /// collide with a folder name.
    private enum FolderChoice: Hashable {
        case unfiled
        case existing(String)
        case new
    }
    @State private var folderChoice: FolderChoice = .unfiled
    @State private var newFolderName = ""
    @State private var errorMessage: String?

    static let languages = ["Plain text", "Swift", "Python", "JavaScript", "TypeScript",
                            "HTML", "CSS", "SQL", "Shell", "JSON", "Markdown"]

    /// The picker options: the fixed list, plus the edited
    /// snippet's own language when it is not in the list.
    private var languageOptions: [String] {
        guard let extraLanguage, !Self.languages.contains(extraLanguage) else { return Self.languages }
        return Self.languages + [extraLanguage]
    }

    init(snippets: SnippetsService, target: SnippetsPanelView.EditorTarget) {
        self.snippets = snippets
        switch target {
        case .create(let prefillBody):
            self.editing = nil
            _bodyText = State(initialValue: prefillBody ?? "")
        case .edit(let snippet):
            self.editing = snippet
            _title = State(initialValue: snippet.title)
            _bodyText = State(initialValue: snippet.body)
            _language = State(initialValue: snippet.language ?? "Plain text")
            if let lang = snippet.language, !Self.languages.contains(lang) {
                _extraLanguage = State(initialValue: lang)
            }
            _trigger = State(initialValue: snippet.trigger ?? "")
            _tagsText = State(initialValue: snippet.tags.joined(separator: ", "))
            _folderChoice = State(initialValue: snippet.folder.map(FolderChoice.existing) ?? .unfiled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing == nil ? "New snippet" : "Edit snippet").font(.headline)
            TextField("Title", text: $title).textFieldStyle(.roundedBorder)
            Text("The text to insert").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $bodyText)
                .font(.body.monospaced())
                .frame(minHeight: 160)
                .border(Color.secondary.opacity(0.3), width: 1)
            HStack {
                Picker("Language", selection: $language) {
                    ForEach(languageOptions, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 200)
                TextField("Trigger, e.g. ;sig (optional)", text: $trigger)
                    .textFieldStyle(.roundedBorder)
            }
            if let triggerHint = triggerHint {
                Text(triggerHint).font(.caption).foregroundStyle(.red)
            }
            TextField("Tags, separated by commas (optional)", text: $tagsText)
                .textFieldStyle(.roundedBorder)
            HStack {
                Picker("Folder", selection: $folderChoice) {
                    Text("Unfiled").tag(FolderChoice.unfiled)
                    ForEach(snippets.folders, id: \.self) { Text($0).tag(FolderChoice.existing($0)) }
                    Text("New folder…").tag(FolderChoice.new)
                }
                .frame(width: 220)
                if folderChoice == .new {
                    TextField("Folder name", text: $newFolderName)
                        .textFieldStyle(.roundedBorder)
                }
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
        .frame(minWidth: 460, minHeight: 440)
    }

    /// Live trigger feedback: the service is the single source of
    /// truth for validity and duplicates, so the editor asks it
    /// instead of keeping a second copy of the rules.
    private var triggerHint: String? {
        let clean = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return snippets.triggerError(clean, excluding: editing?.id)?.localizedDescription
    }

    private var canSave: Bool {
        // Save is only disabled when there is nothing to save at all,
        // or when "New folder…" is chosen with no folder name;
        // every other problem (cap, duplicate trigger) is reported by
        // the service on Save, with its exact reason.
        guard !(folderChoice == .new && newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
            return false
        }
        return !(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func save() {
        let tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let folderValue: String?
        switch folderChoice {
        case .unfiled: folderValue = nil
        case .existing(let name): folderValue = name
        case .new: folderValue = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let languageValue = language == "Plain text" ? nil : language
        let result: Result<Snippet, SnippetsService.SnippetSaveError>
        if let editing {
            result = snippets.update(editing, title: title, body: bodyText, language: languageValue,
                                     tags: tags, trigger: trigger, folder: folderValue)
        } else {
            result = snippets.create(title: title, body: bodyText, language: languageValue,
                                     tags: tags, trigger: trigger, folder: folderValue)
        }
        switch result {
        case .success:
            dismiss()
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}
