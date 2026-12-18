import AppKit
import SwiftUI

/// Root view: invisible collapsed trigger, hover peek, or expanded
/// panel. Dark throughout.
struct NotchPanelView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var settings: SettingsStore
    @ObservedObject var media: MediaService

    init(appState: AppState) {
        self.appState = appState
        self.settings = appState.settings
        self.media = appState.media
    }

    var body: some View {
        Group {
            switch appState.panelState {
            case .collapsed: PillView(appState: appState)
            case .hover: HoverView(appState: appState)
            case .expanded: ExpandedView(appState: appState)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Collapsed: invisible

/// Collapsed renders NOTHING. The panel is a transparent hover trigger
/// exactly over the camera notch; the peek appears only when the mouse
/// arrives there. A click in the notch opens the full panel.
struct PillView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { appState.expandPanel() }
    }
}

// MARK: - Hover peek: time (left) + Spotify (right) + down-arrow

/// The only thing hover shows. The full panel opens only from the
/// down-arrow (or hotkey/menu).
struct HoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var media: MediaService

    init(appState: AppState) {
        self.appState = appState
        self.media = appState.media
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                TimeSideView(appState: appState, compact: true)
                Divider().frame(height: 72).overlay(DesignTokens.cardBorder)
                SpotifyNowPlayingView(appState: appState, compact: true)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .frame(maxHeight: .infinity)
            Button {
                appState.expandPanel()
            } label: {
                Image(systemName: "chevron.compact.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open NotchDesk")
        }
        .panelBackground(appearance: appState.settings.appearance,
                         cornerRadius: DesignTokens.panelCornerRadius)
        .padding(1)
        .onAppear { media.refresh() }
    }
}

