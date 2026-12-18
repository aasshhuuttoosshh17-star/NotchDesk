import Combine
import Foundation
import NotchDeskCore
#if canImport(Sparkle)
import Sparkle
#endif

/// Updates: Sparkle for the direct build.
/// Two halves, deliberately separate:
/// 1. The *decision* — this file fetches the appcast itself
/// (URLSession) and decides with Core `Appcast`, so the app
/// always knows, in its own words, whether an update exists,
/// what version it is, and whether it can be installed. The
/// feed fetch is cheap and cached; it runs at launch (delayed,
/// background — never blocking launch) and on "Check for
/// updates". A failed background check never pops an error:
/// The Settings section shows "last check failed" instead.
/// 2. The *install* — Sparkle, and only Sparkle, downloads,
/// verifies the EdDSA signature, installs and relaunches.
/// Sparkle's standard window is the install UI (release notes
/// + Install button). This file never downloads or installs
/// anything itself, so there is no second, unverified path
/// into the app.
/// When updates are not configured (no real feed URL, no EdDSA
/// public key — the launch state), the service reports
/// `.notConfigured` honestly and Sparkle is never started, so an
/// unconfigured build can never offer, download or install
/// anything. Nothing here touches local data: an update
/// replaces the.app bundle,
/// and user data lives in Application Support / UserDefaults,
/// which Sparkle does not touch. A declined update is two
/// different things: the service's "Not now" just returns
/// the service to idle (the next service check re-offers it);
/// sparkle's own "Skip This Version" is only re-found by a manual
/// check — the service does not override Sparkle's skip.
/// Threading: NOT @MainActor-isolated, like every other service
/// (AppState.init constructs it). Every @Published
/// mutation goes through `publish(_:)`, which hops to the main
/// thread (async, never sync, so a future background
/// producer cannot deadlock it).
enum UpdateConfig {
    /// The placeholder feed URL shipped in Info.plist. It is a
    /// marker, not a feed: replace it with the real
    /// appcast URL before shipping a release. A build still
    /// pointing at it is "not configured", never "checking a
    /// feed that does not exist".
    static let placeholderFeedURL = "https://updates.notchdesk.app/appcast.xml"

    /// The feed URL from Info.plist (`SUFeedURL`), if any.
    static var feedURL: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: raw) else { return nil }
        return url
    }
    /// The EdDSA public key from Info.plist (`SUPublicEDKey`),
    /// generated with Sparkle's `generate_keys` at launch.
    /// Absent until a key is generated — never a default key.
    static var publicEdKey: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// True only when the feed URL is real (not the placeholder)
    /// and an EdDSA public key is present. Sparkle refuses to
    /// install unsigned updates, so checking without a key would
    /// only ever produce a dead end.
    static var isConfigured: Bool {
        UpdateConfiguration.isConfigured(feedURL: feedURL,
                                         publicEdKey: publicEdKey)
    }

    /// The running version, for the decision and the Settings
    /// "current version" line. Falls back to the 1.0 the project
    /// ships as, never a crash on a missing key.
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
    static var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
    // No systemVersion here: the sentence form
    // ("Version 26.0 (Build …)") is for display only. The
    // decision needs the dotted number, which lives in
    // updateConfiguration.dottedSystemVersion.
}

/// Everything the service needs from the bundle, as a value so
/// tests can inject a configured feed without touching Info.plist
/// (the test host has no feed URL and no key, so the live config
/// is always "not configured" there — the tripwire test pins
/// that). `systemVersion` is the dotted version ("26.0"), not
/// the `operatingSystemVersionString` sentence — the service
/// parses it with Core `Appcast.Version`.
struct UpdateConfiguration: Equatable, Sendable {
    var feedURL: URL?
    var publicEdKey: String?
    var appVersion: String
    var appBuild: String
    var systemVersion: String

    static var live: UpdateConfiguration {
        UpdateConfiguration(
            feedURL: UpdateConfig.feedURL,
            publicEdKey: UpdateConfig.publicEdKey,
            appVersion: UpdateConfig.appVersion,
            appBuild: UpdateConfig.appBuild,
            systemVersion: UpdateConfiguration.dottedSystemVersion)
    }

    /// "Version 26.0 (Build 25A362)" → "26.0". The sentence
    /// form is for display; the decision needs the number.
    static var dottedSystemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    var isConfigured: Bool {
        Self.isConfigured(feedURL: feedURL, publicEdKey: publicEdKey)
    }

