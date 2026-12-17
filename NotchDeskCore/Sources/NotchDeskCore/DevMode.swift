import Foundation

/// Developer Mode dashboard support.
/// Pure Foundation only, no AppKit: the Git-repo scanner runs in the
/// core test suite on Linux as well as on the Mac. The app layer
/// (DevModeService) owns the scan roots, the background dispatch and
/// the pinned-projects list; this file only knows how to walk a
/// directory tree and names the nine tools.
public enum DevMode: Sendable {

    // MARK: - The nine tools

    public enum DevTool: String, CaseIterable, Sendable {
        case json, base64, url, uuid, regex, jwt, hash, diff, api

        public var displayName: String {
            switch self {
            case .json: return "JSON"
            case .base64: return "Base64"
            case .url: return "URL"
            case .uuid: return "UUID"
            case .regex: return "Regex"
            case .jwt: return "JWT"
            case .hash: return "Hash"
            case .diff: return "Diff"
            case .api: return "API"
            }
        }

    }
}

/// A local Git repository found on disk: a directory containing a
/// `.git` entry (directory or, for worktrees/submodules, a file).
public struct DetectedRepo: Sendable, Equatable, Identifiable {
    public let path: String
    public var id: String { path }
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }

    public init(path: String) { self.path = path }
}

/// Bounded scan for local Git repos under the given roots.
/// Bounds are the whole point: a home-directory walk must never run
/// away. Depth, visited directories and found repos are all capped,
/// hidden directories are skipped (a repo under `.config` is not
/// something the user works in), symlinked directories are never
/// followed (no cycles), and a directory that IS a repo is never
/// descended into (a nested `.git` inside a repo is a submodule, not
/// A second project). Unreadable directories are skipped silently —
/// A permission error in one folder must not fail the whole scan.
public enum GitRepoScanner: Sendable {

    public static let defaultMaxDepth = 3
    public static let defaultMaxVisitedDirectories = 2_000
    public static let defaultMaxRepos = 200

    /// Directories never descended into, by name. `Library` is the big
    /// one: scanning it would waste the whole visited budget on app
    /// data. `node_modules` / `DerivedData` / `.build` hold vendored
    /// or generated trees, not the user's projects. The skip applies
    /// to DESCENDING only, never to the folder itself: a
    /// project literally named `Library` / `node_modules` /
    /// `DerivedData` is still tested for `.git` and found — only its
    /// contents, when it is not itself a repo, are left unwalked.
    public static let skippedDirectoryNames: Set<String> =
        ["node_modules", "Library", "DerivedData", ".build"]

    /// Result of a scan: the repos found, and whether the walk
    /// stopped early on a budget (maxRepos or
    /// maxVisitedDirectories) — the list is then partial, and the
    /// caller must say so. A walk that visited everything
    /// is never partial, however few repos it found.
    public struct ScanResult: Sendable {
        public var repos: [DetectedRepo]
        public var partial: Bool
    }

    public static func scan(roots: [URL],
                            maxDepth: Int = defaultMaxDepth,
                            maxVisitedDirectories: Int = defaultMaxVisitedDirectories,
                            maxRepos: Int = defaultMaxRepos) -> [DetectedRepo] {
        scanWithResult(roots: roots, maxDepth: maxDepth,
                       maxVisitedDirectories: maxVisitedDirectories,
                       maxRepos: maxRepos).repos
    }

    public static func scanWithResult(roots: [URL],
                                      maxDepth: Int = defaultMaxDepth,
                                      maxVisitedDirectories: Int = defaultMaxVisitedDirectories,
                                      maxRepos: Int = defaultMaxRepos) -> ScanResult {
        let fm = FileManager.default
        var found: [DetectedRepo] = []
        var visited = 0
        // Stack of (directory, depth): the root itself is depth 0, its
        // immediate subdirectories depth 1. A repo is recorded when its
        // directory is visited, so maxDepth is the deepest repo allowed.
        // Roots are seeded REVERSED: the stack pops from the
        // end, so seeding in listed order visited the LAST root first —
        // ~/Developer, the root most likely to hold repos, was scanned
        // last and could be starved entirely when a large ~/Documents
        // or ~/Desktop tree exhausted the shared visited budget.
        // Reversed seeding pops roots in listed (priority) order, so
        // if the budget ever runs out it cuts the least important root.
        var stack: [(URL, Int)] = roots.reversed().map { ($0, 0) }
        while let (dir, depth) = stack.popLast() {
            guard found.count < maxRepos, visited < maxVisitedDirectories else { break }
            visited += 1
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            if names.contains(".git") {
                found.append(DetectedRepo(path: dir.path))
                continue // Never descend into a repo
            }
            // The name skip runs AFTER the.git test above,
            // so a repo named Library/node_modules/DerivedData is
            // found; a non-repo folder with one of those names is
            // still never descended into (its contents are vendored
            // or generated trees). Depth 0 is exempt: a root the
            // caller explicitly handed us is always walked, whatever
            // it is called.
            if depth > 0, skippedDirectoryNames.contains(dir.lastPathComponent) { continue }
            guard depth < maxDepth else { continue }
            for name in names {
                if name.hasPrefix(".") { continue }
                // Skipped names are enqueued like any other folder so
                // they get their.git test when visited;
                // the check above stops the walk going any deeper.
                // (.build stays hidden-skipped by the prefix rule.)
                let child = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                // Never follow a symlinked directory: cycles, and a
                // symlinked project is reached through its real path.
                if (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
                stack.append((child, depth + 1))
            }
        }
        return ScanResult(
            repos: found.sorted {
                let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return $0.path < $1.path
            },
            // The walk stopped on a budget with folders
            // still unvisited — the list is partial, not complete.
            partial: !stack.isEmpty)
    }
}