/// Time + date, one line, never wrapping. Used by hover (compact) and
/// Home (large) so both show exactly the same two things.
struct TimeSideView: View {
    @ObservedObject var appState: AppState
    var compact: Bool
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(ClockFormat.time(now, settings: appState.settings, compact: true))
                    .font(.system(size: compact ? 29 : 44, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                if let ampm = ClockFormat.amPm(now, settings: appState.settings) {
                    Text(ampm)
                        .font(.system(size: compact ? 12 : 17, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                if !compact && appState.settings.showSeconds {
                    Text(ClockFormat.seconds(now))
                        .font(.system(size: 24, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(DesignTokens.tertiaryText)
                }
            }
            Text(compact ? ClockFormat.shortDate(now) : ClockFormat.date(now))
                .font(.system(size: compact ? 11 : 14, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .onReceive(timer) { now = $0 }
    }
}

/// Spotify now-playing: artwork, title/artist, prev/play/next and a
/// draggable seek bar. Shared by hover (compact) and Home. State text
/// is honest: permission, not-running, not-installed and errors are
/// distinct, and "not installed" never appears while Spotify runs.
struct SpotifyNowPlayingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var media: MediaService
    var compact: Bool
    @State private var now = Date()
    @State private var seeking: Double?
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init(appState: AppState, compact: Bool) {
        self.appState = appState
        self.media = appState.media
        self.compact = compact
    }

    var body: some View {
        Group {
            if let track = media.track {
                trackView(track)
            } else {
                stateView
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(timer) { now = $0 }
        .onAppear { media.refresh() }
    }

    @ViewBuilder
    private var stateView: some View {
        switch media.status {
        case .permissionDenied:
            VStack(alignment: .leading, spacing: 5) {
                Text("Spotify permission needed")
                    .font(.system(size: compact ? 13 : 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("Allow NotchDesk to control Spotify in Automation settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .lineLimit(2)
                Button("Open Automation Settings") { media.openAutomationSettings() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.spotifyGreen)
            }
        case .notInstalled:
            Text("Spotify isn't installed")
                .font(.system(size: compact ? 13 : 15, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(1)
        case .unavailable(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text("Spotify")
                    .font(.system(size: compact ? 13 : 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
        case .hasTrack, .notRunning:
            HStack(spacing: 10) {
                artwork(size: compact ? 44 : 64)
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.spotifyRunning ? "Nothing playing" : "Spotify isn't running")
                        .font(.system(size: compact ? 13 : 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("Press play to start")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                Spacer(minLength: 0)
                transportButton("play.fill", size: compact ? 18 : 24) {
                    media.togglePlayPause()
                }
            }
        }
    }

    private func trackView(_ track: MediaService.Track) -> some View {
        let position = seeking ?? MediaService.interpolatedPosition(of: track, now: now)
        return VStack(alignment: .leading, spacing: compact ? 5 : 10) {
            HStack(spacing: compact ? 10 : 14) {
                artwork(size: compact ? 44 : 72)
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: compact ? 13 : 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(compact ? 1 : 2)
                    Text(track.artist)
                        .font(.system(size: compact ? 11 : 13))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .lineLimit(1)
                    if !compact && !track.album.isEmpty {
                        Text(track.album)
                            .font(.system(size: 12))
                            .foregroundStyle(DesignTokens.tertiaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if compact {
                    transportButton("backward.fill", size: 14) { media.previous() }
                    transportButton(track.isPlaying ? "pause.fill" : "play.fill", size: 19) {
                        media.togglePlayPause()
                    }
                    transportButton("forward.fill", size: 14) { media.next() }
                }
            }
            HStack(spacing: 6) {
                Text(StatsFormat.trackTime(position))
                SeekBar(position: position,
                        duration: max(track.durationSeconds, 1),
                        onScrub: { seeking = $0 },
                        onCommit: { target in
                            media.seek(to: target)
                            seeking = nil
                        })
                Text(StatsFormat.trackTime(track.durationSeconds))
            }
            .font(.system(size: 10, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(DesignTokens.tertiaryText)
            if !compact {
                HStack(spacing: 14) {
                    toggleButton("shuffle", active: track.shuffling,
                                 enabled: track.shuffleEnabled) { media.toggleShuffle() }
                    Spacer()
                    transportButton("backward.fill", size: 20) { media.previous() }
                    transportButton(track.isPlaying ? "pause.fill" : "play.fill", size: 30) {
                        media.togglePlayPause()
                    }
                    transportButton("forward.fill", size: 20) { media.next() }
                    Spacer()
                    toggleButton("repeat", active: track.repeating,
                                 enabled: track.repeatEnabled) { media.toggleRepeat() }
                }
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.tertiaryText)
                    Slider(value: Binding(
                        get: { Double(track.volume) },
                        set: { media.setVolume(Int($0)) }),
                           in: 0...100)
                    .tint(.white.opacity(0.7))
                    Text("\(track.volume)")
                        .font(.system(size: 11, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.tertiaryText)
                        .frame(width: 26, alignment: .trailing)
                }
            }
        }
    }

    @ViewBuilder
    private func artwork(size: CGFloat) -> some View {
        if appState.settings.showArtwork, let image = media.artwork {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.08))
                .frame(width: size, height: size)
                .overlay(Image(systemName: "music.note")
                    .font(.system(size: size * 0.36))
                    .foregroundStyle(DesignTokens.spotifyGreen))
        }
    }

    private func transportButton(_ icon: String, size: CGFloat,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: compact ? 30 : 48, height: compact ? 34 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggleButton(_ icon: String, active: Bool, enabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(active ? DesignTokens.spotifyGreen : DesignTokens.tertiaryText)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

/// Draggable seek bar. A custom gesture (not Slider) so dragging works
/// reliably in the non-key hover panel via first-mouse.
struct SeekBar: View {
    var position: Double
    var duration: Double
    var onScrub: (Double) -> Void
    var onCommit: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let fraction = min(max(position / duration, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill(DesignTokens.spotifyGreen)
                    .frame(width: max(4, geo.size.width * fraction))
                Circle().fill(Color.white)
                    .frame(width: 11, height: 11)
                    .offset(x: min(max(geo.size.width * fraction - 5.5, 0),
                                   geo.size.width - 11))
            }
            .frame(height: 5)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    onScrub(clamped(value.location.x, width: geo.size.width))
                }
                .onEnded { value in
                    onCommit(clamped(value.location.x, width: geo.size.width))
                })
        }
        .frame(height: 18)
    }

    private func clamped(_ x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(Double(x / width) * duration, 0), duration)
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(DesignTokens.cardBorder)
            Group {
                switch appState.tab {
                case .home: HomeView(appState: appState)
                case .clips: ClipsView(appState: appState)
                case .stats: StatsView(appState: appState)
                case .settings: SettingsPanelView(appState: appState)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: ContentHeightKey.self,
                                   value: geo.size.height)
        })
        .onPreferenceChange(ContentHeightKey.self) { height in
            appState.reportExpandedHeight(height + 2)
        }
        .panelBackground(appearance: appState.settings.appearance,
                         cornerRadius: DesignTokens.panelCornerRadius)
        .padding(1)
    }

    private var header: some View {
        HStack(spacing: 6) {
            ForEach(PanelTab.allCases, id: \.self) { tab in
                Button {
                    appState.tab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.icon).font(.system(size: 11, weight: .semibold))
                        Text(tab.rawValue).font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(appState.tab == tab
                                               ? Color.white.opacity(0.16)
                                               : Color.clear))
                    .foregroundStyle(appState.tab == tab ? .white : DesignTokens.secondaryText)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Button {
                appState.collapsePanel()
            } label: {
                Image(systemName: "chevron.compact.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: 30, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Home: time (left) + Spotify (right), nothing else

/// Exactly the same two things as the hover peek, larger. No stats
/// cards, nothing below, no empty space — the panel height fits this
/// content exactly (stats live in the Stats tab).
struct HomeView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            TimeSideView(appState: appState, compact: false)
            Divider().frame(height: 150).overlay(DesignTokens.cardBorder)
            SpotifyNowPlayingView(appState: appState, compact: false)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
    }
}

// MARK: - Content-fit helpers

struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Scroll view whose height fits its content, up to a cap; beyond the
/// cap the content scrolls internally and the panel never grows taller.
struct FittingScroll<Content: View>: View {
    var maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var measured: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .background(GeometryReader { geo in
                    Color.clear.preference(key: ContentHeightKey.self,
                                           value: geo.size.height)
                })
        }
        .frame(height: measured > 0 ? min(measured, maxHeight) : nil)
        .onPreferenceChange(ContentHeightKey.self) { measured = $0 }
    }
}

// MARK: - Clock formatting

enum ClockFormat {
    static func uses24Hour(settings: SettingsStore) -> Bool {
        switch settings.clockFormat {
        case "24": return true
        case "12": return false
        default:
            let format = DateFormatter.dateFormat(
                fromTemplate: "j", options: 0, locale: .current) ?? "h"
            return !format.contains("a")
        }
    }

    static func time(_ date: Date, settings: SettingsStore, compact: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if uses24Hour(settings: settings) {
            f.dateFormat = compact ? "HH:mm" : "HH:mm"
        } else {
            f.dateFormat = "h:mm"
        }
        return f.string(from: date)
    }

    static func amPm(_ date: Date, settings: SettingsStore) -> String? {
        guard !uses24Hour(settings: settings) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "a"
        return f.string(from: date)
    }

    static func seconds(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "ss"
        return f.string(from: date)
    }

    static func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM"
        return f.string(from: date)
    }

    static func date(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEEE, d MMMM yyyy"
        return f.string(from: date)
    }
}
