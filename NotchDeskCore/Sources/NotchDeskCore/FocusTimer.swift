import Foundation

/// Focus timer state machine. Pure, restart-safe:
/// The service persists `snapshot` and restores it on launch, so a timer
/// survives a restart by recomputing from wall-clock time.
public struct FocusTimer: Sendable {

    public enum Phase: String, Sendable, Codable {
        case idle, work, shortBreak, longBreak, paused
        /// Stopwatch counts up with no end —
        /// it never auto-advances and is never a Pomodoro session.
        case stopwatch
    }

    public struct Config: Sendable, Codable {
        public var workSeconds: Int = 25 * 60
        public var shortBreakSeconds: Int = 5 * 60
        public var longBreakSeconds: Int = 15 * 60
        public var sessionsBeforeLongBreak: Int = 4
        public init(workSeconds: Int = 1500, shortBreakSeconds: Int = 300,
                    longBreakSeconds: Int = 900, sessionsBeforeLongBreak: Int = 4) {
            self.workSeconds = workSeconds; self.shortBreakSeconds = shortBreakSeconds
            self.longBreakSeconds = longBreakSeconds; self.sessionsBeforeLongBreak = sessionsBeforeLongBreak
        }
    }

    public struct Snapshot: Sendable, Codable {
        public var phase: Phase
        public var phaseEndsAt: Date?
        public var remainingWhenPaused: TimeInterval?
        /// The phase that was running when pause was called. Without this,
        /// resume cannot know whether a paused break was a break or work
        /// . Defaults
        /// to nil so snapshots written before this field existed still
        /// decode (they resume into work, as before).
        public var prePausePhase: Phase? = nil
        public var completedWorkSessions: Int
        public var startedAt: Date?

        public init(phase: Phase, phaseEndsAt: Date?,
                    remainingWhenPaused: TimeInterval?,
                    prePausePhase: Phase? = nil,
                    completedWorkSessions: Int, startedAt: Date?) {
            self.phase = phase
            self.phaseEndsAt = phaseEndsAt
            self.remainingWhenPaused = remainingWhenPaused
            self.prePausePhase = prePausePhase
            self.completedWorkSessions = completedWorkSessions
            self.startedAt = startedAt
        }
    }

    public var config: Config
    public private(set) var phase: Phase = .idle
    public private(set) var phaseEndsAt: Date?
    public private(set) var remainingWhenPaused: TimeInterval?
    /// Phase running when pause was called; nil when not paused.
    public private(set) var prePausePhase: Phase?
    public private(set) var completedWorkSessions = 0
    /// When the current phase started — the stopwatch
    /// counts up from it, and the service records work
    /// sessions (focus_sessions) with it.
    public private(set) var phaseStartedAt: Date?

    public init(config: Config = Config()) { self.config = config }

    public var currentPhaseDuration: TimeInterval {
        switch phase {
        case .work: return TimeInterval(config.workSeconds)
        case .shortBreak: return TimeInterval(config.shortBreakSeconds)
        case .longBreak: return TimeInterval(config.longBreakSeconds)
        default: return 0
        }
    }

    public func remaining(now: Date = Date()) -> TimeInterval {
        switch phase {
        case .idle: return 0
        case .paused: return remainingWhenPaused ?? 0
        case .stopwatch: return 0 // Counts up — see elapsed(now:)
        default:
            guard let end = phaseEndsAt else { return currentPhaseDuration }
            return max(0, end.timeIntervalSince(now))
        }
    }

    /// Elapsed time in stopwatch mode (0 otherwise).
    public func elapsed(now: Date = Date()) -> TimeInterval {
        guard phase == .stopwatch, let start = phaseStartedAt else { return 0 }
        return max(0, now.timeIntervalSince(start))
    }

    public mutating func startWork(now: Date = Date()) {
        phase = .work
        phaseEndsAt = now.addingTimeInterval(TimeInterval(config.workSeconds))
        phaseStartedAt = now
        remainingWhenPaused = nil
        prePausePhase = nil
    }