    /// Configured means all of: a real feed URL (not the
    /// placeholder), served over https with a host (a plain-http
    /// or hostless feed is a misconfiguration, and Sparkle
    /// would be fetching update metadata in the clear), and a
    /// plausible EdDSA public key — base64 decoding to the
    /// 32 bytes of an Ed25519 public key, which is what
    /// Sparkle's generate_keys emits. A stray non-empty string
    /// in Info.plist used to count as configured and only fail
    /// later, inside Sparkle, with no honest state to show.
    static func isConfigured(feedURL: URL?, publicEdKey: String?) -> Bool {
        guard let feedURL, let publicEdKey else { return false }
        guard feedURL.absoluteString != UpdateConfig.placeholderFeedURL,
              feedURL.scheme?.lowercased() == "https",
              let host = feedURL.host, !host.isEmpty else { return false }
        let key = publicEdKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded = Data(base64Encoded: key),
              decoded.count == 32 else { return false }
        return true
    }
}

/// One available update, in the shape the UI needs: the real
/// version and build, whether it is a delta, and the release
/// Notes link in the user's language. Both decision paths —
/// the service's own Core pre-check and Sparkle's own callback —
/// produce this same shape, so Settings shows one state either
/// way. It deliberately has no download URL and no signature:
/// This file never downloads or verifies anything; Sparkle
/// owns that, and inventing a signature here would be a lie
/// (an Appcast.Item built from Sparkle's callback would have
/// `edSignature == nil` while Sparkle had already verified it).
struct AvailableUpdate: Equatable, Sendable {
    var version: Appcast.Version
    var build: String
    var isDelta: Bool
    var releaseNotesURL: URL?

    /// Release-notes links come from the feed (or Sparkle's
    /// parse of it), i.e. from the network: only https with a
    /// host may reach the Settings "What's new" link. An
    /// http, file or custom-scheme link in a compromised or
    /// broken feed must never become a clickable URL in the
    /// app. Filtered here, at construction, so every path
    /// that builds an AvailableUpdate is covered.
    static func httpsOnly(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    init(item: Appcast.Item, preferredLanguages: [String]) {
        self.version = item.version
        self.build = item.build
        self.isDelta = item.isDelta
        self.releaseNotesURL = Self.httpsOnly(
            item.releaseNotesLink(preferredLanguages: preferredLanguages))
    }

    init(version: Appcast.Version, build: String, isDelta: Bool = false, releaseNotesURL: URL? = nil) {
        self.version = version
        self.build = build
        self.isDelta = isDelta
        self.releaseNotesURL = Self.httpsOnly(releaseNotesURL)
    }
}

/// What the Settings section (and any future badge) shows.
enum UpdateState: Equatable {
    /// Updates are not set up yet (no real feed URL / no key).
    /// Not an error: the user did nothing wrong.
    case notConfigured
    /// Nothing known yet (launch, before the first check).
    case idle
    case checking
    /// The feed answered and there is no newer signed version
    /// for this Mac.
    case upToDate(lastCheck: Date)
    /// A newer signed version exists, but it needs a newer macOS
    /// than this Mac runs. Not "up to date" in the plain
    /// sense — the copy says which version and which macOS it
    /// needs — and not a failure: the user did nothing wrong and
    /// there is nothing to install.
    case newerVersionNeedsNewerMac(version: Appcast.Version, minimumSystemVersion: Appcast.Version, lastCheck: Date)
    /// A newer signed version exists for this Mac.
    case updateAvailable(available: AvailableUpdate, lastCheck: Date)
    /// A check failed. The message is shown in Settings as-is;
    /// A background failure never interrupts the user.
    case failed(String)
}

/// The Sparkle side of updates, behind a protocol so tests can
/// inject a fake in tests. The backend owns
/// the download/install UI; the service owns the decision and
/// the state. A nil backend means "Sparkle is not linked" — the
/// service still reports its own decision honestly, and Install
/// explains that updates are not available in this build.
protocol UpdateBackend: AnyObject, Sendable {
    var delegate: UpdateBackendDelegate? { get set }
    /// Whether Sparkle runs its own automatic (daily) checks.
    /// Driven by the Settings toggle.
    var automaticallyChecksForUpdates: Bool { get set }
    /// Start Sparkle's own automatic checking (background).
    func startAutomaticChecks()
    /// Show Sparkle's update window (manual check).
    func checkForUpdates()
    /// Sparkle's background check (no window unless an update
    /// is found).
    func checkForUpdatesInBackground()
}

/// What the backend reports back. The service translates these
/// into `UpdateState`; it never trusts a backend "update found"
/// Without the version strings to show for it.
protocol UpdateBackendDelegate: AnyObject, Sendable {
    func backendDidFindUpdate(version: String, build: String, releaseNotesURL: URL?)
    func backendDidNotFindUpdate()
    func backendDidFail(_ message: String)
    /// The backend check ended because the user cancelled
    /// (Sparkle's install window dismissed). Terminal, like
    /// the others: the service must clear its manual-check
    /// flag here too, or the next automatic failure would be
    /// misread as the answer to a manual check.
    func backendDidCancel()
}

extension UpdateBackendDelegate {
    func backendDidCancel() {}
}

/// The feed fetch, behind a protocol so tests can inject canned
/// feeds. Production
/// is a plain URLSession GET; the feed is small and cacheable.
protocol UpdateFeedFetcher: Sendable {
    func fetchFeed(from url: URL) async throws -> Data
}
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).

