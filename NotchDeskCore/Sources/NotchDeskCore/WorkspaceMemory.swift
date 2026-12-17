import Foundation

/// Workspace Memory support.
/// Pure Foundation only, no AppKit: the Git reader and the widget /
/// frame types run in the Core test suite on Linux as well as on the
/// mac. The app layer (WorkspaceService) owns persistence, app
/// launching and Accessibility window control; this file only knows
/// how to read a Git repo's branch/status, what a dashboard widget
/// is, and what a window frame is.

/// One dashboard widget that a workspace can show or hide.
/// A workspace stores the raw values it shows; the dashboard shows
/// all six when no workspace is active. At least one widget is
/// always selected (the editor refuses to turn the last one off), so
/// A workspace can never produce an empty dashboard.
/// The calendar widget. A pre-workspace whose stored list
/// has no "calendar" entry does NOT get it silently added — its
/// stored list is its choice, and the editor (which iterates
/// allCases) lets the user turn it on. New workspaces start with
/// all six.
public enum WorkspaceWidget: String, CaseIterable, Codable, Sendable {
    case clock, focus, overdueTasks, calendar, recent, quickActions

    public var displayName: String {
        switch self {
        case .clock: return "Clock & date"
        case .focus: return "Focus timer"
        case .overdueTasks: return "Overdue tasks"
        case .calendar: return "Upcoming events"
        case .recent: return "Recent items"
        case .quickActions: return "Quick actions"
        }
    }

    /// The default set: every widget. New workspaces start here; a
    /// pre-workspace (whose stored widget list is empty) loads
    /// here too — see WorkspaceService.load.
    public static var all: [WorkspaceWidget] { allCases }
}

/// One window's frame, as captured for a workspace's advanced
/// restore. Plain Doubles, not CGRect: CoreGraphics
/// is not available to the Core package on Linux, and the frame only
/// becomes an NSRect in WindowService.
public struct WindowFrame: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// What a Git repo looked like when the workspace was saved (spec
/// "Git branch/status"). A snapshot, not live state: the panel
/// shows when it was captured and offers Refresh. Never claims a
/// status it did not read — when the porcelain run fails, statusKnown
/// is false and the summary says so.
public struct GitStatus: Sendable, Equatable {
    public var branch: String?
    public var isDetached: Bool
    /// The tag name when HEAD points at a tag
    /// (`ref: refs/tags/v1.0`). A tag HEAD used to read as
    /// branch nil + detached false, so the summary had no ref
    /// at all — just "Clean" with no idea what it was on.
    public var tag: String?
    public var modifiedCount: Int
    public var untrackedCount: Int
    /// False when the branch was read from.git/HEAD but `git status`
    /// Could not run (git missing, repo moved, timeout): the counts
    /// are unknown, not zero, and isClean must not be trusted.
    public var statusKnown: Bool

    public init(branch: String? = nil, isDetached: Bool = false,
                tag: String? = nil,
                modifiedCount: Int = 0, untrackedCount: Int = 0,
                statusKnown: Bool = true) {
        self.branch = branch; self.isDetached = isDetached
        self.tag = tag
        self.modifiedCount = modifiedCount; self.untrackedCount = untrackedCount
        self.statusKnown = statusKnown
    }

    public var isClean: Bool { statusKnown && modifiedCount == 0 && untrackedCount == 0 }

    /// Plain-language summary for the workspace row, e.g. "On main ·
    /// clean" or "On feature/x · 2 modified, 1 untracked". Never
    /// says "Clean" when the status was not actually read: an
    /// unread status is stated as "status unknown", so a
    /// branch-only snapshot never reads as a complete one. This
    /// summary is the whole Git line — callers must not prefix the
    /// branch again (the branch is already in "On <branch>").
    public var summary: String {
        var parts: [String] = []
        if let branch { parts.append("On \(branch)") }
        else if let tag { parts.append("On tag \(tag)") }
        else if isDetached { parts.append("Detached HEAD") }
        if statusKnown {
            if isClean { parts.append("Clean") }
            else {
                var dirty: [String] = []
                if modifiedCount > 0 { dirty.append("\(modifiedCount) modified") }
                if untrackedCount > 0 { dirty.append("\(untrackedCount) untracked") }
                parts.append(dirty.joined(separator: ", "))
            }
        } else {
            parts.append("status unknown")
        }
        // Never an empty string — a status with no ref
        // and no counts at all still says "status unknown"
        // Instead of storing "" in the workspace row.
        guard !parts.isEmpty else { return "status unknown" }
        return parts.joined(separator: " · ")
    }
}

/// Reads a local Git repo's branch and working-tree status. Read-only:
/// No checkout, no staging, no network, no token. The branch comes
/// from reading `.git/HEAD` directly (always fast, no subprocess);
/// the status comes from `git status --porcelain=v1`, which is the
/// only part that needs the git binary.
public enum GitStatusReader: Sendable {

