import NotchDeskCore
import SwiftUI

/// Automation panel: user-defined trigger/action recipes from
/// A library. Unlimited recipes, unlimited automatic runs.
/// Content surface: standard materials, never glass-on-glass —
/// the glass lives on the panel shell only. Every action is
/// real: Run really runs (or says exactly why it did not), destructive
/// recipes ask first, and the run history shows what actually happened
/// never a fake "ran successfully". One presentation modifier per
/// view (two `.alert`s on one view do not both present reliably).
struct AutomationPanelView: View {
    @ObservedObject var appState: AppState

    /// Observed directly, not through AppState, so the view
    /// refreshes when recipes or workspaces change.
    @ObservedObject private var automation: AutomationService
    @ObservedObject private var workspaces: WorkspaceService

    init(appState: AppState) {
        self.appState = appState
        _automation = ObservedObject(wrappedValue: appState.automation)
        _workspaces = ObservedObject(wrappedValue: appState.workspaces)
    }

    /// What the editor sheet is doing. One optional state, so the
    /// sheet can never be open for a recipe that no longer exists
    /// (SnippetsPanelView pattern).
    enum EditorTarget: Identifiable {
        case create
        /// A template pre-fills the editor (name, triggers,
        /// actions); saving creates a normal recipe.
        case template(AutomationRules.RecipeTemplate)
        case edit(AutomationRecipe)
        var id: String {
            switch self {
            case .create: return "create"
            case .template(let template): return "template-\(template.id)"
            case .edit(let recipe): return recipe.id.uuidString
            }
        }
    }

    @State private var editorTarget: EditorTarget?
    @State private var deleteTarget: AutomationRecipe?
    @State private var confirmRunTarget: AutomationRecipe?
    @State private var runMessage: String?
    @State private var runMessageIsError = false
    /// The history stores up to 200 runs but the panel
    /// only showed the first 10, with no way to see the rest.
    @State private var showingAllRuns = false

    private var summaryLabel: String {
        // When the count query fails the label must not
        // claim a wrong number — it says so instead.
        guard let used = automation.automaticRunsUsedThisMonth() else {
            return "\(automation.recipes.count) recipes · automatic runs: couldn't load the count"
        }
        return "\(automation.recipes.count) recipes · \(used) automatic runs this month"
    }

    private func recipeName(for run: AutomationRun) -> String {
        automation.recipes.first { $0.id == run.recipeID }?.name ?? "Deleted recipe"
    }