final class URLSessionFeedFetcher: UpdateFeedFetcher, @unchecked Sendable {
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    /// An appcast is a few KB of XML. Anything past this cap is
    /// a broken or hostile feed, not an update list — refuse it
    /// instead of buffering and parsing unbounded data.
    static let maximumFeedBytes = 2 * 1024 * 1024

    func fetchFeed(from url: URL) async throws -> Data {
        // https only, at both ends: the configured feed URL
        // is already required to be https, and the FINAL URL
        // after any redirects is checked too, so a redirect
        // downgrade to plain http (or off to a hostless URL)
        // is rejected instead of parsing update metadata
        // fetched in the clear.
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            throw URLError(.unsupportedURL)
        }
        var request = URLRequest(url: url)
        // A hung feed must not leave Settings on "Checking…"
        // forever; 15s is generous for a small XML file.
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let finalURL = http.url,
              finalURL.scheme?.lowercased() == "https",
              let finalHost = finalURL.host, !finalHost.isEmpty else {
            throw URLError(.unsupportedURL)
        }
        if http.expectedContentLength > Int64(Self.maximumFeedBytes)
            || data.count > Self.maximumFeedBytes {
            throw URLError(.dataLengthExceedsMaximum)
        }
        return data
    }
}

#if canImport(Sparkle)
/// The real backend: Sparkle 2's standard updater controller.
/// @MainActor — Sparkle's own types are MainActor-isolated
/// (SPUStandardUpdaterController, SPUUpdater and SPUUpdaterDelegate
/// are all NS_SWIFT_UI_ACTOR / @MainActor in Sparkle 2), so this
/// backend has no choice. A non-isolated class conforming to
/// SPUUpdaterDelegate and calling the controller's initialiser is
/// a Swift 6 compile error. The service
/// itself stays non-@MainActor (AppState.init constructs it) and
/// creates this backend only from a @MainActor context — see
/// updateService.attachSparkleBackendIfNeeded. The delegate
/// bridge back to the service is UpdateBackendDelegate, whose
/// methods are non-isolated, so the @MainActor callbacks can call
/// them. NOT proven until CI compiles the app target on Xcode 26
/// with Sparkle resolved.
/// Kept thin on purpose — the controller owns the feed URL, the
/// daily schedule, the download, the signature verification, the
/// install and the relaunch. This file only translates its three
/// delegate callbacks into the service's state, and forwards the
/// Settings toggle. The controller is created only when updates
/// are configured (see UpdateService); an unconfigured build
/// never constructs it, so Sparkle never reads the placeholder
/// feed URL or runs a check on its own.
@MainActor final class SparkleUpdateBackend: NSObject, UpdateBackend, SPUUpdaterDelegate {
    // UpdateBackend is non-isolated (the service is not
    // @MainActor), so the conformance members are nonisolated
    // and hop to the main actor inside. The delegate is only
    // ever set once, at attach time, and read in Sparkle's own
    // main-actor callbacks.
    nonisolated(unsafe) weak var delegate: UpdateBackendDelegate?
    private var controller: SPUStandardUpdaterController!
    /// Mirror of the toggle for the nonisolated getter; the
    /// service only ever sets it, the getter exists for the
    /// protocol.
    nonisolated(unsafe) private var autoCheckMirror = false

    nonisolated var automaticallyChecksForUpdates: Bool {
        get { autoCheckMirror }
        set {
            autoCheckMirror = newValue
            Task { @MainActor [weak self] in
                self?.controller.updater.automaticallyChecksForUpdates = newValue
            }
        }
    }

