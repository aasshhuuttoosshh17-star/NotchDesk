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

/// Terminal + Calculator, real app icons, click to open. Nothing
/// else: no labels, no category.
struct FavouriteAppsView: View {
    private struct Favourite {
        var bundleID: String
        var fallbackPath: String
        var name: String
    }

    private static let favourites: [Favourite] = [
        Favourite(bundleID: "com.apple.Terminal",
                  fallbackPath: "/System/Applications/Utilities/Terminal.app",
                  name: "Terminal"),
        Favourite(bundleID: "com.apple.calculator",
                  fallbackPath: "/System/Applications/Calculator.app",
                  name: "Calculator"),
    ]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(Self.favourites, id: \.bundleID) { app in
                Button {
                    open(app)
                } label: {
                    Image(nsImage: icon(for: app))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(app.name)
            }
        }
    }

    private func appURL(for app: Favourite) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID)
            ?? (FileManager.default.fileExists(atPath: app.fallbackPath)
                ? URL(fileURLWithPath: app.fallbackPath) : nil)
    }

    // Icons resolved once: urlForApplication + icon(forFile:)
    // on every body render was repeated LaunchServices work.
    nonisolated(unsafe) private static var iconCache: [String: NSImage] = [:]

    private func icon(for app: Favourite) -> NSImage {
        if let cached = Self.iconCache[app.bundleID] { return cached }
        let image: NSImage
        if let url = appURL(for: app) {
            image = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            image = NSWorkspace.shared.icon(for: .application)
        }
        Self.iconCache[app.bundleID] = image
        return image
    }

    private func open(_ app: Favourite) {
        guard let url = appURL(for: app) else { return }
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
    @State private var now = Date()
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
            case .idle:
                message(media.track == nil ? "Play something on Spotify" : "Finding lyrics…")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 70)
        .onReceive(timer) { tick in
            // Tick only drives synced-line highlighting; plain /
            // not-found states must not re-render 4x per second.
            guard media.track?.isPlaying == true,
                  case .synced = lyrics.state else { return }
            now = tick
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
        return MediaService.interpolatedPosition(of: track, now: now)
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
            .padding(.vertical, 10)
        }
        .scrollIndicators(.hidden)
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