    private func runNow(_ recipe: AutomationRecipe) {
        switch automation.run(recipe, source: .manual) {
        case .needsConfirmation:
            confirmRunTarget = recipe
        case .blocked(let reason):
            runMessage = reason
            runMessageIsError = true
        case .completed(let run):
            switch run.status {
            case .succeeded:
                runMessage = "“\(recipe.name)” ran successfully."
                runMessageIsError = false
            case .failed:
                runMessage = "“\(recipe.name)” failed: \(run.detail ?? "Unknown error.")"
                runMessageIsError = true
            case .cancelled:
                // Defensive only — a manual run never completes
                // as cancelled (a destructive manual run returns
                // .needsConfirmation instead, and the monthly cap does
                // not apply to manual runs), so this branch cannot
                // fire today. Kept so a future service change that
                // does return a cancelled manual run shows the reason
                // instead of falling through silently.
                runMessage = run.detail ?? "“\(recipe.name)” did not run."
                runMessageIsError = true
            case .running:
                runMessage = "“\(recipe.name)” is running."
                runMessageIsError = false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
                // The confirm-run alert lives on the header, not on
                // this VStack: the VStack already carries the editor
                // .sheet, and one presentation modifier per view is
                // the rule (two presentation modifiers on one view
                // do not both present reliably).
                .alert("Run “\(confirmRunTarget?.name ?? "")” anyway?", isPresented: Binding(
                    get: { confirmRunTarget != nil },
                    set: { if !$0 { confirmRunTarget = nil } }
                )) {
                    Button("Run anyway", role: .destructive) {
                        if let recipe = confirmRunTarget {
                            switch automation.run(recipe, source: .manual, confirmed: true) {
                            case .completed(let run):
                                runMessage = run.status == .succeeded
                                    ? "“\(recipe.name)” ran successfully."
                                    : "“\(recipe.name)” failed: \(run.detail ?? "Unknown error.")"
                                runMessageIsError = run.status != .succeeded
                            case .blocked(let reason):
                                runMessage = reason
                                runMessageIsError = true
                            case .needsConfirmation:
                                // Defensive only — this run was
                                // already confirmed, so the service
                                // never returns.needsConfirmation here.
                                // Kept so a future service change shows
                                // A message instead of falling through.
                                runMessage = "“\(recipe.name)” still needs confirmation."
                                runMessageIsError = true
                            }
                        }
                        confirmRunTarget = nil
                    }
                    Button("Cancel", role: .cancel) { confirmRunTarget = nil }
                } message: {
                    if let recipe = confirmRunTarget {
                        Text("This recipe \(recipe.actions.filter(\.isDestructive).map(\.displayName).joined(separator: " and ")) — that deletes data or quits an app. It will never run on its own.")
                    }
                }
            if let saveError = automation.saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }
            if automation.corruptRecipeCount > 0 {
                Text("\(automation.corruptRecipeCount) recipe\(automation.corruptRecipeCount == 1 ? "" : "s") couldn’t be loaded — their saved data is damaged. They are still stored on this Mac; delete them from the database backup if you want them gone.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let message = runMessage {
                Text(message).font(.caption).foregroundStyle(runMessageIsError ? .red : .secondary)
            }
            if automation.loadFailed {
                ContentUnavailableView("Couldn’t load recipes", systemImage: "exclamationmark.triangle",
                                       description: Text("Your recipes are still saved on this Mac. Try loading them again."))
                Button("Try again") { automation.reload() }.buttonStyle(.bordered)
            } else if automation.recipes.isEmpty {
                ContentUnavailableView("No recipes yet", systemImage: "bolt",
                                       description: Text("Recipes run actions for you — when focus starts, at a time of day, when an app launches. Start with one trigger and one action, or start from a template."))
                HStack(spacing: 8) {
                    Button("New recipe") { editorTarget = .create }.buttonStyle(.borderedProminent)
                    templatesMenu
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(automation.recipes) { recipe in
                            recipeRow(recipe)
                            Divider()
                        }
                        historySection
                    }
                }
                .confirmationDialog("Delete recipe?", isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } }
                ), titleVisibility: .visible) {
                    Button("Delete recipe and its run history", role: .destructive) {
                        if let recipe = deleteTarget {
                            _ = automation.delete(recipe)
                            runMessage = nil
                        }
                        deleteTarget = nil
                    }
                    Button("Cancel", role: .cancel) { deleteTarget = nil }
                } message: {
                    if let recipe = deleteTarget {
                        Text("“\(recipe.name)” and its run history will be deleted. This can’t be undone.")
                    }
                }
            }
        }
        .sheet(item: $editorTarget) { target in
            AutomationEditorView(automation: automation, workspaces: workspaces.workspaces,
                                 target: target, onDone: { editorTarget = nil })
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Automation")
                    .font(.headline)
                Text(summaryLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            templatesMenu
            Button("New recipe") { editorTarget = .create }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("New recipe")
        }
    }

    /// The recipe library — a template opens the editor
    /// prefilled, so a new user starts from a working recipe
    /// instead of a blank form.
    private var templatesMenu: some View {
        Menu("Templates") {
            ForEach(AutomationRules.templates, id: \.id) { template in
                Button {
                    editorTarget = .template(template)
                } label: {
                    Text(template.name)
                    Text(template.description)
                }
            }
        }
        .buttonStyle(.bordered)
    }

    private func recipeRow(_ recipe: AutomationRecipe) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(recipe.name)
                    .font(.body)
                    .strikethrough(!recipe.isEnabled)
                    .foregroundStyle(recipe.isEnabled ? .primary : .secondary)
                Text(recipe.triggers.map(\.displayName).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                Text("→ " + recipe.actions.map(\.displayName).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                if let lastRun = recipe.lastRunAt {
                    Text("Last run \(lastRun, style: .relative) · \(recipe.runCount) run\(recipe.runCount == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Never run")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(spacing: 6) {
                Toggle("", isOn: Binding(
                    get: { recipe.isEnabled },
                    set: { _ = automation.setEnabled(recipe, enabled: $0) }
                ))
                .labelsHidden()
                .accessibilityLabel(recipe.isEnabled ? "Pause \(recipe.name)" : "Resume \(recipe.name)")
                Button("Run") { runNow(recipe) }
                    .buttonStyle(.bordered)
                    .disabled(!recipe.isEnabled)
                    .accessibilityLabel("Run \(recipe.name) now")
                Menu("More") {
                    Button("Edit") { editorTarget = .edit(recipe) }
                    Button("Delete", role: .destructive) { deleteTarget = recipe }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("More actions for \(recipe.name)")
            }
        }
        .padding(.vertical, 6)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Run history")
                .font(.headline)
                .padding(.top, 8)
            if automation.runsLoadFailed {
                // A failed history read is not "no runs yet".
                Text("Run history couldn’t be loaded. Your past runs are still saved — try again from the Automations panel.")
                    .font(.caption).foregroundStyle(.orange)
            } else if automation.runs.isEmpty {
                Text("No runs yet. Run a recipe manually, or wait for a trigger to fire it.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                // The history stores up to 200 runs — show
                // the first 10 with a way to see the rest, instead
                // of silently hiding 190 of them.
                let visibleRuns = showingAllRuns ? automation.runs : Array(automation.runs.prefix(10))
                ForEach(visibleRuns) { run in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: runStatusSymbol(run.status))
                            .foregroundStyle(runStatusColor(run.status))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(recipeName(for: run)) · \(run.startedAt, style: .relative)")
                                .font(.caption)
                            if let detail = run.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                if automation.runs.count > 10 {
                    Button(showingAllRuns ? "Show less" : "Show all \(automation.runs.count) runs") {
                        showingAllRuns.toggle()
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
        }
    }

    private func runStatusSymbol(_ status: AutomationRun.Status) -> String {
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .cancelled: return "minus.circle.fill"
        case .running: return "clock.fill"
        }
    }

    private func runStatusColor(_ status: AutomationRun.Status) -> Color {
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .orange
        case .running: return .secondary
        }
    }
}

// MARK: - Editor

/// create/edit sheet for one recipe. Draft state lives here (not in the
/// Panel), initialised from the target recipe — or from a blank recipe
/// with one manual trigger, so a new recipe is always valid-shaped
/// before the user adds actions. Save is disabled while
/// automationRules.validate reports a problem, and the problem is
/// shown in red; the service re-validates on save, so an invalid
/// recipe can never be saved through any path.
struct AutomationEditorView: View {
    @ObservedObject var automation: AutomationService
    let workspaces: [Workspace]
    let target: AutomationPanelView.EditorTarget
    let onDone: () -> Void

    @State private var name: String
    @State private var isEnabled: Bool
    @State private var triggers: [AutomationRules.Trigger]
    @State private var actions: [AutomationRules.Action]
    @State private var editorError: String?

    init(automation: AutomationService, workspaces: [Workspace],
         target: AutomationPanelView.EditorTarget, onDone: @escaping () -> Void) {
        self.automation = automation
        self.workspaces = workspaces
        self.target = target
        self.onDone = onDone
        switch target {
        case .create:
            _name = State(initialValue: "")
            _isEnabled = State(initialValue: true)
            _triggers = State(initialValue: [.manual])
            _actions = State(initialValue: [])
        case .template(let template):
            _name = State(initialValue: template.name)
            _isEnabled = State(initialValue: true)
            _triggers = State(initialValue: template.triggers)
            _actions = State(initialValue: template.actions)
        case .edit(let recipe):
            _name = State(initialValue: recipe.name)
            _isEnabled = State(initialValue: recipe.isEnabled)
            _triggers = State(initialValue: recipe.triggers)
            _actions = State(initialValue: recipe.actions)
        }
    }

    private var validationMessage: String? {
        AutomationRules.validate(name: name, triggers: triggers, actions: actions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(targetTitle).font(.headline)
            TextField("Recipe name", text: $name)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
            // The Enabled switch only exists when editing: create
            // always enables the recipe, so showing the switch on
            // create would take input and then ignore it.
            if case .edit = target {
                Toggle("Enabled", isOn: $isEnabled)
            }
            if let message = validationMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            if let error = editorError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    triggersSection
                    actionsSection
                }
            }
            HStack {
                Button("Cancel", role: .cancel) { onDone() }
                Spacer()
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(validationMessage != nil)
            }
        }
        .padding()
        // The expanded panel is 560×480 — a 520 minimum height
        // asked for more than the panel it is presented from, so the
        // save/Cancel row could clip on the panel or a small external
        // display. 440 leaves the header + Save row inside 480pt; the
        // scrollView above absorbs the difference.
        .frame(minWidth: 480, minHeight: 440)
    }

    private var targetTitle: String {
        switch target {
        case .create: return "New recipe"
        case .template(let template): return "New recipe — \(template.name)"
        case .edit(let recipe): return "Edit “\(recipe.name)”"
        }
    }

    private var triggersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Triggers").font(.subheadline).bold()
            Text("A recipe runs when any trigger fires. Manual runs only when you press Run.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(triggers.indices, id: \.self) { index in
                HStack(alignment: .top, spacing: 6) {
                    TriggerRowView(trigger: $triggers[index], workspaces: workspaces,
                                   isInstalledApp: { automation.isInstalledApp(bundleID: $0) })
                    Button(role: .destructive) { triggers.remove(at: index) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove trigger")
                    .disabled(triggers.count <= 1)
                }
            }
            Menu("Add trigger") {
                Button("Run manually") { triggers.append(.manual) }
                Button("At a time of day") { triggers.append(.timeOfDay(hour: 9, minute: 0, weekdays: nil)) }
                Button("When focus starts") { triggers.append(.focusStarted) }
                Button("When focus ends") { triggers.append(.focusEnded) }
                Button("When a workspace becomes active") { triggers.append(.workspaceSwitched(workspaceID: nil)) }
                    .disabled(workspaces.isEmpty)
                Button("When an app launches") { triggers.append(.appLaunched(bundleID: "")) }
                Button("When copied text contains…") { triggers.append(.clipboardContains(text: "")) }
            }
            .buttonStyle(.bordered)
        }
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Actions").font(.subheadline).bold()
            Text("Actions run in order and stop at the first failure. Clearing the clipboard and quitting an app need confirmation and never run on their own.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(actions.indices, id: \.self) { index in
                HStack(alignment: .top, spacing: 6) {
                    ActionRowView(action: $actions[index], workspaces: workspaces,
                                  isInstalledApp: { automation.isInstalledApp(bundleID: $0) })
                    Button(role: .destructive) { actions.remove(at: index) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove action")
                }
            }
            if actions.isEmpty {
                Text("No actions yet — add one below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Menu("Add action") {
                Button("Open a workspace") {
                    if let first = workspaces.first { actions.append(.openWorkspace(workspaceID: first.id)) }
                }
                .disabled(workspaces.isEmpty)
                Button("Start a focus session") { actions.append(.startFocus) }
                Button("Create a note") { actions.append(.createNote(text: "")) }
                Button("Create a task") { actions.append(.createTask(title: "")) }
                Button("Open an app") { actions.append(.openApp(bundleID: "")) }
                Button("Pause clipboard capture") { actions.append(.pauseClipboard) }
                Button("Resume clipboard capture") { actions.append(.resumeClipboard) }
                Button("Show a notification") { actions.append(.notify(title: "", body: "")) }
                Button("Clear unpinned clipboard items") { actions.append(.clearClipboard) }
                Button("Quit an app") { actions.append(.quitApp(bundleID: "")) }
            }
            .buttonStyle(.bordered)
        }
    }

    private func save() {
        let result: Result<AutomationRecipe, AutomationService.AutomationSaveError>
        switch target {
        case .create, .template:
            result = automation.create(name: name, triggers: triggers, actions: actions)
        case .edit(let recipe):
            result = automation.update(recipe, name: name, isEnabled: isEnabled,
                                       triggers: triggers, actions: actions)
        }
        switch result {
        case .success:
            editorError = nil
            onDone()
        case .failure(let error):
            editorError = error.localizedDescription
        }
    }
}