    override init() {
        // NO feedURL assignment here. Setting
        // controller.updater.feedURL writes the URL into
        // UserDefaults (Sparkle's setFeedURL: persists it under
        // SUFeedURLKey), where it overrides Info.plist forever
        // and logs a deprecation warning on every launch — and a
        // later feed-domain move would then silently not take
        // effect for existing installs. The feed URL comes from
        // info.plist SUFeedURL, which Sparkle reads on its own;
        // the feed URL must never be written to UserDefaults.
        // StartingUpdater: false, then startUpdater once the
        // controller exists with its delegate wired: starting the
        // updater first would leave a window where a check could
        // complete with no delegate to hear it. SPUUpdater has no
        // settable delegate — it is passed to the controller's
        // initialiser, which is why the controller is created
        // after super.init (self must exist to be the delegate).
        super.init()
        self.controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        controller.startUpdater()
    }

    nonisolated func startAutomaticChecks() {
        // The controller already schedules Sparkle's daily check
        // when automaticallyChecksForUpdates is true; this call
        // exists so the service has one explicit "start" site.
        // No manual check here: an automatic check must never
        // show a window on launch.
        Task { @MainActor [weak self] in
            self?.controller.updater.checkForUpdatesInBackground()
        }
    }

    nonisolated func checkForUpdates() {
        Task { @MainActor [weak self] in
            self?.controller.updater.checkForUpdates()
        }
    }

    nonisolated func checkForUpdatesInBackground() {
        Task { @MainActor [weak self] in
            self?.controller.updater.checkForUpdatesInBackground()
        }
    }

    // MARK: SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        delegate?.backendDidFindUpdate(
            version: item.displayVersionString,
            build: item.versionString,
            releaseNotesURL: item.releaseNotesURL)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        delegate?.backendDidNotFindUpdate()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        // Sparkle aborts with an error after EVERY driver
        // completion — including the benign ones. A no-update
        // check ends with SUNoUpdateError ("You're up to date!")
        // Right after updaterDidNotFindUpdate, and a cancelled
        // install ends with SUInstallationCanceledError. Both used
        // to reach backendDidFail, so Settings showed "You're up
        // to date" AND "Last check failed: You're up to date!" at
        // once — on every daily automatic check that found
        // nothing, and on every cancelled install. Map the
        // no-update abort to a second not-found callback
        // (idempotent in the service) and drop the cancel
        // silently; only real failures are forwarded. Compared
        // by raw code (SUNoUpdateError = 1001,
        // SUInstallationCanceledError = 4007 in Sparkle's
        // SUErrors.h): the Swift SUError case names differ from
        // the C names and are not worth guessing at.
        let nsError = error as NSError
        if nsError.domain == SUSparkleErrorDomain {
            switch nsError.code {
            case 1001: // SUNoUpdateError
                delegate?.backendDidNotFindUpdate()
                return
            case 4007: // SUInstallationCanceledError
                // Still terminal: the service's manual-check
                // flag must clear, or a later automatic failure
                // would be shown as if the user had asked.
                delegate?.backendDidCancel()
                return
            default:
                break
            }
        }
        delegate?.backendDidFail(error.localizedDescription)
    }
}
#endif

