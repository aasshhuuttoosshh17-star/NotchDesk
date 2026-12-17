import AppKit
import Combine
import EventKit
import Foundation
import UserNotifications

/// Permission matrix. Ask at moment of value with a pre-prompt,
/// never at launch. Every prompt explains in plain language what it does
/// and what it does NOT do. Denied / revoked states degrade gracefully.
/// @unchecked Sendable: `states` is only mutated on the main
/// queue (the notification-settings callback hops there) or
/// from main-thread recheck callers in the UI/AppState.
final class PermissionsService: ObservableObject, @unchecked Sendable {
    enum Permission: String, CaseIterable, Identifiable {
        // Only permissions a built feature uses. Reminders
        // sync and screenshots/OCR are not built in v1, so their
        // cases (and Info.plist usage strings) were removed —
        // the Privacy Centre must never promise them.
        case notifications, calendars, accessibility, automation
        var id: String { rawValue }
        var title: String {
            switch self {
            case .notifications: return "Notifications"
            case .calendars: return "Calendars"
            case .accessibility: return "Accessibility"
            case .automation: return "Automation (Music apps)"
            }
        }
        var plainExplanation: String {
            switch self {
            case .notifications: return "Lets NotchDesk alert you when a focus timer ends. It cannot read your other apps' notifications."
            case .calendars: return "Lets NotchDesk show your upcoming meetings and join them in one click. It never edits your calendar without you asking."
            case .accessibility: return "Lets NotchDesk paste into other apps for you and move windows. Without it, you copy and press ⌘V yourself — everything else still works."
            case .automation: return "Lets NotchDesk control Apple Music and Spotify (play, pause, skip). Without it, only your keyboard media keys work. macOS only reveals this grant when a music command is first sent, so it can say “Not asked” until then — Re-check cannot ask macOS directly."
            }
        }
        /// Deep link into System Settings for this permission.
        var settingsURL: URL {
            switch self {
            case .notifications: return URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!
            case .calendars: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!
            case .accessibility: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
            case .automation: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
            }
        }
    }

    enum State: Equatable {
        case notAsked, granted, denied, unknown
        /// Can create, cannot read. Calendars and Reminders
        /// can both be granted write-only: folding that into
        /// `.granted` told the user "Calendars: granted" while the
        /// Calendar panel in the same window said write-only "can't
        /// show them until you grant Full Access". The two must
        /// agree, so write-only is its own state with its own
        /// words, everywhere it is shown.
        case writeOnly

        /// Plain-language state for the Privacy Centre rows.
        var displayText: String {
            switch self {
            case .notAsked: return "Not asked"
            case .granted: return "Granted"
            case .writeOnly: return "Write-only — can create, can’t read"
            case .denied: return "Denied"
            case .unknown: return "Unknown"
            }
        }
    }
    @Published private(set) var states: [Permission: State] = [:]

    /// Whether an Accessibility-gated action was ever
    /// attempted, or the user was ever sent to System Settings
    /// to grant it. Persisted: a relaunch must not forget that
    /// the user was asked. PasteService sets it (it is the
    /// single funnel for auto-paste attempts) and openSettings
    /// sets it for the Privacy Centre path. Tests pass a
    /// throwaway suite, as elsewhere.
    static let accessibilityRequestedKey = "notchdesk.permissions.accessibilityRequested"
    private let defaults: UserDefaults

