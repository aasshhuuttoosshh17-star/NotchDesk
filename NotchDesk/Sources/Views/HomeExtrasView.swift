import AppKit
import SwiftUI

// MARK: - Weather line (hover peek, under the date)

struct WeatherLineView: View {
    @ObservedObject var weather: WeatherService

    var body: some View {
        Group {
            switch weather.state {
            case .ready(let reading):
                // Icon, temperature, location — nothing else
                // (no condition text like "Partly cloudy").
                HStack(spacing: 5) {
                    Image(systemName: reading.symbol)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.yellow)
                    Text(reading.temperatureText)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if !reading.city.isEmpty {
                        Text(reading.city)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesignTokens.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            case .loading:
                Text("Weather…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesignTokens.tertiaryText)
            case .unavailable(let reason):
                // The actual reason ("Location off",
                // "Location unavailable", ...), not a
                // generic shrug for every failure.
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            case .idle:
                Color.clear.frame(height: 15)
            }
        }
        .frame(height: 17)
    }
}

// MARK: - Favourite apps (Home, below the date — logos only)

/// The user's favourite apps (Settings → Home; Terminal +
/// Calculator until customised), real app icons, click to open.
/// Nothing else: no labels, no category. Apps that no longer
/// exist are skipped rather than shown as dead icons.
struct FavouriteAppsView: View {
    @ObservedObject var settings: SettingsStore
    @State private var openFailure: String?
    @State private var openFailureClearWork: DispatchWorkItem?

    var body: some View {
        let apps = settings.launcherApps.filter { $0.resolvedURL != nil }
        HStack(spacing: spacing(for: apps.count)) {
            ForEach(apps) { app in
                Button {
                    app.open { success in
                        guard !success else { return }
                        // Surfaced, not swallowed: a dead icon
                        // click must say why nothing happened.
                        openFailure = "Couldn't open \(app.name)"
                        openFailureClearWork?.cancel()
                        let work = DispatchWorkItem {
                            openFailure = nil
                        }
                        openFailureClearWork = work
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 3, execute: work)
                    }
                } label: {
                    Image(nsImage: app.icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: iconSize(for: apps.count),
                               height: iconSize(for: apps.count))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(app.name)
            }
        }
        // Overlay, not layout: Home's height is fixed and
        // must not jump when a failure appears/clears.
        .overlay(alignment: .bottom) {
            if let openFailure {
                Text(openFailure)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(y: 16)
                    .allowsHitTesting(false)
            }
        }
    }

    // The time zone is 176pt wide: icons shrink as the count
    // grows so six still fit with room to spare
    // (6 x 22 + 5 x 7 = 167).
    private func iconSize(for count: Int) -> CGFloat {
        switch count {
        case ..<3: return 38
        case 3: return 34
        case 4: return 30
        case 5: return 26
        default: return 22
        }
    }

    private func spacing(for count: Int) -> CGFloat {
        switch count {
        case ..<3: return 14
        case 3: return 12
        case 4: return 10
        case 5: return 8
        default: return 7
        }
    }
}

extension LauncherApp {
    /// A real .app bundle directory on disk — not a file,
    /// folder or stale path that merely exists.
    private static func verifiedAppURL(_ url: URL) -> URL? {
        guard url.pathExtension.lowercased() == "app" else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
                  atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return url
    }

    /// Bundle ID first (survives the app moving), stored path as
    /// fallback. Nil when the app is gone or what is there is
    /// not an .app bundle.
    var resolvedURL: URL? {
        if !bundleID.isEmpty,
           let url = NSWorkspace.shared
               .urlForApplication(withBundleIdentifier: bundleID),
           let verified = Self.verifiedAppURL(url) {
            return verified
        }
        return Self.verifiedAppURL(URL(fileURLWithPath: path))
    }

    // Icons resolved once and cached: urlForApplication +
    // icon(forFile:) on every body render was repeated
    // LaunchServices work (Home and Settings both draw these).
    // Keyed by identity AND resolved path, and a miss is
    // never cached: an app installed (or moved) after a miss
    // shows its real icon on the next render instead of the
    // generic placeholder forever.
    nonisolated(unsafe) private static var iconCache: [String: NSImage] = [:]

    var icon: NSImage {
        guard let url = resolvedURL else {
            return NSWorkspace.shared.icon(for: .application)
        }
        let key = "\(id)|\(url.path)"
        if let cached = Self.iconCache[key] { return cached }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        if Self.iconCache.count >= 32 { Self.iconCache.removeAll() }
        Self.iconCache[key] = image
        return image
    }

    /// Result closure handed across the open-application
    /// completion hop. Boxed @unchecked Sendable (same pattern
    /// as ClipboardService.CompletionBox): the closure is only
    /// ever invoked on the main queue, or synchronously on the
    /// caller's (main) thread, so it never actually leaves the
    /// main region it was created in — Swift 6 region isolation
    /// just cannot see that through NSWorkspace's completion.
    private final class OpenResultBox: @unchecked Sendable {
        let onResult: ((Bool) -> Void)?
        init(_ onResult: ((Bool) -> Void)?) {
            self.onResult = onResult
        }
        func call(_ opened: Bool) { onResult?(opened) }
    }

    func open(onResult: ((Bool) -> Void)? = nil) {
        let result = OpenResultBox(onResult)
        guard let url = resolvedURL else {
            result.call(false)
            return
        }
        NSWorkspace.shared.openApplication(
            at: url, configuration: .init()) { _, error in
            let opened = error == nil
            DispatchQueue.main.async { result.call(opened) }
        }
    }
}

// MARK: - Lyrics (Home only, full width below the seek slider)

/// Live synced lyrics: current line highlighted and auto-scrolled,
/// neighbours dimmed. Updates are scoped to this view (0.25s tick
/// only while playing) so nothing else re-renders.
struct LyricsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var media: MediaService
    @ObservedObject var lyrics: LyricsService
    @State private var currentIndex: Int?
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common)
        .autoconnect()