/// The update service. Plain class, not @MainActor —
/// AppState.init constructs it, and every @Published
/// mutation hops to the main thread through `publish(_:)`.
/// The Sparkle backend is the exception — it IS @MainActor,
/// because Sparkle's own types are, and it is created only from a
/// @MainActor context (attachSparkleBackendIfNeeded), never in
/// this init. The service talks to it through the non-isolated
/// updateBackend protocol, and the backend reports back through
/// updateBackendDelegate, whose methods are non-isolated.
/// What it does, in order: (1) at launch, if configured and
/// automatic checks are on, it pre-checks the feed in the
/// background after a delay — never on the launch path, never
/// blocking; (2) on demand ("Check for Updates") it fetches the
/// feed, parses it with Core `Appcast`, and publishes the
/// decision; (3) on "Install", it asks the backend to show
/// sparkle's update window, which is the only installer.
/// What it never does: download or install anything itself,
/// or touch any local data. An update replaces the.app
/// bundle; user data lives in UserDefaults and Application
/// Support files, which Sparkle does not touch — so an
/// update can never lose data.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class UpdateService: ObservableObject, @unchecked Sendable {
    @Published private(set) var state: UpdateState = .idle
    /// The last check that completed (success or failure), for
    /// the Settings "last checked" line. Persisted in Settings
    /// so it survives restarts; nil = never checked.
    @Published private(set) var lastCheckAt: Date? { didSet { settings.updateLastCheckAt = lastCheckAt } }
    /// The last background-check failure, if any. Shown in
    /// Settings as "last check failed: …" — the failure is never
    /// silent, and never a pop-up either.
    @Published private(set) var lastCheckError: String?

    /// The running version, for the Settings line. Read from the
    /// injected config, so tests see their fake version.
    var appVersionDisplay: String {
        "\(config.appVersion) (build \(config.appBuild))"
    }

    private let settings: SettingsStore
    private let config: UpdateConfiguration
    private let fetcher: UpdateFeedFetcher
    private var backend: UpdateBackend?
    /// A real (Sparkle) backend is owed but not yet created.
    /// The backend is @MainActor and can only be created on the
    /// main actor, so init — which runs non-isolated from
    /// AppState.init — records the debt here instead of creating
    /// it. attachSparkleBackendIfNeeded pays it, on the first
    /// startAutomaticChecks / applyAutomaticChecksSetting /
    /// install call, all of which run after launch.
    private var pendingRealBackend = false
    private var backgroundCheckTask: Task<Void, Never>?
    /// Whether the backend check currently in flight was started
    /// by the user (Install Update) rather than by Sparkle's own
    /// daily schedule. Sparkle's delegate cannot tell the two
    /// apart, so this flag decides whether a backend failure is
    /// shown (the user is waiting for an answer) or only
    /// recorded (a background check failed — same rule as the
    /// service's own background pre-check). It is consumed
    /// (reset) by whichever callback answers the check, so a
    /// later automatic check is never misread as manual.
    private var backendCheckWasManual = false
    /// Generation of the newest check/event. Every feed check
    /// claims a generation when it starts; only the newest may
    /// publish. Without this, a slow first check (or a
    /// background check overtaken by the user's manual one, a
    /// dismiss, a reset, or a Sparkle callback) could land
    /// last and overwrite the fresher answer with a stale one.
    /// Guarded by `generationLock`: checks start and finish on
    /// background tasks while backend callbacks arrive on the
    /// main actor.
    private var checkGeneration = 0
    private let generationLock = NSLock()

    private func nextGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        checkGeneration += 1
        return checkGeneration
    }

    private func isCurrentGeneration(_ generation: Int) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == checkGeneration
    }

    /// `backend` / `fetcher` / `config` are injectable so tests
    /// can drive the state machine without Sparkle, a network,
    /// or Info.plist. Production passes nil and gets the real
    /// ones — but only when configured: an unconfigured build
    /// gets no backend at all, so no Sparkle controller exists
    /// to run a check on its own.
    init(settings: SettingsStore,
         config: UpdateConfiguration = .live,
         backend: UpdateBackend? = nil,
         fetcher: UpdateFeedFetcher? = nil) {
        self.settings = settings
        self.config = config
        self.fetcher = fetcher ?? URLSessionFeedFetcher()
        self.lastCheckAt = settings.updateLastCheckAt
        if config.isConfigured {
            if let backend {
                self.backend = backend
            } else {
                // The real backend is @MainActor and can only
                // be created on the main actor — never here, in a
                // non-isolated init called from AppState.init (the
                // trap: making the backend non-isolated just
                // to fit this init is exactly what broke the
                // build). Record the debt; attachSparkleBackend-
                // ifNeeded pays it on the first
                // startAutomaticChecks / applyAutomaticChecksSetting
                // / install call, all of which run after launch.
                // Until then the service's own feed check still
                // works — it never needed the backend.
                self.pendingRealBackend = config.feedURL != nil
            }
            self.backend?.delegate = self
            self.backend?.automaticallyChecksForUpdates = settings.updateCheckAutomatically
            self.state = .idle
        } else {
            self.state = .notConfigured
        }
    }

    /// Whether updates are set up at all (real feed + key).
    var isConfigured: Bool { config.isConfigured }

    /// Create the real Sparkle backend — on the MainActor
    /// only. Sparkle's controller, updater and delegate protocol
    /// are all MainActor-isolated, so `SparkleUpdateBackend` is
    /// @MainActor and its initialiser can only run here. Called
    /// from startAutomaticChecks / applyAutomaticChecksSetting /
    /// installAvailableUpdate, all of which run after launch, so
    /// the backend is always attached before it is ever used —
    /// and a build without Sparkle linked (canImport false) never
    /// attaches anything. Idempotent: a second call is a no-op.
    /// Do NOT "fix" this with MainActor.assumeIsolated in
    /// updateService.init — that is unsafe if the init ever runs
    /// off the main thread. NOT proven until CI compiles the app
    /// target on Xcode 26 with Sparkle resolved.
    @MainActor func attachSparkleBackendIfNeeded() {
        guard backend == nil, pendingRealBackend, config.feedURL != nil else { return }
        // Consume the flag first: if creation ever failed, a retry
        // must not loop back here forever (installAvailableUpdate
        // retries exactly once — see below).
        pendingRealBackend = false
#if canImport(Sparkle)
        let backend = SparkleUpdateBackend()
        backend.delegate = self
        backend.automaticallyChecksForUpdates = settings.updateCheckAutomatically
        self.backend = backend
#endif
    }

    /// Start automatic checking (called from AppDelegate after
    /// launch). Never blocks launch: when unconfigured or when
    /// the user turned automatic checks off, this is a no-op.
    /// Otherwise it schedules one background pre-check after a
    /// delay, and tells the backend to run its own daily
    /// schedule. A second call is a no-op — the task is kept, so
    /// A double launch path cannot queue two checks.
    func startAutomaticChecks() {
        guard config.isConfigured, settings.updateCheckAutomatically else { return }
        guard backgroundCheckTask == nil else { return }
        // The backend is @MainActor — attach it on the main
        // actor, then start its own daily schedule, in the same
        // task, in order. The service's own 60 s pre-check below
        // does not need the backend and is unaffected.
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The toggle may have been switched off while
            // this task was queued — re-check before attaching,
            // or the off state would still attach Sparkle and
            // start its daily schedule. applyAutomaticChecksSetting
            // cancels the pre-check task on off, but this queued
            // task was already created and nothing else stops it.
            guard self.settings.updateCheckAutomatically else { return }
            self.attachSparkleBackendIfNeeded()
            self.backend?.startAutomaticChecks()
        }
        backgroundCheckTask = Task { [weak self] in
            // 60 s after launch: the panel and clipboard have
            // settled, and a feed fetch
            // must never compete with launch work.
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            await self?.checkForUpdates(manual: false)
        }
    }

    /// Apply the Settings toggle to the backend (called from the
    /// Settings onChange). Turning automatic checks off stops
    /// both the service's background pre-check and Sparkle's
    /// daily schedule; turning them on resumes both.
    /// Settings reset: forget the in-memory last-check
    /// time too — resetting only the persisted value left the
    /// Settings line showing a check the reset claimed to clear.
    func resetLastCheck() {
        // Invalidate any in-flight check so its result cannot
        // resurrect the last-check time the reset just cleared,
        // and clear the manual flag with the rest.
        _ = nextGeneration()
        backendCheckWasManual = false
        publish {
            self.lastCheckAt = nil
            self.lastCheckError = nil
            self.state = self.config.isConfigured ? .idle : .notConfigured
        }
    }

    func applyAutomaticChecksSetting() {
        backend?.automaticallyChecksForUpdates = settings.updateCheckAutomatically
        if settings.updateCheckAutomatically {
            startAutomaticChecks()
        } else {
            backgroundCheckTask?.cancel()
            backgroundCheckTask = nil
        }
    }

    /// Check for updates now. `manual: true` is the Settings
    /// button: a failure becomes the visible `.failed` state.
    /// `manual: false` is the background pre-check: a failure
    /// only records `lastCheckError` and leaves the previous
    /// state alone, so a flaky network never flashes an error
    /// at a user who did not ask for a check.
    func checkForUpdates(manual: Bool) async {
        guard config.isConfigured, let feedURL = config.feedURL else {
            _ = nextGeneration()
            publish { self.state = .notConfigured }
            return
        }
        let generation = nextGeneration()
        // Only a manual check shows .checking. A background
        // check that set it and then failed used to leave the
        // state stuck on "Checking…" forever (the failure path
        // deliberately leaves the previous state alone — which
        // was the .checking it had just overwritten).
        if manual {
            publish {
                guard self.isCurrentGeneration(generation) else { return }
                self.state = .checking
            }
        }
        do {
            let data = try await fetcher.fetchFeed(from: feedURL)
            // A newer check/event (manual check, dismiss, reset,
            // Sparkle callback) superseded this one while the
            // feed was in flight, or automatic checks were
            // switched off under a background check: the stale
            // result must not win.
            guard isCurrentGeneration(generation),
                  manual || !Task.isCancelled else { return }
            let parsed = Appcast.parse(data)
            switch parsed {
            case .failure(let error):
                throw UpdateCheckError.feedUnparseable(error)
            case .success(let feed):
                guard !feed.items.isEmpty else {
                    // A valid feed with no usable items is not
                    // "up to date" — it is a broken feed, and
                    // saying "up to date" would hide that.
                    throw UpdateCheckError.emptyFeed
                }
                let decision = Appcast.newestUpdate(
                    in: feed.items,
                    currentVersion: Appcast.Version(config.appVersion),
                    currentBuild: config.appBuild,
                    runningSystemVersion: Appcast.Version(config.systemVersion))
                let now = Date()
                publish {
                    // Re-checked inside the publish: it may run
                    // a runloop turn later, after a newer event.
                    guard self.isCurrentGeneration(generation) else { return }
                    self.lastCheckAt = now
                    self.lastCheckError = nil
                    if let item = decision.item {
                        let available = AvailableUpdate(
                            item: item,
                            preferredLanguages: Locale.preferredLanguages)
                        self.state = .updateAvailable(available: available, lastCheck: now)
                    } else if let blocked = decision.systemTooOld {
                        // A newer signed version exists but
                        // this Mac cannot run it — say so, instead
                        // of a misleading "up to date".
                        self.state = .newerVersionNeedsNewerMac(
                            version: blocked.version,
                            minimumSystemVersion: blocked.minimumSystemVersion,
                            lastCheck: now)
                    } else {
                        self.state = .upToDate(lastCheck: now)
                    }
                }
            }
        } catch {
            guard isCurrentGeneration(generation),
                  manual || !Task.isCancelled else { return }
            let message = (error as? UpdateCheckError)?.plainMessage ?? error.localizedDescription
            publish {
                guard self.isCurrentGeneration(generation) else { return }
                self.lastCheckAt = Date()
                self.lastCheckError = message
                if manual {
                    self.state = .failed(message)
                }
                // Background failure: state stays as it was (idle
                // / upToDate / updateAvailable) — the last-check
                // error in Settings is the honest record.
            }
        }
    }

    /// The Settings "Check for Updates" button.
    func checkNow() {
        Task { await checkForUpdates(manual: true) }
    }

    /// The Settings "Install Update" button. Asks the backend to
    /// show Sparkle's update window — the only installer. When
    /// there is no backend (Sparkle not linked), the state says
    /// so plainly instead of doing nothing: an Install button
    /// that silently does nothing is a dead end.
    func installAvailableUpdate() {
        guard let backend else {
            // No backend yet — the real one is @MainActor
            // and attaches on the main actor. Attach, then retry
            // once. attachSparkleBackendIfNeeded consumes
            // pendingRealBackend, so the retry can never loop: if
            // there is still no backend after the attach, the
            // install fails honestly below instead of retrying.
            if pendingRealBackend {
                Task { @MainActor [weak self] in
                    self?.attachSparkleBackendIfNeeded()
                    self?.installAvailableUpdate()
                }
            } else {
                publish { self.state = .failed("Updates aren’t available in this build — Sparkle isn’t linked. Check for updates again after the next release.") }
            }
            return
        }
        // The user is waiting on this check, so a failure from
        // it must be shown (see backendDidFail).
        backendCheckWasManual = true
        backend.checkForUpdates()
    }

    /// Dismiss the "update available" state without installing
    /// (the user declined with the service's "Not now"). This
    /// just returns the service to idle so Settings stops
    /// advertising the update; the next *service* check re-offers
    /// it if it is still the newest. (Sparkle's own "Skip This
    /// version" in its window is separate — only a manual check
    /// re-offers a Sparkle-skipped version.)
    func dismissAvailableUpdate() {
        // A check still in flight must not re-offer what the
        // user just dismissed when it lands.
        _ = nextGeneration()
        publish {
            if case .updateAvailable = self.state { self.state = .idle }
        }
    }

    /// Plain-language state for Settings. Every state names what
    /// happened and what the user can do — no raw errors, no dead
    /// ends ("update failed").
    var stateText: String {
        switch state {
        case .notConfigured:
            return "Updates aren’t set up yet — the update feed and signing key will be added in a future release."
        case .idle:
            // Idle also happens at launch, when lastCheckAt is
            // carried over from a previous run — "not checked
            // yet" would be wrong then, and wrong again after
            // the user dismisses an offered update.
            if let lastCheckAt {
                return "Last checked \(lastCheckAt.formatted(date: .abbreviated, time: .shortened))."
            }
            return "Not checked yet."
        case .checking:
            return "Checking for updates…"
        case .upToDate(let lastCheck):
            return "You’re up to date — last checked \(lastCheck.formatted(date: .abbreviated, time: .shortened))."
        case .newerVersionNeedsNewerMac(let version, let minimum, let lastCheck):
            // Not "up to date" and not a failure — the
            // version exists, this Mac just cannot run it.
            return "Version \(version.raw) needs macOS \(minimum.raw) — you’re on the newest version for this Mac. Last checked \(lastCheck.formatted(date: .abbreviated, time: .shortened))."
        case .updateAvailable(let available, _):
            return "Version \(available.version.raw) is available\(available.isDelta ? " (delta update)" : "")."
        case .failed(let message):
            return "The last check failed: \(message)"
        }
    }

    private func publish(_ mutation: @escaping @Sendable () -> Void) {
        if Thread.isMainThread { mutation() }
        else { DispatchQueue.main.async(execute: mutation) }
    }
}

