import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Workflow Automation. The `automation_recipes` and
/// `automation_runs` tables already exist in the v2 schema (Storage.
/// V2Statements); schema v5 adds the run `source` column so
/// manual and automatic runs can be told apart in the history.
/// What this service owns: unlimited recipe CRUD, manual runs,
/// trigger dispatch (focus / workspace / app-launch / clipboard events
/// + a 60-second time poll), and the run history. Automatic runs
/// are unlimited.
/// Safety rules, enforced here (not in the panel, so no path can
/// bypass them):
/// - A recipe containing a destructive action (clear clipboard, quit
/// an app) NEVER runs on a trigger by itself. The service records a
/// cancelled run saying exactly that, instead of running it or
/// silently skipping it. A manual run needs the panel's confirmation
/// first (`confirmed: true`).
/// - A failed action stops the run: later actions do not run, and the
/// run history says which action failed and why. A run never claims
/// success it did not have.
/// - Events arriving while a run executes are QUEUED and drained
/// after it (they used to be dropped, so a focus-ended
/// event during another recipe's run simply never fired its
/// recipes). The queue is bounded and duplicates coalesce. A
/// recipe action can itself fire a trigger (openWorkspace
/// fires workspaceSwitched), so within one drain chain each
/// recipe runs at most once — a recipe can never trigger
/// itself (or a cycle) forever.
/// - A failed persist never leaves a phantom recipe: save reconciles
/// memory with disk on failure (the class — WorkspaceService
/// pattern, fixed from the start here).
/// Honest limits, stated here and in the panel:
/// - Time triggers are polled about once a minute with a 5-minute
/// grace window (Core matchesTime). A recipe is never run long after
/// its time without the user knowing, and never twice in one day.
/// If polls were missed (the Mac slept, or the app was closed
/// briefly), a trigger that fell in the missed gap still fires,
/// but only within 60 minutes of its time — after that it
/// waits for tomorrow.
/// - "Mute notifications" is not an action (: no sanctioned API
/// for global Focus / notification interception). `.notify` writes to
/// the in-app centre (table) instead.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class AutomationService: ObservableObject, @unchecked Sendable {
    @Published private(set) var recipes: [AutomationRecipe] = []
    /// Newest first, at most 200 (pruned in SQLite too — see pruneRuns).
    @Published private(set) var runs: [AutomationRun] = []
    /// True when the last load from SQLite failed, so the panel can show
    /// A data error with a retry instead of an empty list that looks
    /// like "no recipes yet" (no silent failures).
    @Published private(set) var loadFailed = false
    /// Last persist failure, if any. Cleared on the next successful save.
    @Published private(set) var saveError: String?
    /// The run history failed to load — distinct from the
    /// recipe load failure above, so a failed history read does
    /// not look like "no runs yet". Set on every loadRuns; the
    /// Panel shows it instead of the empty state.
    @Published private(set) var runsLoadFailed = false
    /// Rows in automation_recipes whose trigger/action JSON could not be
    /// decoded. They stay in the database (never deleted silently) but
    /// are not loaded into memory, because running a recipe the code
    /// cannot understand would be unsafe. The panel shows the count.
    @Published private(set) var corruptRecipeCount = 0

    /// Executes one action and reports what actually happened. Wired by
    /// AppState to the real services (Notes/Tasks/Timer/Clipboard/
    /// Workspaces/NSWorkspace). Tests inject a stub. Nil means no
    /// executor was wired: runs are blocked, never faked as succeeded.
    var actionExecutor: ((AutomationRules.Action) -> AutomationRules.ActionOutcome)?

    enum RunSource: String {
        case manual, automatic
        /// The persisted form — same raw values, stored in
        /// `automation_runs.source`.
        var modelSource: AutomationRun.Source {
            switch self {
            case .manual: return .manual
            case .automatic: return .automatic
            }
        }
    }

    enum RunOutcome {
        case completed(AutomationRun)
        /// Manual run of a destructive recipe without confirmation.
        /// Nothing ran and nothing was recorded — the panel asks first.
        case needsConfirmation
        /// Nothing ran. The reason is user-facing copy (paused recipe,
        /// no executor, another run in progress).
        case blocked(String)
    }

    enum AutomationSaveError: Error, LocalizedError, Equatable {
        case invalid(String)
        case duplicateName(String)
        case notFound
        case saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message):
                return message
            case .duplicateName(let name):
                return "A recipe called “\(name)” already exists. Pick a different name."
            case .notFound:
                return "That recipe no longer exists."
            case .saveFailed(let message):
                return "Couldn’t save the recipe: \(message)"
            }
        }
    }

    private let storage: Storage
    private let defaults: UserDefaults
    private var timeTimer: Timer?
    /// Last day a time trigger fired, keyed "recipeID-triggerJSON".
    /// Persisted in UserDefaults: a relaunch inside the same
    /// day does not re-fire a recipe that already ran. A recipe whose
    /// time passed while the app was closed fires on launch only if
    /// it is still inside the 5-minute grace window, or inside the
    /// 60-minute sleep catch-up when the app was polling
    /// shortly before — otherwise it waits for tomorrow.
    private var lastTimeFire: [String: Date] = [:]
    /// When the time triggers were last polled. Persisted: a
    /// gap since the last poll is how the service knows polls were
    /// missed (sleep, or the app closed briefly) and a trigger needs
    /// catching up. Nil on a first launch — no catch-up without a
    /// recorded poll to measure the gap from.
    private var lastPollDate: Date?
    /// True while a run executes. Events arriving meanwhile are
    /// queued, never dispatched re-entrantly.
    private var isExecuting = false
    /// Events that arrived while a run executed, drained in
    /// order after it. Bounded; duplicates coalesce —
    /// ten identical clipboard events during one run are one
    /// event, not ten recipe runs.
    private var pendingEvents: [AutomationRules.Event] = []
    private static let pendingEventCap = 20
    /// True while handle/run is draining the queue, so a
    /// re-entrant handle enqueues instead of recursing.
    private var isDrainingEvents = false
    /// Recipes that already ran in the current drain chain. A
    /// recipe whose own action fires its trigger (or a cycle
    /// A→B→A) runs once per chain, never forever.
    private var chainRanRecipeIDs: Set<UUID> = []

    init(storage: Storage, defaults: UserDefaults = .standard) {
        self.storage = storage
        self.defaults = defaults
        load()
        restoreTimeTriggerState()
    }

    // MARK: - Start / stop (event sources)

    /// Starts the time poll and the app-launch observer. Called once by
    /// AppState after wiring the executor. Idempotent: a second call
    /// does nothing (the observer is registered once, the timer once).
    func start() {
        guard timeTimer == nil else { return }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        timeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkTimeTriggers()
        }
        // Check immediately too: a recipe due in the next minute should
        // not wait a full poll interval after launch.
        checkTimeTriggers()
    }

    /// Stops the time poll and the app-launch observer (tests / shutdown).
    func stop() {
        timeTimer?.invalidate()
        timeTimer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func appDidLaunch(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else { return }
        handle(event: .appLaunched(bundleID: bundleID))
    }

    // MARK: - Load / reload

    private func load() {
        do {
            let rows = try storage.query(
                "SELECT id, name, is_enabled, triggers, actions, created_at, last_run_at, run_count FROM automation_recipes ORDER BY created_at ASC;",
                params: [])
            var loaded: [AutomationRecipe] = []
            var corrupt = 0
            for row in rows {
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let name = row["name"]?.asText,
                      let created = row["created_at"]?.asTimeInterval,
                      let triggersJSON = row["triggers"]?.asText,
                      let actionsJSON = row["actions"]?.asText,
                      let triggersData = triggersJSON.data(using: .utf8),
                      let actionsData = actionsJSON.data(using: .utf8),
                      let triggers = try? JSONDecoder().decode([AutomationRules.Trigger].self, from: triggersData),
                      let actions = try? JSONDecoder().decode([AutomationRules.Action].self, from: actionsData) else {
                    // A row that cannot be decoded is corrupt data, not
                    // an empty recipe list: count it (panel shows it)
                    // And keep the row on disk — never delete user data
                    // silently because the code cannot read it.
                    corrupt += 1
                    continue
                }
                let lastRun = row["last_run_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                loaded.append(AutomationRecipe(id: id, name: name,
                                               isEnabled: (row["is_enabled"]?.asInt ?? 1) == 1,
                                               triggers: triggers, actions: actions,
                                               createdAt: Date(timeIntervalSince1970: created),
                                               lastRunAt: lastRun,
                                               runCount: Int(row["run_count"]?.asInt ?? 0)))
            }
            recipes = loaded
            corruptRecipeCount = corrupt
            loadFailed = false
        } catch {
            recipes = []
            runs = []
            corruptRecipeCount = 0
            loadFailed = true
        }
        loadRuns()
    }

    private func loadRuns() {
        // A run interrupted by a crash or force-quit stays
        // `.running` in SQLite forever — the panel would show "is
        // running" on every launch for a run that will never finish.
        // Reconcile on load: mark it failed with the reason, in the
        // database as well as in memory, so the history is honest and
        // the row never resurrects as running. This runs in init, when
        // no run can be executing in this process, so every `.running`
        // Row here is genuinely stale.
        try? storage.execute(
            "UPDATE automation_runs SET status = 'failed', finished_at = ?, detail = ? WHERE status = 'running';",
            params: [.real(Date().timeIntervalSince1970),
                     .text("Interrupted — NotchDesk closed while this run was executing.")])
        do {
            let rows = try storage.query(
                "SELECT id, recipe_id, started_at, finished_at, status, detail, source FROM automation_runs ORDER BY started_at DESC LIMIT 200;",
                params: [])
            runs = rows.compactMap { row in
                guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                      let recipeIDStr = row["recipe_id"]?.asText, let recipeID = UUID(uuidString: recipeIDStr),
                      let started = row["started_at"]?.asTimeInterval,
                      let statusRaw = row["status"]?.asText,
                      let status = AutomationRun.Status(rawValue: statusRaw) else { return nil }
                let finished = row["finished_at"]?.asTimeInterval.map { Date(timeIntervalSince1970: $0) }
                // Unknown/missing source reads as automatic;
                // the row still loads (history is never dropped
                // over a source value the code does not recognise).
                let source = row["source"]?.asText.flatMap(AutomationRun.Source.init(rawValue:)) ?? .automatic
                return AutomationRun(id: id, recipeID: recipeID,
                                     startedAt: Date(timeIntervalSince1970: started),
                                     finishedAt: finished, status: status,
                                     detail: row["detail"]?.asText,
                                     source: source)
            }
            runsLoadFailed = false
        } catch {
            // A failed history read used to empty `runs`
            // Silently — the panel then showed "No runs yet" for
            // A history that exists but could not be read. Surface
            // it; the previous runs stay on screen until a read
            // succeeds (a failed read must not erase them).
            runsLoadFailed = true
        }
    }

    /// Re-reads from SQLite (panel Retry button after a load failure).
    func reload() { load() }

    // MARK: - Run counts

    /// executed automatic runs this month (succeeded/failed only —
    /// cancelled runs never ran; manual runs never count),
    /// for the panel's summary label. Nil when the count query
    /// fails — the panel says the count could not be
    /// loaded instead of showing a wrong number.
    func automaticRunsUsedThisMonth() -> Int? {
        guard let monthStart = Calendar.current.date(
            from: Calendar.current.dateComponents([.year, .month], from: Date())) else { return nil }
        let rows = try? storage.query(
            "SELECT COUNT(*) AS n FROM automation_runs WHERE source = 'automatic' AND status IN ('succeeded', 'failed') AND started_at >= ?;",
            params: [.real(monthStart.timeIntervalSince1970)])
        guard let n = rows?.first?["n"]?.asInt else { return nil }
        return Int(n)
    }

    /// True when an app with this bundle ID is installed.
    /// The editor uses it to warn about a typo'd bundle ID before
    /// the recipe is saved — an appLaunched trigger for a bundle ID
    /// no app has would otherwise silently never fire (unlike
    /// openApp/quitApp, which fail honestly at runtime).
    func isInstalledApp(bundleID: String) -> Bool {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
    }

    // MARK: - Create / update / delete / enable

    /// duplicate-name equality with a FIXED locale. The old
    /// code compared lowercased in the user's locale, so on a
    /// turkish system "I" folded to "ı" and two different names
    /// compared equal (or the same name compared different) —
    /// A recipe could be refused as a duplicate, or a real
    /// duplicate could slip through, depending on the Mac's
    /// language. en_US_POSIX folding is the same everywhere.
    private static func sameName(_ a: String, _ b: String) -> Bool {
        let locale = Locale(identifier: "en_US_POSIX")
        return a.folding(options: .caseInsensitive, locale: locale)
            == b.folding(options: .caseInsensitive, locale: locale)
    }

    @discardableResult
    func create(name: String, triggers: [AutomationRules.Trigger],
                actions: [AutomationRules.Action]) -> Result<AutomationRecipe, AutomationSaveError> {
        if let problem = AutomationRules.validate(name: name, triggers: triggers, actions: actions) {
            return .failure(.invalid(problem))
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if recipes.contains(where: { Self.sameName($0.name, cleanName) }) {
            return .failure(.duplicateName(cleanName))
        }
        // Store trimmed trigger text — an untrimmed needle
        // or bundle ID saved here could never fire.
        let triggers = AutomationRules.normalisedTriggers(triggers)
        let recipe = AutomationRecipe(name: cleanName, triggers: triggers, actions: actions)
        recipes.append(recipe)
        guard save(recipe) else {
            // Reconcile: a failed write must not leave a phantom recipe
            // in the list (class, WorkspaceService pattern).
            recipes.removeAll { $0.id == recipe.id }
            load()
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        return .success(recipe)
    }

    /// Edits a recipe. A call that changes nothing is a no-op: it must
    /// not rewrite the row or bump anything (same rule as
    /// snippetsService.update, an editor sheet that saves on
    /// dismiss must not rewrite an untouched recipe).
    @discardableResult
    func update(_ recipe: AutomationRecipe, name: String, isEnabled: Bool,
                triggers: [AutomationRules.Trigger],
                actions: [AutomationRules.Action]) -> Result<AutomationRecipe, AutomationSaveError> {
        guard let idx = recipes.firstIndex(where: { $0.id == recipe.id }) else {
            return .failure(.notFound)
        }
        if let problem = AutomationRules.validate(name: name, triggers: triggers, actions: actions) {
            return .failure(.invalid(problem))
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if recipes.contains(where: { $0.id != recipe.id && Self.sameName($0.name, cleanName) }) {
            return .failure(.duplicateName(cleanName))
        }
        var updated = recipes[idx]
        updated.name = cleanName
        updated.isEnabled = isEnabled
        // Store trimmed trigger text (see create).
        updated.triggers = AutomationRules.normalisedTriggers(triggers)
        updated.actions = actions
        guard updated.name != recipes[idx].name || updated.isEnabled != recipes[idx].isEnabled
                || updated.triggers != recipes[idx].triggers || updated.actions != recipes[idx].actions else {
            return .success(recipes[idx]) // Unchanged: no rewrite
        }
        let previous = recipes[idx]
        recipes[idx] = updated
        guard save(updated) else {
            recipes[idx] = previous // Restore the in-memory copy, then reconcile
            load()
            return .failure(.saveFailed(saveError ?? "Unknown database error."))
        }
        return .success(updated)
    }

    /// Enables/disables a recipe (the per-recipe on/off switch). A
    /// paused recipe never fires on a trigger and its Run button is
    /// disabled in the panel; this is the backstop for both.
    @discardableResult
    func setEnabled(_ recipe: AutomationRecipe, enabled: Bool) -> Bool {
        guard let idx = recipes.firstIndex(where: { $0.id == recipe.id }) else { return false }
        guard recipes[idx].isEnabled != enabled else { return true }
        let previous = recipes[idx]
        recipes[idx].isEnabled = enabled
        guard save(recipes[idx]) else {
            recipes[idx] = previous
            load()
            return false
        }
        return true
    }

    /// Deletes a recipe. Its run history goes with it (the foreign key
    /// is ON DELETE CASCADE): the panel's confirmation says so, so the
    /// history is never deleted as a surprise.
    @discardableResult
    func delete(_ recipe: AutomationRecipe) -> Bool {
        guard let idx = recipes.firstIndex(where: { $0.id == recipe.id }) else { return false }
        recipes.remove(at: idx)
        do {
            try storage.execute("DELETE FROM automation_recipes WHERE id = ?;",
                                params: [.text(recipe.id.uuidString)])
            // The FK cascade deletes the run rows in SQLite, but
            // the in-memory `runs` list is a separate copy — without
            // this line the panel kept showing the deleted recipe's
            // runs as "Deleted recipe" until relaunch, even though the
            // confirmation promised the history was deleted.
            runs.removeAll { $0.recipeID == recipe.id }
            saveError = nil
            return true
        } catch {
            saveError = error.localizedDescription
            load() // Reconcile memory with disk
            return false
        }
    }

    // MARK: - Running

    /// runs a recipe. Manual runs need `confirmed: true` when the
    /// recipe is destructive; automatic (trigger-fired) runs never get
    /// confirmation, so a destructive recipe is recorded as cancelled
    /// instead of running. See the class header for the full rules.
    @discardableResult
    func run(_ recipe: AutomationRecipe, source: RunSource, confirmed: Bool = false) -> RunOutcome {
        guard let stored = recipes.first(where: { $0.id == recipe.id }) else {
            return .blocked("That recipe no longer exists.")
        }
        guard stored.isEnabled else {
            return .blocked("“\(stored.name)” is paused. Turn it on to run it.")
        }
        guard !isExecuting else {
            return .blocked("Another recipe is already running. Try again in a moment.")
        }
        guard actionExecutor != nil else {
            return .blocked("Automation actions are not available yet.")
        }
        if stored.triggers.isEmpty || stored.actions.isEmpty {
            return .blocked("“\(stored.name)” has no triggers or actions to run.")
        }
        switch source {
        case .automatic:
            if stored.needsConfirmation {
                let run = recordRun(recipe: stored, status: .cancelled,
                                    detail: "This recipe clears data or quits an app, so it never runs on its own. Run it manually from the Automations panel.",
                                    source: source)
                return .completed(run)
            }
        case .manual:
            if stored.needsConfirmation, !confirmed {
                return .needsConfirmation
            }
        }
        let outcome = execute(stored, source: source)
        // Events queued during this run (its actions can
        // fire triggers) drain now, not whenever the next event
        // happens to arrive. No-op while already draining. The
        // recipe that just ran seeds the chain, so a manual run
        // cannot re-trigger itself through its own actions.
        drainEvents(seedChain: [stored.id])
        return outcome
    }

    /// The actual execution, after all the gates above passed. Runs
    /// actions in order and stops at the first failure; later actions
    /// do not run, and the history says which action failed and why.
    private func execute(_ recipe: AutomationRecipe, source: RunSource) -> RunOutcome {
        isExecuting = true
        defer { isExecuting = false }
        var run = AutomationRun(recipeID: recipe.id, startedAt: Date(), source: source.modelSource)
        // If the history row could not be saved, the recipe
        // must not run and then report success while the history shows
        // nothing. Fail honestly before any action runs — and do not
        // append the run to the in-memory list, so memory stays equal
        // to disk (a row with no saved row must not appear in history).
        guard insertRun(&run) else {
            run.finishedAt = Date()
            run.status = .failed
            run.detail = "Could not save the run history — the recipe did not run."
            return .completed(run)
        }
        var lines: [String] = []
        var allSucceeded = true
        for action in recipe.actions {
            // The executor is non-nil on entry (run blocks without
            // one), but if it ever becomes nil mid-run the run must
            // fail, not succeed with actions silently skipped: the old
            // `break` here left allSucceeded true on a partial run.
            guard let executor = actionExecutor else {
                lines.append("• \(action.displayName): Automation actions are not available.")
                allSucceeded = false
                break
            }
            let outcome = executor(action)
            lines.append("• \(action.displayName): \(outcome.message)")
            if !outcome.isSuccess {
                allSucceeded = false
                break // Stop at the first failure — do not run the rest
            }
        }
        run.finishedAt = Date()
        run.status = allSucceeded ? .succeeded : .failed
        run.detail = lines.joined(separator: "\n")
        finishRun(run)
        // The recipe's own counters: last run + total runs. A failed
        // save here does not fail the run — the run already happened
        // and is recorded; saveError carries the trace. save clears
        // saveError on success, so preserve an earlier error (e.g. a
        // failed run-row insert) instead of letting the counter save
        // erase it.
        if let idx = recipes.firstIndex(where: { $0.id == recipe.id }) {
            let errorBeforeCounterSave = saveError
            recipes[idx].lastRunAt = run.startedAt
            recipes[idx].runCount += 1
            _ = save(recipes[idx])
            if saveError == nil { saveError = errorBeforeCounterSave }
        }
        return .completed(run)
    }

    // MARK: - Trigger dispatch

    /// fires every enabled recipe whose triggers match this event.
    /// A recipe fires once per event even if several of its triggers
    /// match. Events arriving while a run executes are queued and
    /// drained after it, with each recipe running at most
    /// once per drain chain so self-triggering cannot loop.
    func handle(event: AutomationRules.Event) {
        guard !isExecuting, !isDrainingEvents else {
            enqueue(event)
            return
        }
        drainEvents(startingWith: event)
    }

    private func enqueue(_ event: AutomationRules.Event) {
        guard pendingEvents.count < Self.pendingEventCap,
              !pendingEvents.contains(event) else { return }
        pendingEvents.append(event)
    }

    /// Dispatches one event, then every queued event in order.
    /// Called by handle and at the end of a manual run (events
    /// queued during a manual run must not wait for the next
    /// event that may never come).
    private func drainEvents(startingWith first: AutomationRules.Event? = nil,
                             seedChain: Set<UUID> = []) {
        guard !isDrainingEvents, !isExecuting else { return }
        isDrainingEvents = true
        chainRanRecipeIDs = seedChain
        if let first { dispatch(first) }
        while !pendingEvents.isEmpty {
            dispatch(pendingEvents.removeFirst())
        }
        isDrainingEvents = false
        chainRanRecipeIDs = []
    }

    private func dispatch(_ event: AutomationRules.Event) {
        let firing = recipes.filter { recipe in
            recipe.isEnabled
                && !chainRanRecipeIDs.contains(recipe.id)
                && recipe.triggers.contains { AutomationRules.matches($0, event: event) }
        }
        for recipe in firing {
            chainRanRecipeIDs.insert(recipe.id)
            _ = run(recipe, source: .automatic)
        }
    }

    /// UserDefaults key for the persisted once-per-day fired keys
    /// . Stored as JSON [triggerKey: dayStartInterval]: a
    /// dictionary of Doubles bridges unreliably through UserDefaults,
    /// so it is encoded explicitly.
    private static let lastTimeFireDefaultsKey = "notchdesk.automation.lastTimeFire"
    /// UserDefaults key for the last time-trigger poll, as a
    /// timeInterval since 1970.
    private static let lastPollDefaultsKey = "notchdesk.automation.lastPoll"

    /// Restores the fired keys from the previous launch.
    /// Entries from earlier days can never block anything (the guard
    /// compares same-day only), so they are dropped here instead of
    /// accumulating forever — including keys for recipes deleted
    /// since the last launch.
    private func restoreTimeTriggerState() {
        guard let data = defaults.data(forKey: Self.lastTimeFireDefaultsKey),
              let intervals = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else { return }
        lastTimeFire = intervals.mapValues { Date(timeIntervalSince1970: $0) }
            .filter { Calendar.current.isDateInToday($0.value) }
        // Restore the last poll time too — without it, a
        // relaunch after sleep could not tell a missed gap from a
        // normal interval.
        if let number = defaults.object(forKey: Self.lastPollDefaultsKey) as? NSNumber {
            lastPollDate = Date(timeIntervalSince1970: number.doubleValue)
        }
    }

    /// Writes the fired keys so a restart inside the grace window
    /// does not fire the same recipe twice in one day.
    private func persistTimeTriggerState() {
        guard let data = try? JSONEncoder().encode(lastTimeFire.mapValues { $0.timeIntervalSince1970 }) else { return }
        defaults.set(data, forKey: Self.lastTimeFireDefaultsKey)
    }

    /// The start of the missed-poll window for the catch-up,
    /// or nil when there is nothing to catch up. A gap over 90
    /// seconds means at least one 60-second poll was missed; a gap
    /// over 60 minutes means the app was closed for hours, and a
    /// trigger whose time passed waits for tomorrow.
    private func catchUpStart(now: Date) -> Date? {
        guard let lastPoll = lastPollDate else { return nil }
        let gap = now.timeIntervalSince(lastPoll)
        guard gap > 90, gap <= 60 * 60 else { return nil }
        return lastPoll
    }

    /// True when a time trigger fell inside a missed-poll gap and is
    /// still within 60 minutes of its time. Checks today and
    /// yesterday, so a 23:59 trigger polled at 00:01 the next day is
    /// caught, and the weekday is the trigger day's own weekday.
    private func isCatchUpDue(_ trigger: AutomationRules.Trigger, now: Date, since lastPoll: Date) -> Bool {
        let calendar = Calendar.current
        for dayOffset in [0, -1] {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: now),
                  let fireDate = AutomationRules.triggerDate(trigger, on: day),
                  fireDate >= lastPoll, fireDate <= now,
                  now.timeIntervalSince(fireDate) <= 60 * 60,
                  AutomationRules.allowsWeekday(trigger, on: fireDate) else { continue }
            return true
        }
        return false
    }

    /// Polls time triggers (called by the 60-second timer and once at
    /// start). A recipe fires once per call even if it has several
    /// matching time triggers, and once per day per trigger (the
    /// lastTimeFire guard) — a slow poll must never double-run a
    /// recipe.
    func checkTimeTriggers(now: Date = Date()) {
        guard !isExecuting else { return }
        let today = Calendar.current.startOfDay(for: now)
        // A gap since the last poll means polls were missed
        // (sleep, or the app closed briefly). Only a bounded gap
        // catches up: over 60 minutes since the last poll, a trigger
        // whose time passed waits for tomorrow instead.
        let catchUpSince = catchUpStart(now: now)
        var firedRecipeIDs = Set<UUID>()
        for recipe in recipes where recipe.isEnabled {
            guard !firedRecipeIDs.contains(recipe.id) else { continue }
            for trigger in recipe.triggers {
                let due = AutomationRules.matchesTime(trigger, at: now)
                    || (catchUpSince.map { isCatchUpDue(trigger, now: now, since: $0) } ?? false)
                guard due else { continue }
                // Keyed by the trigger's content, not its index: if
                // the user edits the recipe and reorders its triggers,
                // an index key would let a fired trigger fire again
                // (new index) or block a different trigger (inherited
                // index). An edited trigger is a different trigger and
                // May fire; an unchanged one never fires twice a day.
                let key: String
                if let data = try? JSONEncoder().encode(trigger),
                   let json = String(data: data, encoding: .utf8) {
                    key = "\(recipe.id.uuidString)-\(json)"
                } else {
                    key = "\(recipe.id.uuidString)-\(trigger.displayName)"
                }
                if let last = lastTimeFire[key], Calendar.current.isDate(last, inSameDayAs: today) {
                    continue // Already fired today for this trigger
                }
                firedRecipeIDs.insert(recipe.id)
                // Mark the trigger fired only after a run
                // actually started. The old code marked it before
                // run, so a run blocked by a nil executor lost the
                // trigger for the day with no record. A.completed
                // outcome (including a cancelled run — the block IS
                // the recorded outcome) marks it; a.blocked run does
                // not, so the next poll retries.
                let outcome = run(recipe, source: .automatic)
                if case .completed = outcome {
                    lastTimeFire[key] = today
                    persistTimeTriggerState() // Survive a restart inside the grace window
                }
                break // One run per recipe per poll, even with two time triggers
            }
        }
        // The poll happened: record it, so the next poll can tell a
        // missed gap from a normal 60-second interval. Not updated on
        // the isExecuting early return above — a poll that did not
        // run must not hide the gap.
        lastPollDate = now
        defaults.set(now.timeIntervalSince1970, forKey: Self.lastPollDefaultsKey)
    }

    // MARK: - Persistence (private)


    private func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Writes a recipe row (insert or replace). Returns false on any
    /// failure and sets saveError; the caller reconciles memory.
    @discardableResult
    private func save(_ recipe: AutomationRecipe) -> Bool {
        guard let triggersJSON = encodeJSON(recipe.triggers),
              let actionsJSON = encodeJSON(recipe.actions) else {
            saveError = "Couldn’t save the recipe: its triggers or actions could not be stored."
            return false
        }
        do {
            try storage.execute("""
                INSERT INTO automation_recipes (id, name, is_enabled, triggers, actions, created_at, last_run_at, run_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, is_enabled=excluded.is_enabled,
                triggers=excluded.triggers, actions=excluded.actions, last_run_at=excluded.last_run_at,
                run_count=excluded.run_count;
                """,
                params: [.text(recipe.id.uuidString), .text(recipe.name),
                         .integer(recipe.isEnabled ? 1 : 0),
                         .text(triggersJSON), .text(actionsJSON),
                         .real(recipe.createdAt.timeIntervalSince1970),
                         recipe.lastRunAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                         .integer(Int64(recipe.runCount))])
            saveError = nil
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    /// Inserts the run row (status.running) and publishes it at the
    /// top of the history immediately, so a long run is visible while
    /// it executes instead of appearing only when it finishes.
    /// Returns false when the row could not be saved: the
    /// caller must fail the run honestly instead of executing actions
    /// and reporting success while the history shows nothing.
    @discardableResult
    private func insertRun(_ run: inout AutomationRun) -> Bool {
        do {
            try storage.execute(
                "INSERT INTO automation_runs (id, recipe_id, started_at, finished_at, status, detail, source) VALUES (?, ?, ?, ?, ?, ?, ?);",
                params: [.text(run.id.uuidString), .text(run.recipeID.uuidString),
                         .real(run.startedAt.timeIntervalSince1970), .null,
                         .text(run.status.rawValue), .null, .text(run.source.rawValue)])
            runs.insert(run, at: 0)
            if runs.count > 200 { runs.removeLast(runs.count - 200) }
            return true
        } catch {
            // The caller fails the run honestly instead (see
            // execute): no action runs, and nothing is appended to
            // the in-memory list, so memory stays equal to disk.
            // SaveError carries the trace.
            saveError = error.localizedDescription
            return false
        }
    }

    private func finishRun(_ run: AutomationRun) {
        // A failed finish used to leave the database row
        // `.running` forever while memory said finished. Retry once
        // A transient failure should not lose the finish — and if
        // it still fails, say so in the run's own detail, so the
        // history does not claim a save that never happened. (The
        // next load's reconcile will still mark the row failed
        // as "Interrupted" and overwrite that warning — a known
        // residual.)
        var runToStore = run
        let saved = updateRunRow(runToStore) || updateRunRow(runToStore)
        if !saved {
            runToStore.detail = [run.detail,
                                 "Warning: this run could not be saved — it will not survive a relaunch."]
                .compactMap { $0 }.joined(separator: "\n")
        }
        if let idx = runs.firstIndex(where: { $0.id == runToStore.id }) {
            runs[idx] = runToStore
        }
        pruneRuns()
    }

    /// One attempt to write a finished run row. Returns false on
    /// failure and sets saveError; clears saveError on success, so a
    /// transient failure rescued by the retry does not leave a stale
    /// banner behind.
    @discardableResult
    private func updateRunRow(_ run: AutomationRun) -> Bool {
        do {
            try storage.execute(
                "UPDATE automation_runs SET finished_at = ?, status = ?, detail = ? WHERE id = ?;",
                params: [run.finishedAt.map { SQLiteValue.real($0.timeIntervalSince1970) } ?? .null,
                         .text(run.status.rawValue),
                         run.detail.map(SQLiteValue.text) ?? .null,
                         .text(run.id.uuidString)])
            saveError = nil
            return true
        } catch {
            saveError = error.localizedDescription
            return false
        }
    }

    /// Records a run that never executed (cap reached, or destructive
    /// recipe on a trigger). It is history, not a failure of the
    /// recipe: the user can see exactly why it did not run.
    /// At most one cancelled row per recipe per day per
    /// reason. The old code wrote one row per trigger event — a
    /// free user's clipboardContains recipe wrote a row (plus a
    /// recipe UPDATE and a prune) on EVERY matching copy, and the
    /// 200-row cap evicted genuine history. A repeat with the
    /// same recipe, status, detail and calendar day returns the
    /// existing row without writing anything: the reason is
    /// already in history, and the outcome still carries it.
    /// The dedup reads the in-memory `runs`, which load fills
    /// from the database (newest 200), so it holds across a
    /// restart as long as the row has not been pruned away.
    @discardableResult
    private func recordRun(recipe: AutomationRecipe, status: AutomationRun.Status, detail: String,
                           source: RunSource) -> AutomationRun {
        if status == .cancelled,
           let existing = runs.first(where: {
               $0.recipeID == recipe.id && $0.status == status && $0.detail == detail
                   && Calendar.current.isDate($0.startedAt, inSameDayAs: Date())
           }) {
            return existing
        }
        var run = AutomationRun(recipeID: recipe.id, startedAt: Date(), status: status, detail: detail,
                                source: source.modelSource)
        run.finishedAt = run.startedAt // A cancelled run finishes instantly; use startedAt for both timestamps (no force-unwrap of finishedAt)
        do {
            try storage.execute(
                "INSERT INTO automation_runs (id, recipe_id, started_at, finished_at, status, detail, source) VALUES (?, ?, ?, ?, ?, ?, ?);",
                params: [.text(run.id.uuidString), .text(run.recipeID.uuidString),
                         .real(run.startedAt.timeIntervalSince1970),
                         .real(run.startedAt.timeIntervalSince1970),
                         .text(run.status.rawValue), .text(detail), .text(run.source.rawValue)])
            runs.insert(run, at: 0)
            if runs.count > 200 { runs.removeLast(runs.count - 200) }
        } catch {
            saveError = error.localizedDescription
        }
        // A cancelled run is still an attempt — the recipe row
        // must show it. Without this, a recipe blocked 50 times said
        // "Never run" while its history showed the blocks. runCount
        // is NOT bumped: it counts executed runs, and a cancelled run
        // never executed.
        if let idx = recipes.firstIndex(where: { $0.id == recipe.id }) {
            let errorBeforeRecipeSave = saveError
            let previousLastRunAt = recipes[idx].lastRunAt
            recipes[idx].lastRunAt = run.startedAt
            if save(recipes[idx]) {
                // The recipe save succeeding must not erase the trace
                // of a failed run-row insert above (class).
                if saveError == nil { saveError = errorBeforeRecipeSave }
            } else {
                recipes[idx].lastRunAt = previousLastRunAt
            }
        }
        pruneRuns()
        return run
    }

    /// Keeps the newest 200 runs in SQLite (the in-memory list is
    /// capped the same way). A run history that grows forever is a
    /// slow disk leak; 200 is enough history for a user to see what
    /// ran, and old runs are gone, not kept in a hidden table.
    private func pruneRuns() {
        try? storage.execute(
            "DELETE FROM automation_runs WHERE id NOT IN (SELECT id FROM automation_runs ORDER BY started_at DESC LIMIT 200);",
            params: [])
    }
}