    /// Stopwatch — counts up from now, never ends on
    /// its own. Stopping it (skip/stop) goes to idle and is
    /// not a Pomodoro session.
    public mutating func startStopwatch(now: Date = Date()) {
        phase = .stopwatch
        phaseEndsAt = nil
        phaseStartedAt = now
        remainingWhenPaused = nil
        prePausePhase = nil
    }

    public mutating func pause(now: Date = Date()) {
        guard phase == .work || phase == .shortBreak || phase == .longBreak || phase == .stopwatch else { return }
        prePausePhase = phase
        // A paused stopwatch keeps its elapsed time, not a
        // remaining time — resume restarts the clock from
        // now minus that elapsed value.
        remainingWhenPaused = phase == .stopwatch ? elapsed(now: now) : remaining(now: now)
        phase = .paused
        phaseEndsAt = nil
    }

    /// Resumes into the phase that was paused (work, shortBreak or
    /// longBreak), with the remaining time it had when paused. Pausing a
    /// break and resuming must NOT restart work.
    /// There is deliberately NO resume(into:) (FIX_PLAN
    /// item 4): an explicit-phase resume is the trap that turned a
    /// paused break into work — the only correct phase is the one
    /// pause recorded in prePausePhase, and no caller may override it.
    public mutating func resume(now: Date = Date()) {
        guard phase == .paused else { return }
        guard let remaining = remainingWhenPaused else {
            // Paused with no recorded remaining time (a
            // snapshot restored without one — pause always
            // sets both, so this means the persisted state was
            // corrupt or hand-edited). The old guard returned
            // silently and the panel stuck on "Paused" with a
            // resume button that did nothing. Restart the
            // pre-pause phase at its full configured duration
            // instead of guessing a remaining time that was
            // never recorded; the panel shows the restarted
            // phase, so the inconsistency is visible.
            let target = prePausePhase ?? .work
            remainingWhenPaused = nil
            prePausePhase = nil
            switch target {
            case .work: startWork(now: now)
            case .shortBreak:
                phase = .shortBreak
                phaseEndsAt = now.addingTimeInterval(TimeInterval(config.shortBreakSeconds))
                phaseStartedAt = now
            case .longBreak:
                phase = .longBreak
                phaseEndsAt = now.addingTimeInterval(TimeInterval(config.longBreakSeconds))
                phaseStartedAt = now
            case .stopwatch: startStopwatch(now: now)
            case .paused, .idle:
                phase = .idle; phaseEndsAt = nil; phaseStartedAt = nil
            }
            return
        }
        phase = prePausePhase ?? .work
        if phase == .stopwatch {
            // Restart the clock so the elapsed time continues
            // from where it paused.
            phaseStartedAt = now.addingTimeInterval(-remaining)
            phaseEndsAt = nil
        } else {
            phaseEndsAt = now.addingTimeInterval(remaining)
        }
        remainingWhenPaused = nil
        prePausePhase = nil
    }

    /// Resets the timer to a fresh install: idle, no
    /// sessions counted, no end time. Used only by
    /// delete-all-my-data — a running focus session is user
    /// data, and wiping data while the timer keeps counting
    /// down would leave the panel showing a session that no
    /// longer exists anywhere.
    public mutating func reset() {
        phase = .idle
        phaseEndsAt = nil
        phaseStartedAt = nil
        remainingWhenPaused = nil
        prePausePhase = nil
        completedWorkSessions = 0
    }

    public mutating func skip(now: Date = Date()) {
        switch phase {
        case .work:
            completedWorkSessions += 1
            startBreak(now: now)
        case .shortBreak, .longBreak, .paused, .stopwatch:
            phase = .idle; phaseEndsAt = nil; phaseStartedAt = nil; remainingWhenPaused = nil; prePausePhase = nil
        case .idle: break
        }
    }

