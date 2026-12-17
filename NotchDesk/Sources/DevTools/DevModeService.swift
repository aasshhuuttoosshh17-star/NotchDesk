import Combine
import Foundation
import NotchDeskCore

/// Developer Mode dashboard data.
/// Owns two things: the local-Git-repo scan and the user's pinned
/// project folders. Everything here is local — no account, no network,
/// no Git history is read (branch/status/commits are v1.1).
/// Repos are re-scanned, never persisted: the list is always fresh
/// and there is no stale cache to go wrong. Pinned projects live in
/// settingsStore, so they survive restarts like every other setting;
/// this service mirrors them in a @Published list so the
/// Dashboard — which observes this service, not SettingsStore — redraws
/// the moment a pin is added or removed.
/// Not MainActor-isolated, like the other services: AppState creates
/// services from a non-isolated init, so background work dispatches
/// its UI updates to the main queue itself (see AppState's comment).
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class DevModeService: ObservableObject, @unchecked Sendable {
    @Published private(set) var repos: [DetectedRepo] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastScannedAt: Date?
    /// Set only when there was nowhere to scan at all. An empty result
    /// from real folders is a normal empty state, not an error.
    @Published private(set) var scanError: String?
    /// True when the scan stopped on its visit/repo budget
    /// with folders still unvisited — the repo list is partial,
    /// and the dashboard must say so instead of looking complete.
    @Published private(set) var scanPartial = false

    private let settings: SettingsStore
    private var cancellables = Set<AnyCancellable>()

    init(settings: SettingsStore) {
        self.settings = settings
        // The pin list is PUBLISHED, not a plain computed var.
        // The old computed var read settings.devPinnedProjects, which
        // only fired SettingsStore.objectWillChange — and nothing the
        // Dashboard observes subscribes to settings, so add/remove
        // saved the pin but never redrew the row until something
        // unrelated redrew the panel. The view observes this service,
        // so a @Published list here makes pin/remove show immediately.
        self.pinnedProjects = settings.devPinnedProjects.map(PinnedProject.init(path:))
        // Keep the published list in sync when the pin list changes
        // anywhere else (Settings reset, a direct store write): the
        // subscription is debounced because objectWillChange fires
        // BEFORE the change, so reading settings inside a plain sink
        // would see the old value — the same pattern AppState uses.
        // The path comparison avoids a redundant publish (and redraw)
        // On unrelated settings changes.
        settings.objectWillChange
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let fresh = self.settings.devPinnedProjects.map(PinnedProject.init(path:))
                if fresh.map(\.path) != self.pinnedProjects.map(\.path) {
                    self.pinnedProjects = fresh
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Pinned projects

    struct PinnedProject: Identifiable {
        let path: String
        var id: String { path }
        var name: String { URL(fileURLWithPath: path).lastPathComponent }
        /// False when the folder was moved or deleted after pinning.
        /// The row shows "Folder not found" instead of failing.
        var exists: Bool { FileManager.default.fileExists(atPath: path) }
    }

    /// Pinned folders in pin order, as the dashboard shows them.
    /// @Published: the dashboard observes this service, so
    /// mutating the list here is what redraws the rows immediately.
    /// The source of truth stays SettingsStore — this mirrors it.
    @Published private(set) var pinnedProjects: [PinnedProject] = []

    /// Pin a project folder. Returns nil on success, or the reason
    /// the pin did not happen. duplicates, an empty path and
    /// the 50-pin cap used to be ignored silently — the folder
    /// picker closed and nothing appeared, with no explanation.
    /// The cap is 50.
    @discardableResult
    func addPinnedProject(path: String) -> String? {
        guard !path.isEmpty else { return "That folder has no path to pin." }
        guard !settings.devPinnedProjects.contains(path) else {
            return "“\(URL(fileURLWithPath: path).lastPathComponent)” is already pinned."
        }
        guard settings.devPinnedProjects.count < 50 else {
            return "You already have 50 pinned projects. Unpin one to add another."
        }
        settings.devPinnedProjects.append(path)
        // Flush synchronously: SettingsStore auto-save is
        // debounced 0.3 s and applicationWillTerminate does not save
        // Settings, so quitting (or crashing) inside that window used
        // to drop the pin silently. save is a cheap synchronous
        // UserDefaults write — the same write the debounce would make.
        settings.save()
        // Publish immediately: the debounced settings sync
        // in init would also pick this up 0.3 s later, but the row must
        // appear at once, not after a delay.
        pinnedProjects = settings.devPinnedProjects.map(PinnedProject.init(path:))
        return nil
    }

    func removePinnedProject(path: String) {
        let before = settings.devPinnedProjects
        settings.devPinnedProjects.removeAll { $0 == path }
        // Same synchronous flush as add: a removal inside
        // the 0.3 s debounce window must not resurrect on relaunch.
        // Only when something actually changed — removing a path that
        // was never pinned needs no write.
        if settings.devPinnedProjects != before { settings.save() }
        pinnedProjects = settings.devPinnedProjects.map(PinnedProject.init(path:))
    }

    // MARK: - Local Git repo scan

    /// the common developer folders, when they exist. The home folder
    /// itself is deliberately NOT a root: scanning it would spend the
    /// whole visited budget on Library and app data (the scanner also
    /// skips Library by name, but the home root is still the wrong
    /// place to start). A repo anywhere else can be pinned above.
    static var defaultScanRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Developer", "Projects", "Code", "src", "Documents", "Desktop"]
            .map { home.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Scans the common developer folders (or `roots`, for tests) on a
    /// background queue and publishes the result on the main queue.
    /// A second scan while one is running is ignored — the button is
    /// also disabled while scanning, so this is only a backstop.
    /// Safe to call from any thread: the guard and the
    /// opening @Published writes used to run synchronously on the
    /// caller's thread, breaking this file's own "background work
    /// dispatches its UI updates to the main queue itself" contract —
    /// an off-main caller would have raced the second-scan guard and
    /// published from the wrong thread. Now the whole opening step
    /// is dispatched to the main queue, which also serialises the
    /// guard: two calls from any threads queue in order, the first
    /// sets isScanning, the second sees it and returns. Callers on
    /// the main thread see isScanning flip on the next main-queue
    /// turn, not synchronously — the dashboard's onAppear guard and
    /// the disabled Scan button both tolerate that, and the guard
    /// above is the real backstop either way.
    func scan(roots: [URL]? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isScanning else { return }
            self.isScanning = true
            self.scanError = nil
            let scanRoots = roots ?? Self.defaultScanRoots
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = GitRepoScanner.scanWithResult(roots: scanRoots)
                let found = result.repos
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.repos = found
                    // The list may be partial — surface it.
                    self.scanPartial = result.partial
                    self.lastScannedAt = Date()
                    self.isScanning = false
                    if found.isEmpty && scanRoots.isEmpty {
                        self.scanError = "No common developer folders found (looked in Developer, Projects, Code, src, Documents and Desktop). Pin a project folder above instead."
                    } else if found.isEmpty,
                              !scanRoots.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                        // Roots were supplied but none of them
                        // exists — an empty list with no error looked
                        // like "no repos here", which is the wrong
                        // answer when the folders themselves are gone.
                        // (Roots that exist but hold no repos stay
                        // silent: an empty result is a legitimate
                        // answer there.)
                        self.scanError = "None of the folders to scan exist. Pin a project folder above instead."
                    }
                }
            }
        }
    }
}
