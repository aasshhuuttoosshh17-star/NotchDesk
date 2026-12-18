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
            case .unavailable:
                Text("Weather unavailable")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DesignTokens.tertiaryText)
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

    var body: some View {
        let apps = settings.launcherApps.filter { $0.resolvedURL != nil }
        HStack(spacing: spacing(for: apps.count)) {
            ForEach(apps) { app in
                Button {
                    app.open()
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
    /// Bundle ID first (survives the app moving), stored path as
    /// fallback. Nil when the app is gone.
    var resolvedURL: URL? {
        if !bundleID.isEmpty,
           let url = NSWorkspace.shared
               .urlForApplication(withBundleIdentifier: bundleID) {
            return url
        }
        return FileManager.default.fileExists(atPath: path)
            ? URL(fileURLWithPath: path) : nil
    }

    // Icons resolved once and cached: urlForApplication +
    // icon(forFile:) on every body render was repeated
    // LaunchServices work (Home and Settings both draw these).
    nonisolated(unsafe) private static var iconCache: [String: NSImage] = [:]

    var icon: NSImage {
        if let cached = Self.iconCache[id] { return cached }
        let image: NSImage
        if let url = resolvedURL {
            image = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            image = NSWorkspace.shared.icon(for: .application)
        }
        Self.iconCache[id] = image
        return image
    }

    func open() {
        guard let url = resolvedURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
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
                message(media.track == nil ? "Play something on Spotify" : "Finding lyrics…")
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