    /// Call when `remaining(now:) == 0` while running. Returns the next phase.
    public mutating func advance(now: Date = Date()) -> Phase {
        switch phase {
        case .work:
            completedWorkSessions += 1
            startBreak(now: now)
        case .shortBreak, .longBreak:
            phase = .idle; phaseEndsAt = nil; phaseStartedAt = nil
        default: break
        }
        return phase
    }

    private mutating func startBreak(now: Date) {
        if completedWorkSessions % max(config.sessionsBeforeLongBreak, 1) == 0 {
            phase = .longBreak
            phaseEndsAt = now.addingTimeInterval(TimeInterval(config.longBreakSeconds))
        } else {
            phase = .shortBreak
            phaseEndsAt = now.addingTimeInterval(TimeInterval(config.shortBreakSeconds))
        }
        phaseStartedAt = now
        remainingWhenPaused = nil
    }

    public func snapshot() -> Snapshot {
        Snapshot(phase: phase, phaseEndsAt: phaseEndsAt,
                 remainingWhenPaused: remainingWhenPaused,
                 prePausePhase: prePausePhase,
                 completedWorkSessions: completedWorkSessions, startedAt: phaseStartedAt)
    }

    /// Restores a snapshot after restart. If phases already ended while the
    /// app was closed, it advances repeatedly (work -> break -> idle, …)
    /// Until the restored phase is still running or the timer is idle, so a
    /// long-closed app never restores into a phase whose end is in the past
    /// . At most 100 advances; a timer can only cycle work/break.
    /// The result carries every work phase that ended while
    /// closed, with its true start and end. The service needs the
    /// pair, not just a count: a session that expired while closed
    /// used to be counted against the snapshot's original
    /// `phaseEndsAt` with no history row at all, so the panel's
    /// count and its history list disagreed — and a session whose
    /// start and end straddle midnight was attributed to the
    /// wrong day. A work phase restored from a pre- snapshot
    /// has no `startedAt`; its start is reported as its end (a
    /// zero-length row), so count and history still agree rather
    /// than the session vanishing from one of them.
    public mutating func restore(_ snap: Snapshot, now: Date = Date()) -> RestoreResult {
        phase = snap.phase; phaseEndsAt = snap.phaseEndsAt
        remainingWhenPaused = snap.remainingWhenPaused
        prePausePhase = snap.prePausePhase
        completedWorkSessions = snap.completedWorkSessions
        // The stopwatch's start time is the only thing
        // that survives a restart for it — a pre- snapshot
        // has nil, so the clock restarts from now rather than
        // showing a wrong elapsed time.
        phaseStartedAt = snap.startedAt ?? (phase == .stopwatch ? now : nil)
        var changed = false
        var completed: [CompletedWorkSession] = []
        var guardCount = 0
        while (phase == .work || phase == .shortBreak || phase == .longBreak),
              let end = phaseEndsAt, end <= now, guardCount < 100 {
            // Capture BEFORE advance: advance replaces
            // phaseStartedAt with the break's start.
            if phase == .work {
                completed.append(CompletedWorkSession(startedAt: phaseStartedAt ?? end, endedAt: end))
            }
            _ = advance(now: end)
            changed = true
            guardCount += 1
        }
        return RestoreResult(changed: changed, completedWorkSessions: completed)
    }

    /// One work phase that ended while the app was closed.
    public struct CompletedWorkSession: Sendable, Equatable {
        public var startedAt: Date
        public var endedAt: Date
        public init(startedAt: Date, endedAt: Date) {
            self.startedAt = startedAt; self.endedAt = endedAt
        }
    }

    /// What `restore` found: whether a phase advanced, and
    /// every work phase that ended while the app was closed.
    public struct RestoreResult: Sendable {
        public var changed: Bool
        public var completedWorkSessions: [CompletedWorkSession]
        public init(changed: Bool, completedWorkSessions: [CompletedWorkSession]) {
            self.changed = changed; self.completedWorkSessions = completedWorkSessions
        }
    }
}