/// Errors from the service's own feed check, in plain words.
/// The raw parse error is never shown: a user cannot act on
/// "XML error at line 12", but can act on "the feed is broken".
private enum UpdateCheckError: Error {
    case feedUnparseable(Appcast.ParseError)
    case emptyFeed

    var plainMessage: String {
        switch self {
        case .feedUnparseable:
            return "The update feed couldn’t be read. Try again later."
        case .emptyFeed:
            return "The update feed is empty — no versions are listed."
        }
    }
}

extension UpdateService: UpdateBackendDelegate {
    /// Sparkle found an update on its own (its daily check).
    /// The version strings come from Sparkle's parsed appcast;
    /// the service records the state but does not re-decide —
    /// Sparkle already verified the item is newer, signed, and
    /// compatible. The release-notes link, if any, is kept for
    /// the Settings "What's new" button. A version Sparkle
    /// reports but Core cannot parse is never shown as
    /// available — it is a feed bug, and the state stays as it
    /// was rather than advertising a version that cannot be
    /// compared.
    func backendDidFindUpdate(version: String, build: String, releaseNotesURL: URL?) {
        // Consumed first: an unparseable version returns early
        // below, and the flag must not survive to mislabel a
        // later automatic check as manual. The generation bump
        // likewise stops an in-flight feed check overwriting
        // Sparkle's fresher answer.
        backendCheckWasManual = false
        _ = nextGeneration()
        let parsed = Appcast.Version(version)
        guard parsed.isValid else { return }
        // Sparkle's own check can offer a prerelease — the
        // service's own pre-check filters them (Appcast
        // .newestUpdate, stable channel only in v1), but
        // this delegate path published anything Sparkle reported,
        // so a beta in the feed was offered with no opt-in and no
        // downgrade path. A prerelease is ignored: the state
        // stays as it was, exactly like an unparseable version —
        // publishing "up to date" here could erase a real release
        // offer the pre-check already published. This is also the
        // backstop for feed discipline: never offer a beta.
        guard parsed.prerelease == nil else { return }
        let available = AvailableUpdate(
            version: parsed, build: build, releaseNotesURL: releaseNotesURL)
        let now = Date()
        publish {
            self.lastCheckAt = now
            self.lastCheckError = nil
            self.state = .updateAvailable(available: available, lastCheck: now)
        }
    }

    func backendDidNotFindUpdate() {
        backendCheckWasManual = false
        _ = nextGeneration()
        let now = Date()
        publish {
            self.lastCheckAt = now
            self.lastCheckError = nil
            self.state = .upToDate(lastCheck: now)
        }
    }

    func backendDidFail(_ message: String) {
        // A failure from the user's own Install tap is shown —
        // they are waiting for an answer. A failure from
        // sparkle's automatic daily check is only recorded (the
        // Settings "last check failed" line), exactly like the
        // service's own background pre-check, so a flaky network
        // never flashes an error at a user who did not ask — and
        // never hides an update that is already on offer.
        let wasManual = backendCheckWasManual
        backendCheckWasManual = false
        _ = nextGeneration()
        publish {
            self.lastCheckAt = Date()
            self.lastCheckError = message
            if wasManual {
                self.state = .failed(message)
            }
        }
    }

    func backendDidCancel() {
        // Terminal callback like the others: clear the manual
        // flag, but leave the state alone — cancelling
        // Sparkle's window is not a failure, and an update
        // that was on offer stays on offer.
        backendCheckWasManual = false
        _ = nextGeneration()
    }
}