    /// Test seam for the Accessibility trust query (same pattern
    /// as WorkspaceService.accessibilityTrusted): production
    /// reads AXIsProcessTrusted; tests stub it so the
    /// notAsked/denied mapping is deterministic on any host.
    var accessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for p in Permission.allCases { states[p] = .notAsked }
    }

    /// Records that an Accessibility-gated action was attempted
    /// : from here on, an ungranted Accessibility reads
    /// "Denied" — before that it reads "Not asked", because no
    /// prompt was ever shown and nothing was ever attempted.
    /// Called by PasteService (the auto-paste funnel) and by
    /// openSettings below; mirrors noteAutomationOutcome.
    func noteAccessibilityAttempted() {
        defaults.set(true, forKey: Self.accessibilityRequestedKey)
    }

    private var accessibilityEverRequested: Bool {
        defaults.bool(forKey: Self.accessibilityRequestedKey)
    }

    /// States used to stay `.notAsked` until the user
    /// pressed "Re-check" — a grant made in System Settings
    /// (or at first launch) read "Not asked" in the Privacy
    /// Centre. Re-read every permission; the Automation case
    /// is a deliberate no-op inside recheck, so a
    /// proven point-of-use grant is never reset.
    func recheckAll() {
        for permission in Permission.allCases { recheck(permission) }
    }

    /// Re-checks a permission in 1–2 s after the user returns from Settings.
    func recheck(_ permission: Permission) {
        switch permission {
        case .accessibility:
            // AXIsProcessTrusted is false both when the
            // user denied it AND when the app never asked — there
            // is no "not determined" query for Accessibility. The
            // old code mapped every untrusted read to.denied, so
            // A fresh install (recheckAll runs on every
            // become-active) showed "Denied" before the user was
            // ever asked. Keep.notAsked until an
            // accessibility-gated action was actually attempted
            // (noteAccessibilityAttempted) — the same rule as the
            // notifications.notDetermined arm and the
            // Automation point-of-use state. A grant always
            // reads granted, requested or not.
            if accessibilityTrusted() {
                states[.accessibility] = .granted
            } else if accessibilityEverRequested {
                states[.accessibility] = .denied
            } else {
                states[.accessibility] = .notAsked
            }
        case .notifications:
            UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
                let status = settings.authorizationStatus
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.states[.notifications] = self.notificationState(status)
                }
            }
        case .calendars:
            states[.calendars] = eventKitState(EKEventStore.authorizationStatus(for: .event))
        case .automation:
            // No sanctioned query API exists in this
            // codebase for the Automation (Apple Events)
            // Grant — determining it means sending an event.
            // (AEDeterminePermissionToAutomateTarget was not
            // adopted: it is unverified Carbon bridging here,
            // answers per-target only, and reports
            // procNotFound when the player is not running, so
            // the state would flap with the player's life.)
            // The state is therefore determined at point of
            // use: MediaService reports the first real
            // command/query outcome via
            // noteAutomationOutcome(granted:), wired in
            // AppState. Re-check deliberately leaves the
            // point-of-use state untouched — it must neither
            // reset a proven grant to "Not asked" nor invent
            // A denial. The Privacy Centre copy says this.
            break
        }
    }

    /// Point-of-use Automation determination, reported
    /// by MediaService: true when an Apple Event reached
    /// Music/Spotify, false when macOS refused it (-1743).
    /// After this, the Privacy Centre shows the real state
    /// instead of "Not asked" forever. A later refusal (the
    /// user revoked it in System Settings) flips it back to
    /// denied on the next music command, and vice versa.
    func noteAutomationOutcome(granted: Bool) {
        states[.automation] = granted ? .granted : .denied
    }

    /// Maps a UN authorization status to the Privacy Centre state.
    /// Pure, so the mapping is testable without the real notification
    /// Centre. the old code was a ternary
    /// (`authorized?.granted:.denied`) with no `.notDetermined`
    /// Arm, so a Re-check before the user was ever asked reported a
    /// false "Denied". Provisional and ephemeral grants deliver
    /// notifications (provisional quietly, in the centre), so they
    /// count as granted — the only state in which nothing is
    /// delivered is denied.
    func notificationState(_ status: UNAuthorizationStatus) -> State {
        switch status {
        case .notDetermined: return .notAsked
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied: return .denied
        @unknown default: return .unknown
        }
    }

    private func eventKitState(_ status: EKAuthorizationStatus) -> State {
        switch status {
        case .fullAccess: return .granted
        case .notDetermined: return .notAsked
        case .denied, .restricted: return .denied
        // Write-only is its own state, not "granted" — it
        // can create events/reminders but cannot read them, and
        // the Calendar panel says exactly that.
        case .writeOnly: return .writeOnly
        @unknown default: return .unknown
        }
    }

    func openSettings(for permission: Permission) {
        // Sending the user to System Settings to grant a
        // permission IS asking for it — from then on, an
        // ungranted Accessibility reads "Denied", not "Not asked".
        if permission == .accessibility { noteAccessibilityAttempted() }
        NSWorkspace.shared.open(permission.settingsURL)
    }

    var accessibilityGranted: Bool { states[.accessibility] == .granted }
}