    init(appState: AppState) {
        self.appState = appState
        self.media = appState.media
        self.lyrics = appState.lyrics
    }

    var body: some View {
        Group {
            switch lyrics.state {
            case .synced(let lines):
                syncedView(lines)
            case .plain(let lines):
                plainView(lines)
            case .loading:
                message("Finding lyrics…")
            case .instrumental:
                message("Instrumental")
            case .notFound:
                message("No lyrics for this song")
            case .unavailable:
                message("Lyrics unavailable right now")
            case .idle:
                message(idleMessage)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 70)
        .onReceive(timer) { tick in
            // Tick only drives synced-line highlighting; plain /
            // not-found states must not re-render 4x per second.
            // The tick time is used directly instead of stored:
            // writing it to @State re-rendered this view on every
            // tick even when the sung line had not changed.
            // updateCurrentIndex only mutates (and republishes)
            // when the line actually changes.
            guard let track = media.track, track.isPlaying,
                  case .synced = lyrics.state else { return }
            updateCurrentIndex(
                position: MediaService.interpolatedPosition(
                    of: track, now: tick))
        }
        .onChange(of: position) { _, newPosition in
            updateCurrentIndex(position: newPosition)
        }
        .onChange(of: lyrics.state) { _, _ in
            currentIndex = nil
            updateCurrentIndex(position: position)
        }
        .onAppear { updateCurrentIndex(position: position) }
    }

    /// Idle must say the true thing: no track, no Spotify,
    /// no permission and an unknown placeholder are not
    /// "Finding lyrics…".
    private var idleMessage: String {
        if let track = media.track {
            return track.title == "Unknown track"
                ? "No lyrics for this song"
                : "Finding lyrics…"
        }
        switch media.status {
        case .notInstalled:
            return "Spotify isn't installed"
        case .permissionDenied:
            return "Allow Spotify access to see lyrics"
        case .unavailable, .hasTrack, .notRunning:
            return "Play something on Spotify"
        }
    }

    private var position: Double {
        guard let track = media.track else { return 0 }
        return MediaService.interpolatedPosition(of: track, now: Date())
    }

    private func updateCurrentIndex(position: Double) {
        guard case .synced(let lines) = lyrics.state else { return }
        let index = LyricsService.currentLineIndex(in: lines,
                                                   position: position)
        if index != currentIndex {
            withAnimation(.easeInOut(duration: 0.35)) {
                currentIndex = index
            }
        }
    }

    private func syncedView(_ lines: [LyricsService.Line]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 7) {
                    // Breathing room so first/last lines can centre.
                    Color.clear.frame(height: 44)
                    ForEach(lines) { line in
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(.system(
                                size: line.id == currentIndex ? 17 : 14,
                                weight: line.id == currentIndex
                                    ? .bold : .medium))
                            .foregroundStyle(
                                line.id == currentIndex
                                    ? .white
                                    : DesignTokens.tertiaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .id(line.id)
                    }
                    Color.clear.frame(height: 44)
                }
                .padding(.horizontal, 24)
            }
            .scrollIndicators(.hidden)
            .onChange(of: currentIndex) { _, index in
                guard let index else { return }
                withAnimation(.easeInOut(duration: 0.45)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
    }

    private func plainView(_ lines: [LyricsService.Line]) -> some View {
        VStack(spacing: 2) {
            // Plain lyrics have no timing: say so instead of
            // letting them look like synced lyrics that froze.
            Text("Lyrics not synced")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DesignTokens.tertiaryText)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(lines) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(DesignTokens.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "music.note.list")
                .font(.system(size: 20))
                .foregroundStyle(DesignTokens.tertiaryText)
            if !text.isEmpty {
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