    /// Reads branch + status for the repo at `repoPath`. Returns nil
    /// when the path is not a Git repo (no readable `.git/HEAD`) — the
    /// caller keeps the stored snapshot and shows "Git info
    /// unavailable" instead of inventing a branch. When the branch
    /// reads but `git status` fails, the returned status has
    /// statusKnown == false rather than pretending the tree is clean.
    public static func read(at repoPath: URL,
                            gitExecutable: URL = URL(fileURLWithPath: "/usr/bin/git"),
                            timeout: TimeInterval = 5) -> GitStatus? {
        guard let head = readHEAD(at: repoPath) else { return nil }
        guard let porcelain = runPorcelain(at: repoPath, gitExecutable: gitExecutable, timeout: timeout) else {
            return GitStatus(branch: head.branch, isDetached: head.detached, tag: head.tag, statusKnown: false)
        }
        var modified = 0
        var untracked = 0
        for line in porcelain.components(separatedBy: "\n") {
            guard line.count >= 2 else { continue }
            let xy = line.prefix(2)
            if xy == "??" { untracked += 1 }
            else if xy == "!!" { continue } // Ignored files are never shown by default; be safe anyway
            else if xy.contains("M") || xy.contains("A") || xy.contains("D")
                        || xy.contains("R") || xy.contains("C") || xy.contains("T") || xy.contains("U") {
                modified += 1
            }
        }
        return GitStatus(branch: head.branch, isDetached: head.detached, tag: head.tag,
                         modifiedCount: modified, untrackedCount: untracked, statusKnown: true)
    }

    /// The branch name from `.git/HEAD`, or nil when detached / not a
    /// repo. Internal (not private) so tests can pin the HEAD parsing
    /// without running git at all. a tag ref returns the tag
    /// name in `tag` (branch stays nil, detached stays false) so the
    /// summary can say "On tag v1.0" instead of dropping the ref.
    static func readHEAD(at repoPath: URL) -> (branch: String?, detached: Bool, tag: String?)? {
        guard let gitDir = resolveGitDir(at: repoPath) else { return nil }
        let headURL = gitDir.appendingPathComponent("HEAD")
        guard let head = try? String(contentsOf: headURL, encoding: .utf8) else { return nil }
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref: ") {
            let ref = String(trimmed.dropFirst("ref: ".count))
            if ref.hasPrefix("refs/heads/") {
                return (String(ref.dropFirst("refs/heads/".count)), false, nil)
            }
            if ref.hasPrefix("refs/tags/") {
                return (nil, false, String(ref.dropFirst("refs/tags/".count)))
            }
            return (nil, false, nil) // A ref to something that is not a branch (e.g. a tag)
        }
        // Detached HEAD: the file holds a bare SHA.
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        if !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ hex.contains($0) }) {
            return (nil, true, nil)
        }
        return nil
    }

    /// The `.git` directory for a repo. Handles worktrees and
    /// submodules, where `.git` is a file reading `gitdir: <path>`
    /// Instead of a directory.
    static func resolveGitDir(at repoPath: URL) -> URL? {
        let dotGit = repoPath.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir) else { return nil }
        if isDir.boolValue { return dotGit }
        guard let content = try? String(contentsOf: dotGit, encoding: .utf8) else { return nil }
        let line = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir: ") else { return nil }
        let target = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return nil }
        return URL(fileURLWithPath: target, relativeTo: repoPath).standardizedFileURL
    }

    /// Runs `git status --porcelain=v1` with a timeout. Output goes
    /// to a temp file, not a pipe: a large repo's porcelain output
    /// can exceed a pipe buffer, and a blocked writer would hang the
    /// reader. Returns nil on any failure (git missing, not a repo,
    /// non-zero exit, timeout) — the caller treats that as "status
    /// unknown", never as clean.
    private static func runPorcelain(at repoPath: URL, gitExecutable: URL, timeout: TimeInterval) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: gitExecutable.path) else { return nil }
        let outURL = fm.temporaryDirectory
            .appendingPathComponent("notchdesk-git-status-\(UUID().uuidString).txt")
        guard fm.createFile(atPath: outURL.path, contents: nil),
              let handle = FileHandle(forWritingAtPath: outURL.path) else { return nil }
        defer { try? fm.removeItem(at: outURL) }
        let process = Process()
        process.executableURL = gitExecutable
        process.arguments = ["-C", repoPath.path, "status", "--porcelain=v1"]
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? handle.close()
            return nil
        }
        // WaitUntilExit has no timeout, so wait on a semaphore from
        // A background thread instead. The box is @unchecked Sendable:
        // Process is not Sendable, but the only cross-thread use is
        // waitUntilExit / terminate on the same instance.
        let box = ProcessBox(process)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.process.waitUntilExit()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2) // Give it a moment to die
            try? handle.close()
            return nil
        }
        try? handle.close()
        guard process.terminationStatus == 0,
              let data = try? Data(contentsOf: outURL),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// @unchecked Sendable box for the Process in runPorcelain: see
    /// the comment there. Only waitUntilExit / terminate cross threads.
    private final class ProcessBox: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }
}