// MARK: - Trigger / action rows

/// one trigger with its parameters. Each kind edits its own fields
/// through bindings that rebuild the enum case, so an edit can never
/// leave a trigger half-changed (e.g. an hour with no minute).
struct TriggerRowView: View {
    @Binding var trigger: AutomationRules.Trigger
    let workspaces: [Workspace]
    /// Existence check for bundle IDs, supplied by the editor:
    /// A typo'd appLaunched bundle ID would otherwise silently never
    /// fire. Defaults to "installed" when the editor does not supply
    /// one, so the row never warns on a guess.
    var isInstalledApp: (String) -> Bool = { _ in true }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch trigger {
            case .manual:
                Text("Run manually").font(.body)
                Text("Only runs when you press Run.").font(.caption).foregroundStyle(.secondary)
            case .timeOfDay:
                HStack {
                    Text("At")
                    Stepper(value: hourBinding, in: 0...23) { Text("\(hourBinding.wrappedValue, format: .number.precision(.integerLength(2)))") }
                        .accessibilityLabel("Hour")
                    Text(":")
                    Stepper(value: minuteBinding, in: 0...59) { Text("\(minuteBinding.wrappedValue, format: .number.precision(.integerLength(2)))") }
                        .accessibilityLabel("Minute")
                }
                weekdayToggles
            case .focusStarted:
                Text("When focus starts").font(.body)
            case .focusEnded:
                Text("When focus ends").font(.body)
            case .workspaceSwitched:
                Picker("Workspace", selection: workspaceIDBinding) {
                    Text("Any workspace").tag(nil as UUID?)
                    ForEach(workspaces) { workspace in
                        Text(workspace.name).tag(workspace.id as UUID?)
                    }
                }
                .pickerStyle(.menu)
            case .appLaunched:
                TextField("App bundle ID (e.g. com.apple.TextEdit)", text: bundleIDBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                if let id = appLaunchBundleID, !id.isEmpty, !isInstalledApp(id) {
                    Text("No installed app has this bundle ID — this trigger will never fire. Check the spelling.")
                        .font(.caption).foregroundStyle(.orange)
                }
            case .clipboardContains:
                TextField("Text to look for in copied text", text: clipboardTextBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var hourBinding: Binding<Int> {
        Binding(
            get: { if case .timeOfDay(let h, _, _) = trigger { return h } else { return 9 } },
            set: { newValue in
                if case .timeOfDay(_, let m, let w) = trigger {
                    trigger = .timeOfDay(hour: newValue, minute: m, weekdays: w)
                }
            })
    }

    private var minuteBinding: Binding<Int> {
        Binding(
            get: { if case .timeOfDay(_, let m, _) = trigger { return m } else { return 0 } },
            set: { newValue in
                if case .timeOfDay(let h, _, let w) = trigger {
                    trigger = .timeOfDay(hour: h, minute: newValue, weekdays: w)
                }
            })
    }

    private var weekdayToggles: some View {
        // No day selected = every day (the trigger stores nil then).
        // Toggling a day on builds the list; toggling the last one off
        // returns it to nil, never to an empty list that means
        // something different.
        HStack(spacing: 4) {
            ForEach(1...7, id: \.self) { day in
                // WeekdayName, not a direct shortWeekdaySymbols
                // index — the direct index had no bounds guard and
                // localised with the system locale, while the trigger
                // display and the test use the pinned English
                // names from weekdayName.
                Toggle(AutomationRules.weekdayName(day), isOn: Binding(
                    get: {
                        if case .timeOfDay(_, _, let days) = trigger { return days?.contains(day) ?? false }
                        return false
                    },
                    set: { on in
                        guard case .timeOfDay(let h, let m, let days) = trigger else { return }
                        var list = days ?? []
                        if on {
                            if !list.contains(day) { list.append(day) }
                        } else {
                            list.removeAll { $0 == day }
                        }
                        trigger = .timeOfDay(hour: h, minute: m, weekdays: list.isEmpty ? nil : list.sorted())
                    }))
                .toggleStyle(.button)
                .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
            }
        }
    }

    private var workspaceIDBinding: Binding<UUID?> {
        Binding(
            get: { if case .workspaceSwitched(let id) = trigger { return id } else { return nil } },
            set: { newValue in trigger = .workspaceSwitched(workspaceID: newValue) })
    }

    private var bundleIDBinding: Binding<String> {
        Binding(
            get: { if case .appLaunched(let id) = trigger { return id } else { return "" } },
            set: { newValue in trigger = .appLaunched(bundleID: newValue) })
    }

    /// The appLaunched bundle ID, or nil when the trigger is not an
    /// app-launch trigger. Used for the installed-app warning.
    private var appLaunchBundleID: String? {
        if case .appLaunched(let id) = trigger { return id }
        return nil
    }

    private var clipboardTextBinding: Binding<String> {
        Binding(
            get: { if case .clipboardContains(let text) = trigger { return text } else { return "" } },
            set: { newValue in trigger = .clipboardContains(text: newValue) })
    }
}

/// One action with its parameters, same binding pattern as
/// triggerRowView: an edit rebuilds the whole case, never half of it.
struct ActionRowView: View {
    @Binding var action: AutomationRules.Action
    let workspaces: [Workspace]
    /// Existence check for bundle IDs, supplied by the editor.
    /// Defaults to "installed" when the editor does not supply one.
    var isInstalledApp: (String) -> Bool = { _ in true }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch action {
            case .openWorkspace:
                Picker("Workspace to open", selection: workspaceIDBinding) {
                    ForEach(workspaces) { workspace in
                        Text(workspace.name).tag(workspace.id as UUID?)
                    }
                }
                .pickerStyle(.menu)
            case .startFocus:
                Text("Start a focus session").font(.body)
            case .createNote:
                TextField("Note text", text: noteTextBinding, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            case .createTask:
                TextField("Task title", text: taskTitleBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            case .openApp:
                TextField("App bundle ID (e.g. com.apple.TextEdit)", text: bundleIDBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                if let id = actionBundleID, !id.isEmpty, !isInstalledApp(id) {
                    Text("No installed app has this bundle ID — this action will fail when the recipe runs.")
                        .font(.caption).foregroundStyle(.orange)
                }
            case .pauseClipboard:
                Text("Pause clipboard capture").font(.body)
            case .resumeClipboard:
                Text("Resume clipboard capture").font(.body)
            case .notify:
                TextField("Notification title", text: notifyTitleBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                TextField("Notification body (optional)", text: notifyBodyBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            case .clearClipboard:
                Text("Clear unpinned clipboard items").font(.body)
                Text("Needs confirmation. Pinned items are kept.").font(.caption).foregroundStyle(.secondary)
            case .quitApp:
                TextField("App bundle ID to quit", text: bundleIDBinding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                Text("Needs confirmation.").font(.caption).foregroundStyle(.secondary)
                if let id = actionBundleID, !id.isEmpty, !isInstalledApp(id) {
                    Text("No installed app has this bundle ID — this action will fail when the recipe runs.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var workspaceIDBinding: Binding<UUID?> {
        Binding(
            get: { if case .openWorkspace(let id) = action { return id } else { return workspaces.first?.id } },
            set: { newValue in
                if let newValue { action = .openWorkspace(workspaceID: newValue) }
            })
    }

    private var noteTextBinding: Binding<String> {
        Binding(
            get: { if case .createNote(let text) = action { return text } else { return "" } },
            set: { newValue in action = .createNote(text: newValue) })
    }

    private var taskTitleBinding: Binding<String> {
        Binding(
            get: { if case .createTask(let title) = action { return title } else { return "" } },
            set: { newValue in action = .createTask(title: newValue) })
    }

    private var bundleIDBinding: Binding<String> {
        Binding(
            get: {
                switch action {
                case .openApp(let id), .quitApp(let id): return id
                default: return ""
                }
            },
            set: { newValue in
                switch action {
                case .openApp: action = .openApp(bundleID: newValue)
                case .quitApp: action = .quitApp(bundleID: newValue)
                default: break
                }
            })
    }

    /// The openApp/quitApp bundle ID, or nil for other actions. Used
    /// for the installed-app warning.
    private var actionBundleID: String? {
        switch action {
        case .openApp(let id), .quitApp(let id): return id
        default: return nil
        }
    }

    private var notifyTitleBinding: Binding<String> {
        Binding(
            get: { if case .notify(let title, _) = action { return title } else { return "" } },
            set: { newValue in
                if case .notify(_, let body) = action { action = .notify(title: newValue, body: body) }
            })
    }

    private var notifyBodyBinding: Binding<String> {
        Binding(
            get: { if case .notify(_, let body) = action { return body } else { return "" } },
            set: { newValue in
                if case .notify(let title, _) = action { action = .notify(title: title, body: newValue) }
            })
    }
}
