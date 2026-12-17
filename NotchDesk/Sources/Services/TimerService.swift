import Combine
import Foundation
import NotchDeskCore
import UserNotifications

/// Focus timer. The state machine is pure (Core FocusTimer);
/// this service owns persistence + notifications, so the timer survives
/// A restart and a crash.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class TimerService: ObservableObject, @unchecked Sendable {
    @Published private(set) var phase: FocusTimer.Phase = .idle
    @Published private(set) var remaining: TimeInterval = 0
    /// Which phase was running when pause was called
    /// (nil when not paused). Views and the automation executor
    /// need it to tell a paused stopwatch from a paused focus
    /// session — the two resume very differently.
    var pausedPhase: FocusTimer.Phase? { phase == .paused ? core.prePausePhase : nil }
    @Published private(set) var completedSessionsToday: Int = 0
    /// Elapsed time while the stopwatch runs (0 otherwise).
    @Published private(set) var stopwatchElapsed: TimeInterval = 0
    /// Today's completed work sessions, from the
    /// focus_sessions table — the history the dead table
    /// never had. Best-effort: the UserDefaults count is the
    /// source of truth for "sessions today"; a failed row
    /// write never blocks the timer.
    @Published private(set) var sessionsToday: [FocusSession] = []

    /// One completed work session.
    struct FocusSession: Identifiable, Equatable, Codable {
        let id: UUID
        let startedAt: Date
        let endedAt: Date
        var minutes: Int { max(1, Int(endedAt.timeIntervalSince(startedAt) / 60)) }
    }

    /// Called when a focus session starts or ends (the
    /// focusStarted / focusEnded triggers). Wired by AppState to
    /// AutomationService. Nil by default: the timer works exactly as
    /// before when nothing listens. Only start/skip/end fire it —
    /// pause/resume do not change whether focus is running.
    var phaseChangeHandler: ((FocusTimer.Phase) -> Void)?

    /// Called with the same title/body as the system notification
    /// when a phase-change alert fires. Wired by AppState
    /// to the in-app centre, so a banner the user missed still
    /// leaves a history row — and so the alert survives even when
    /// the macOS notification permission is denied (the centre is
    /// the fallback the TimerService comment has always promised:
    /// "If denied, the panel shows the change in-app"). Nil by
    /// default. Only the advance path fires it: skipping ends a
    /// phase without any alert, system or in-app.
    var centreAlertHandler: ((String, String) -> Void)?

    private var core: FocusTimer
    private var tick: Timer?
    private let defaults: UserDefaults
    /// Optional storage for session history. Nil in
    /// tests (and in any construction that does not pass it)
    /// The timer works fully without it, it just keeps no
    /// history rows.
    private let storage: Storage?
    private let snapshotKey = "notchdesk.timer.snapshot"
    private let sessionsDayKey = "notchdesk.timer.sessionsDay"
    private let sessionsCountKey = "notchdesk.timer.sessionsCount"
    private let notificationRequestedKey = "notchdesk.timer.notificationRequested"

    /// `config` must be the Settings durations, passed in
    /// by AppState — restore runs here, and an expired phase
    /// advances using this config (work → break of
    /// shortBreakSeconds). The old wiring constructed the
    /// service with default durations, restored, and only then
    /// applied Settings, so a phase that ended while the app
    /// was closed resumed into a break of the wrong length (or
    /// A break that should already have ended). `defaults` is
    /// injectable so tests use a throwaway suite instead of the
    /// host's real timer state.
    init(config: FocusTimer.Config = FocusTimer.Config(),
         defaults: UserDefaults = .standard, storage: Storage? = nil) {
        self.core = FocusTimer(config: config)
        self.defaults = defaults
        self.storage = storage
        restore()
        loadSessionsToday()
        // No explicit startTicker: restore → sync starts
        // it only when a phase is actually counting.
    }

    /// Applies the durations from Settings. Safe to call while a
    /// phase is running: the running phase keeps its current end time, and
    /// the new durations apply from the next phase. If idle, the displayed
    /// remaining time updates immediately.
    func applyConfig(_ config: FocusTimer.Config) {
        core.config = config
        if phase == .idle { sync() }
        persist()
    }

    /// Convenience for Settings wiring and tests: durations in minutes.
    func applyDurations(workMinutes: Int, shortBreakMinutes: Int, longBreakMinutes: Int) {
        applyConfig(FocusTimer.Config(workSeconds: workMinutes * 60,
                                      shortBreakSeconds: shortBreakMinutes * 60,
                                      longBreakSeconds: longBreakMinutes * 60))
    }

    /// Current durations (what the panel shows — never hard-coded).
    var config: FocusTimer.Config { core.config }

    func startWork() {
        requestNotificationPermissionIfNeeded()
        core.startWork()
        sync()
        persist()
        phaseChangeHandler?(.work)
    }

    /// Stopwatch — counts up, never ends on
    /// its own, never counts as a Pomodoro session. Stopping
    /// it is skip (idle, silent — no centre row, no
    /// focusEnded trigger: a stopwatch was never focus).
    /// Starting it mid-work ends the work session properly
    /// first (recorded + focusEnded) — the panel only offers
    /// it from idle, but a public method must not silently
    /// abandon a running session. a paused work session
    /// is still a work session — the same rule applies when
    /// the phase is.paused with prePausePhase ==.work.
    func startStopwatch() {
        if phase == .work || (phase == .paused && core.prePausePhase == .work) {
            recordCompletedSessions(1)
            recordSession(startedAt: core.phaseStartedAt, endedAt: Date())
            phaseChangeHandler?(.stopwatch) // Non-work → focusEnded
        }
        core.startStopwatch()
        sync()
        persist()
    }

    /// Stops the stopwatch. Only meaningful while it runs.
    func stopStopwatch() {
        guard phase == .stopwatch else { return }
        skip()
    }

    /// Stops the 1-second ticker (app termination / tests). The timer
    /// state itself is persisted, so stopping never loses it.
    func stop() { tick?.invalidate(); tick = nil }

    func pause() { core.pause(); sync(); persist() }

    /// Resumes into the phase that was paused (the old default
    /// `into:.work` turned a paused break into work). There is no
    /// resume(into:): no caller may pass
    /// A phase by accident.
    func resume() {
        core.resume()
        sync(); persist()
    }

    func skip() {
        // A paused work session is still a work session: skipping it
        // ends focus (core.skip from.paused goes to.idle). A
        // paused break is not focus, so prePausePhase decides.
        let wasWork = phase == .work || (phase == .paused && core.prePausePhase == .work)
        // The paused branch must name a break explicitly.
        // The old test (`prePausePhase!=.work &&!= nil`) also
        // matched a paused stopwatch, so skipping one posted a
        // false "Break skipped" centre row for a stopwatch that
        // was never a break. A paused stopwatch is neither work
        // nor break, so its skip stays silent, like an unpaused
        // stopwatch skip.
        let wasBreak = phase == .shortBreak || phase == .longBreak
            || (phase == .paused && (core.prePausePhase == .shortBreak || core.prePausePhase == .longBreak))
        let previousPhase = phase
        // Capture the work start before core.skip moves
        // the phase (startBreak overwrites phaseStartedAt).
        let workStartedAt = core.phaseStartedAt
        core.skip()
        // Skipping out of a running work phase counts the
        // session in Core (completedWorkSessions += 1, work →
        // break) but "Sessions today" never recorded it — only
        // the ticker-advance path did. Record wherever Core
        // counts it. A paused-work Stop goes to idle and Core
        // does not count it as completed, so neither does this.
        if previousPhase == .work {
            recordCompletedSessions(1)
            recordSession(startedAt: workStartedAt, endedAt: Date())
        }
        sync(); persist()
        // Skipping out of a work phase ends focus (trigger): pass
        // the new phase (break or idle), not a hard-coded one — skip
        // from the 4th work session lands on a long break, not a short
        // one, and the handler maps "was work, now not work" to
        // focusEnded.
        if wasWork { phaseChangeHandler?(phase) }
        // A skip left no trace — advance posts a centre
        // row, skip posted nothing, so the centre history
        // silently skipped sessions the user ended early. Post
        // the same kind of row, in the same tone, honestly
        // worded (no "Nice work" for a session that did not
        // finish). Centre only, no system banner: the user
        // just pressed Skip themselves; this is history, not
        // an interruption. Idle skip is a no-op and posts
        // nothing.
        guard previousPhase != .idle else { return }
        if wasWork && (phase == .shortBreak || phase == .longBreak) {
            centreAlertHandler?("Focus skipped — take a break", "Your break starts now.")
        } else if wasWork {
            centreAlertHandler?("Focus skipped", "The session ended early. Start another when you're ready.")
        } else if wasBreak {
            centreAlertHandler?("Break skipped", "Ready for the next focus session?")
        }
    }

    private func startTicker() {
        // Idempotent — sync restarts it after a
        // pause/resume, and a second timer would double-fire.
        // Scheduled explicitly on RunLoop.main — the old
        // scheduledTimer fired on whatever run loop was
        // current when the service was constructed, and the
        // service is constructed from non-isolated AppState
        // init, so a background-thread construction
        // left the ticker on a thread that never runs.
        guard tick == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let rem = core.remaining()
            DispatchQueue.main.async {
                self.remaining = rem
                if self.phase == .stopwatch {
                    self.stopwatchElapsed = self.core.elapsed()
                }
                // Re-check the calendar day on every tick —
                // the count used to stay on yesterday's total
                // after midnight until the next user action.
                self.refreshSessionsDay()
                // Only countdown phases advance. The
                // stopwatch never ends on its own, and a paused
                // Timer is frozen — the ticker stops entirely
                // for idle/paused (see sync), so this is a
                // backstop, not the only guard.
                if rem <= 0, self.phase == .work || self.phase == .shortBreak || self.phase == .longBreak {
                    let previous = self.phase
                    // Capture the work start before
                    // advance moves the phase.
                    let workStartedAt = self.core.phaseStartedAt
                    let next = self.core.advance()
                    // A work phase ending is the focusEnded trigger
                    // (the break/idle that follows is not focus).
                    if previous == .work {
                        self.phaseChangeHandler?(next)
                        self.recordCompletedSessions(1)
                        self.recordSession(startedAt: workStartedAt, endedAt: Date())
                    }
                    self.sync()
                    self.persist()
                    self.notifyPhaseChange(next)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
    }

    /// "Sessions today": completedWorkSessions
    /// in Core is cumulative, not today. Count sessions per
    /// Calendar day here, persisted across restarts, recorded
    /// wherever a work phase ends and Core counts it: ticker
    /// advance, skip, and restore of an expired phase.
    /// `endedAt` is when the work phase ended — a session that
    /// expired while the app was closed belongs to that day,
    /// so it only raises today's count if it ended today.
    func recordCompletedSessions(_ count: Int, endedAt: Date = Date()) {
        guard count > 0 else { return }
        let today = Calendar.current.startOfDay(for: Date())
        guard Calendar.current.isDate(endedAt, inSameDayAs: today) else { return }
        let storedDay = defaults.object(forKey: sessionsDayKey) as? Date
        var total = defaults.integer(forKey: sessionsCountKey)
        if storedDay == nil || !Calendar.current.isDate(storedDay!, inSameDayAs: today) {
            total = 0
        }
        total += count
        defaults.set(today, forKey: sessionsDayKey)
        defaults.set(total, forKey: sessionsCountKey)
        completedSessionsToday = total
    }

    /// Re-reads the stored day/count: after midnight the
    /// displayed count resets to 0 even if the user does
    /// nothing. Called on every ticker tick and from sync.
    /// Writes only on a day change, and only publishes on a
    /// value change, so the 1 Hz call is quiet.
    func refreshSessionsDay(now: Date = Date()) {
        let today = Calendar.current.startOfDay(for: now)
        if let storedDay = defaults.object(forKey: sessionsDayKey) as? Date,
           Calendar.current.isDate(storedDay, inSameDayAs: today) {
            let stored = defaults.integer(forKey: sessionsCountKey)
            if completedSessionsToday != stored { completedSessionsToday = stored }
        } else {
            if completedSessionsToday != 0 { completedSessionsToday = 0 }
            defaults.set(today, forKey: sessionsDayKey)
            defaults.set(0, forKey: sessionsCountKey)
        }
    }

    private func sync() {
        phase = core.phase
        remaining = core.remaining()
        // The stopwatch counts up — keep its display
        // current, including a paused stopwatch (whose elapsed
        // time is parked in remainingWhenPaused).
        if phase == .stopwatch {
            stopwatchElapsed = core.elapsed()
        } else if phase == .paused, core.prePausePhase == .stopwatch {
            stopwatchElapsed = core.remainingWhenPaused ?? 0
        }
        // Sessions today: reset at midnight, never cumulative.
        refreshSessionsDay()
        // The 1 Hz ticker used to run forever, even idle
        // an idle menu-bar app has no business waking every
        // second (App Nap / idle-CPU budget). It runs
        // only while a phase is counting (work, break or
        // stopwatch); idle and paused need no ticks — the
        // remaining time is frozen, and the day rolls over on
        // the next action or on become-active (AppDelegate).
        if phase == .idle || phase == .paused {
            stop()
        } else if tick == nil {
            startTicker()
        }
    }

    /// Notifications are requested at point of use (first timer start),
    /// never at launch (the old code never called
    /// requestAuthorization anywhere, so timer notifications could never
    /// fire). If denied, the panel shows the change in-app.
    private func requestNotificationPermissionIfNeeded() {
        guard !defaults.bool(forKey: notificationRequestedKey) else { return }
        defaults.set(true, forKey: notificationRequestedKey)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyPhaseChange(_ phase: FocusTimer.Phase) {
        // Notifications are requested at point of use (first timer start),
        // never at launch. If denied, the panel shows the change in-app.
        let content = UNMutableNotificationContent()
        switch phase {
        case .shortBreak, .longBreak:
            content.title = "Focus done — take a break"
            content.body = "Nice work. Your break starts now."
        case .idle:
            content.title = "Break over"
            content.body = "Ready for the next focus session?"
        default: return
        }
        // The same alert goes to the in-app centre, with the
        // same words — a missed banner is not a lost alert, and a
        // denied system permission still leaves the history row.
        // The kind toggle in Settings can drop it (the centre's
        // choice, recorded in the service); the UN banner above is
        // unaffected, because the two channels are independent.
        centreAlertHandler?(content.title, content.body)
        // The identifier used to be per-phase, so a later
        // alert replaced an earlier unread one in Notification
        // Centre — a missed break alert vanished when the
        // "Break over" alert arrived. One identifier per alert.
        let request = UNNotificationRequest(identifier: "notchdesk.timer.\(phase.rawValue).\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Session history

    /// writes one completed work session to the
    /// focus_sessions table. Live endings are recorded by the
    /// ticker/skip paths; sessions that expired while the app
    /// was closed are recorded by restore from the
    /// (startedAt, endedAt) pairs Core returns — their
    /// start times are known precisely, so no row is invented.
    private func recordSession(startedAt: Date?, endedAt: Date) {
        // >=, not >: a session skipped within the same clock
        // tick as it started is still a completed session —
        // A > guard would silently drop it on a fast machine.
        guard let storage, let startedAt, endedAt >= startedAt else { return }
        let id = UUID()
        do {
            try storage.execute(
                "INSERT INTO focus_sessions (id, started_at, ended_at, kind, completed) VALUES (?, ?, ?, 'work', 1);",
                params: [.text(id.uuidString), .real(startedAt.timeIntervalSince1970),
                         .real(endedAt.timeIntervalSince1970)])
            sessionsToday.insert(FocusSession(id: id, startedAt: startedAt, endedAt: endedAt), at: 0)
        } catch {
            // Best-effort history: the UserDefaults count is the
            // source of truth, and a failed row must never surface
            // as a timer error or block the phase change.
        }
    }

    /// Today's completed work sessions, newest first.
    /// Filtered by END date: the count counts a session
    /// for the day it ended, so a session that started before
    /// midnight and ended after it belongs to today's history —
    /// filtering by start date dropped exactly that row while
    /// the count still included it.
    func loadSessionsToday(now: Date = Date()) {
        guard let storage else { sessionsToday = []; return }
        let dayStart = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        guard let rows = try? storage.query(
            "SELECT id, started_at, ended_at FROM focus_sessions WHERE ended_at >= ? AND completed = 1 ORDER BY ended_at DESC;",
            params: [.real(dayStart)]) else { sessionsToday = []; return }
        sessionsToday = rows.compactMap { row in
            guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                  let started = row["started_at"]?.asTimeInterval,
                  let ended = row["ended_at"]?.asTimeInterval else { return nil }
            return FocusSession(id: id, startedAt: Date(timeIntervalSince1970: started),
                                endedAt: Date(timeIntervalSince1970: ended))
        }
    }

    /// Every completed work session, newest first, for
    /// the data export. sessionsToday is only today's list;
    /// the export is the whole history. Best-effort: a failed
    /// query returns what is already loaded (today's list)
    /// Rather than failing the whole export.
    func allSessions() -> [FocusSession] {
        guard let storage else { return sessionsToday }
        guard let rows = try? storage.query(
            "SELECT id, started_at, ended_at FROM focus_sessions WHERE completed = 1 ORDER BY ended_at DESC;",
            params: []) else { return sessionsToday }
        return rows.compactMap { row in
            guard let idStr = row["id"]?.asText, let id = UUID(uuidString: idStr),
                  let started = row["started_at"]?.asTimeInterval,
                  let ended = row["ended_at"]?.asTimeInterval else { return nil }
            return FocusSession(id: id, startedAt: Date(timeIntervalSince1970: started),
                                endedAt: Date(timeIntervalSince1970: ended))
        }
    }

    /// Resets the timer for delete-all-my-data: the
    /// phase goes idle, today's session count is cleared, and
    /// the persisted snapshot/count keys are removed, so the
    /// Panel cannot show a session that no longer exists.
    /// The ticker stops with the idle phase; the
    /// in-memory history list is cleared too (the rows are
    /// gone with the erased database).
    func resetForDataErasure() {
        core.reset()
        sync()
        completedSessionsToday = 0
        sessionsToday = []
        defaults.removeObject(forKey: sessionsDayKey)
        defaults.set(0, forKey: sessionsCountKey)
        defaults.removeObject(forKey: snapshotKey)
    }

    func persist() {
        let snap = core.snapshot()
        if let data = try? JSONEncoder().encode(snap) {
            defaults.set(data, forKey: snapshotKey)
        }
    }

    private func restore() {
        guard let data = defaults.data(forKey: snapshotKey),
              let snap = try? JSONDecoder().decode(FocusTimer.Snapshot.self, from: data) else {
            // No snapshot: still load today's stored count, or a
            // corrupt/missing snapshot would zero the display
            // while the stored count says otherwise.
            sync()
            return
        }
        let result = core.restore(snap)
        // Each work phase that ended while the app was
        // closed is recorded twice — once in the day count, once
        // as a history row, with its true start and end. The old
        // code counted all of them against the snapshot's original
        // phaseEndsAt and wrote no row at all, so the panel's
        // count and its history list disagreed after such a
        // restart, and a session straddling midnight was
        // attributed to the wrong day. Persist the advanced state
        // at once, or the next launch would restore the same
        // expired snapshot and record it again.
        for session in result.completedWorkSessions {
            recordCompletedSessions(1, endedAt: session.endedAt)
            recordSession(startedAt: session.startedAt, endedAt: session.endedAt)
        }
        sync()
        if result.changed { persist() }
    }
}
