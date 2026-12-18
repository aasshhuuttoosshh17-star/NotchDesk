import AppKit
import SwiftUI

/// Root view: collapsed pill or expanded panel. Dark throughout.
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

// MARK: - Collapsed pill

struct PillView: View {
    @ObservedObject var appState: AppState
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Button {
            appState.showHover()
        } label: {
            Text(ClockFormat.time(now, settings: appState.settings, compact: true))
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.pillCornerRadius,
                                               style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.pillCornerRadius, style: .continuous)
                .fill(Color.black))
        .onReceive(timer) { now = $0 }
        .help("Hover for time and Spotify")
    }
}

// MARK: - Hover peek: time (left) + Spotify (right) + down-arrow

/// The only thing hover shows. The full panel opens only from the
/// down-arrow (or hotkey/menu).
struct HoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var media: MediaService
    @State private var now = Date()
    @State private var seeking: Double?
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init(appState: AppState) {
        self.appState = appState
        self.media = appState.media
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                timeSide
                Divider().frame(height: 74).overlay(DesignTokens.cardBorder)
                spotifySide
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .frame(maxHeight: .infinity)
            Button {
                appState.expandPanel()
            } label: {
                Image(systemName: "chevron.compact.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open NotchDesk")
        }
        .panelBackground(appearance: appState.settings.appearance,
                         cornerRadius: DesignTokens.panelCornerRadius)
        .padding(1)
        .onReceive(timer) { now = $0 }
        .onAppear { media.refresh() }
    }

    private var timeSide: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(ClockFormat.time(now, settings: appState.settings, compact: true))
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                if let ampm = ClockFormat.amPm(now, settings: appState.settings) {
                    Text(ampm)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
            }
            Text(ClockFormat.shortDate(now))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(1)
        }
        .frame(width: 96, alignment: .leading)
    }

    @ViewBuilder
    private var spotifySide: some View {
        if let track = media.track {
            trackSide(track)
        } else if media.permission == .denied {
            VStack(alignment: .leading, spacing: 4) {
                Text("Spotify permission needed")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Button("Open Automation Settings") { media.openAutomationSettings() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesignTokens.spotifyGreen)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !media.spotifyInstalled && !media.spotifyRunning {
            Text("Spotify isn't installed")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DesignTokens.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 10) {
                artwork(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.spotifyRunning ? "Nothing playing" : "Spotify isn't running")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("Press play to start")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                Spacer(minLength: 0)
                transportButton("play.fill", size: 18) { media.togglePlayPause() }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func trackSide(_ track: MediaService.Track) -> some View {
        let position = seeking ?? MediaService.interpolatedPosition(of: track, now: now)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                artwork(size: 44)
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                transportButton("backward.fill", size: 14) { media.previous() }
                transportButton(track.isPlaying ? "pause.fill" : "play.fill", size: 19) {
                    media.togglePlayPause()
                }
                transportButton("forward.fill", size: 14) { media.next() }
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
        }
        .frame(maxWidth: .infinity)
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
                    .font(.system(size: 16))
                    .foregroundStyle(DesignTokens.spotifyGreen))
        }
    }

    private func transportButton(_ icon: String, size: CGFloat,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                case .overview: OverviewView(appState: appState)
                case .clips: ClipsView(appState: appState)
                case .stats: StatsView(appState: appState)
                case .settings: SettingsPanelView(appState: appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

// MARK: - Overview: big clock + Spotify + headline stats

struct OverviewView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var metrics: SystemMetricsService
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(appState: AppState) {
        self.appState = appState
        self.metrics = appState.metrics
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                clock
                SpotifyCard(appState: appState)
                headlineStats
            }
            .padding(16)
        }
        .onReceive(timer) { now = $0 }
    }

    private var clock: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(ClockFormat.time(now, settings: appState.settings))
                    .font(.system(size: 48, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .tracking(-1.2)
                    .foregroundStyle(.white)
                if let ampm = ClockFormat.amPm(now, settings: appState.settings) {
                    Text(ampm)
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                if appState.settings.showSeconds {
                    Text(ClockFormat.seconds(now))
                        .font(.system(size: 26, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.tertiaryText)
                }
            }
            if appState.settings.showDate {
                Text(ClockFormat.date(now))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
        }
    }

    private var headlineStats: some View {
        let m = metrics.metrics
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                   GridItem(.flexible(), spacing: 10)], spacing: 10) {
            statTile("CPU", StatsFormat.percent(m.cpuPercent),
                     m.perCorePercent.isEmpty ? "\(m.coreCount) cores" : "\(m.coreCount) cores")
            statTile("Memory",
                     "\(StatsFormat.gb(m.memoryUsedGB))",
                     "of \(StatsFormat.gb(m.memoryTotalGB)) · \(StatsFormat.gb(m.memoryFreeGB)) free")
            statTile("Battery", StatsFormat.percent(m.batteryPercent),
                     batteryDetail(m))
            statTile("Disk", StatsFormat.gb(m.diskFreeGB),
                     "free of \(StatsFormat.gb(m.diskTotalGB))")
        }
    }

    private func batteryDetail(_ m: SystemMetricsService.Metrics) -> String {
        if m.batteryCharged == true { return "fully charged" }
        if m.batteryCharging == true {
            return "charging · \(StatsFormat.minutes(m.batteryMinutesRemaining)) to full"
        }
        if m.batteryPercent == nil { return "no battery" }
        return "\(StatsFormat.minutes(m.batteryMinutesRemaining)) left"
    }

    private func statTile(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DesignTokens.tertiaryText)
            Text(value)
                .font(.system(size: 19, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(DesignTokens.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

// MARK: - Spotify card

struct SpotifyCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var media: MediaService
    @State private var now = Date()
    @State private var seeking: Double?
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init(appState: AppState) {
        self.appState = appState
        self.media = appState.media
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "music.note")
                    .foregroundStyle(DesignTokens.spotifyGreen)
                Text("SPOTIFY")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DesignTokens.tertiaryText)
                Spacer()
                if media.spotifyRunning {
                    Button("Open Spotify") { media.openSpotify() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
            }
            if !media.spotifyInstalled {
                Text("Spotify isn't installed on this Mac.")
                    .foregroundStyle(DesignTokens.secondaryText)
            } else if media.permission == .denied {
                VStack(alignment: .leading, spacing: 8) {
                    Text("NotchDesk needs permission to control Spotify.")
                        .foregroundStyle(.white)
                    Text("System Settings → Privacy & Security → Automation → NotchDesk → Spotify: on.")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.secondaryText)
                    Button("Open System Settings") { media.openAutomationSettings() }
                        .buttonStyle(.borderedProminent)
                }
            } else if let track = media.track {
                trackView(track)
            } else {
                HStack(spacing: 12) {
                    artworkPlaceholder
                    VStack(alignment: .leading, spacing: 3) {
                        Text(media.spotifyRunning ? "Nothing playing" : "Spotify isn't running")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                        Text("Press play to start Spotify.")
                            .font(.system(size: 12))
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                    Spacer()
                    transportButton("play.fill", size: 22) { media.togglePlayPause() }
                }
            }
            if let error = media.lastError, media.permission != .denied {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .card()
        .onReceive(timer) { now = $0 }
        .onAppear { media.refresh(); media.checkPermission() }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(0.08))
            .frame(width: 64, height: 64)
            .overlay(Image(systemName: "music.note")
                .font(.system(size: 24))
                .foregroundStyle(DesignTokens.tertiaryText))
    }

    private func trackView(_ track: MediaService.Track) -> some View {
        let position = seeking ?? MediaService.interpolatedPosition(of: track, now: now)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if appState.settings.showArtwork {
                    if let artwork = media.artwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        artworkPlaceholder
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(track.artist)
                        .font(.system(size: 13))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .lineLimit(1)
                    if !track.album.isEmpty {
                        Text(track.album)
                            .font(.system(size: 12))
                            .foregroundStyle(DesignTokens.tertiaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            VStack(spacing: 4) {
                Slider(value: Binding(
                    get: { position },
                    set: { seeking = $0 }),
                       in: 0...max(track.durationSeconds, 1),
                       onEditingChanged: { editing in
                           if !editing, let target = seeking {
                               media.seek(to: target)
                               seeking = nil
                           }
                       })
                .tint(DesignTokens.spotifyGreen)
                HStack {
                    Text(StatsFormat.trackTime(position))
                    Spacer()
                    Text(StatsFormat.trackTime(track.durationSeconds))
                }
                .font(.system(size: 11, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(DesignTokens.tertiaryText)
            }
            HStack(spacing: 18) {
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

    private func transportButton(_ icon: String, size: CGFloat,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 44)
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
