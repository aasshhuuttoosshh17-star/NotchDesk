import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Root view: invisible collapsed trigger, hover peek, or expanded
/// panel. Dark throughout.
struct NotchPanelView: View {
    // Only appState: observing media/settings here re-rendered the
    // whole panel on every Spotify poll. Child views observe what
    // they actually display.
    @ObservedObject var appState: AppState

    var body: some View {
        Group {
            switch appState.panelState {
            case .collapsed: PillView(appState: appState)
            case .hover: HoverView(appState: appState).modifier(reveal)
            case .expanded: ExpandedView(appState: appState).modifier(reveal)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .preferredColorScheme(.dark)
    }

    /// Transform reveal from the notch: scale + opacity only, so
    /// the GPU composites it without relayout or glass-blur
    /// recompute per frame (the old window-frame animation did
    /// both, every frame).
    private var reveal: RevealModifier {
        RevealModifier(shown: appState.contentShown)
    }
}

struct RevealModifier: ViewModifier {
    var shown: Bool
    func body(content: Content) -> some View {
        // Reduce Motion: opacity only, no scale transform.
        let scale: CGFloat = DesignTokens.reduceMotion ? 1 : (shown ? 1 : 0.72)
        let scaleY: CGFloat = DesignTokens.reduceMotion ? 1 : (shown ? 1 : 0.45)
        content
            .scaleEffect(x: scale, y: scaleY, anchor: .top)
            .opacity(shown ? 1 : 0)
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
            // Invisible on screen, but a real, labelled
            // button for VoiceOver — not a mystery element
            // floating over the notch.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("NotchDesk")
            .accessibilityHint("Opens the panel")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { appState.expandPanel() }
    }
}

// MARK: - Hover peek: time (left) + Spotify (right) + down-arrow

/// The only thing hover shows. The full panel opens only from the
/// down-arrow (or hotkey/menu).
struct HoverView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                TimeSideView(appState: appState, compact: true)
                Divider().frame(height: 104).overlay(DesignTokens.cardBorder)
                SpotifyNowPlayingView(appState: appState, compact: true)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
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
            .accessibilityLabel("Open NotchDesk")
        }
        // Fixed at final size from the first frame: no relayout
        // during the reveal transform.
        .frame(width: appState.hoverPanelSize.width - 2,
               height: appState.hoverPanelSize.height - 2)
        .panelBackground(appearance: appState.settings.appearance,
                         cornerRadius: DesignTokens.panelCornerRadius)
        .padding(1)
        // No onAppear refresh: showHover/expand already refresh once.
        // (Two extra AppleScript runs per hover hitched the animation.)
    }
}

/// Time + date, one line, never wrapping. Used by hover (compact,
/// weather below) and Home (large, favourite apps below).
struct TimeSideView: View {
    @ObservedObject var appState: AppState
    var compact: Bool
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        // No AM/PM: the freed width goes to a larger, heavier time,
        // centred in its zone so the block balances the artwork
        // opposite it instead of hugging the left edge with dead
        // space on the right. Date centred under the time.
        VStack(alignment: .center, spacing: compact ? 4 : 6) {
            Text(ClockFormat.time(now, settings: appState.settings, compact: true))
                .font(.system(size: compact ? 50 : 56, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .tracking(compact ? -0.5 : -1)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
            if appState.settings.showDate {
                Text(compact ? ClockFormat.shortDate(now) : ClockFormat.date(now))
                    .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
                    .tracking(0.2)
                    .foregroundStyle(DesignTokens.secondaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            // Hover: weather under the date. Home: favourite app
            // logos under the date instead. Nothing else either way.
            if compact {
                if appState.settings.showWeather {
                    WeatherLineView(weather: appState.weather)
                }
            } else if appState.settings.showLauncher {
                FavouriteAppsView(settings: appState.settings)
                    .padding(.top, 6)
            }
        }
        // At the 540 panel width the Home time zone gives
        // back 8pt so the Spotify transport row fits beside
        // it (see SpotifyNowPlayingView's narrow metrics).
        .frame(width: compact ? 150
               : (appState.expandedPanelSize.width <= 545 ? 168 : 176),
               alignment: .center)
        .onReceive(timer) { tick in
            // Display has no seconds: re-render only when the
            // displayed minute flips. Hour/day are compared
            // too, with the autoupdating calendar, so a
            // time-zone change (travel, DST) that keeps the
            // minute but moves the hour still refreshes.
            let calendar = Calendar.autoupdatingCurrent
            let shown = calendar.dateComponents(
                [.day, .hour, .minute], from: now)
            let current = calendar.dateComponents(
                [.day, .hour, .minute], from: tick)
            if shown != current {
                now = tick
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .NSSystemTimeZoneDidChange)) { _ in
            now = Date()
        }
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

    /// Home at the 540 panel width, measured: inner width
    /// 538, Home padding 14×2 (narrow) leaves 510; time zone
    /// 168 + spacing/divider/spacing 33 leaves 309 for
    /// Spotify. Artwork 94 + spacing 12 leaves 203 for the
    /// title/transport column; three 42pt transport buttons
    /// + 12pt spacing = 150, comfortably inside it. At the
    /// old metrics (104 artwork, 48pt buttons, 16 spacing,
    /// 18 padding, 176 time zone) the transport row alone
    /// needed 176pt in a 173pt column and clipped.
    private var isNarrowHome: Bool {
        !compact && appState.expandedPanelSize.width <= 545
    }
    private var artworkSize: CGFloat {
        compact ? 78 : (isNarrowHome ? 94 : 104)
    }
    private var transportWidth: CGFloat {
        compact ? 30 : (isNarrowHome ? 42 : 48)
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
        .onAppear {
            // Keep the artwork fetch gate in sync with the
            // setting before the refresh-on-show query lands.
            media.setShowArtwork(appState.settings.showArtwork)
            media.setKeepLastSong(appState.settings.keepLastSong)
        }
        .onChange(of: appState.settings.showArtwork) { _, enabled in
            media.setShowArtwork(enabled)
        }
        .onChange(of: appState.settings.keepLastSong) { _, enabled in
            media.setKeepLastSong(enabled)
        }
        // A scrub belongs to the track it started on: a track
        // change (or live <-> remembered flip) mid-drag must
        // not leave the seek bar pinned to a stale position
        // for the new song.
        .onChange(of: media.track?.id) { _, _ in seeking = nil }
        .onChange(of: media.isShowingLastTrack) { _, _ in
            seeking = nil
        }
        .onDisappear { seeking = nil }
        .onReceive(timer) { tick in
            // Only re-render while progress actually moves.
            if media.track?.isPlaying == true || seeking != nil {
                now = tick
            }
        }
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
                artwork(size: compact ? 78 : (isNarrowHome ? 88 : 96))
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.spotifyRunning ? "Nothing playing" : "Spotify isn't running")
                        .font(.system(size: compact ? 13 : 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let error = media.lastError {
                        Text(error)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    } else {
                        Text("Press play to start")
                            .font(.system(size: 11))
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                }
                Spacer(minLength: 0)
                if media.isLaunchingSpotify {
                    ProgressView()
                        .controlSize(compact ? .small : .regular)
                        .frame(width: transportWidth,
                               height: compact ? 34 : 44)
                } else {
                    transportButton("play.fill", size: compact ? 18 : 24) {
                        media.togglePlayPause()
                    }
                }
            }
        }
    }

    private func trackView(_ track: MediaService.Track) -> some View {
        let position = seeking ?? MediaService.interpolatedPosition(of: track, now: now)
        return VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            HStack(alignment: .center,
                   spacing: compact ? 14 : (isNarrowHome ? 12 : 16)) {
                artwork(size: artworkSize)
                VStack(alignment: .leading, spacing: compact ? 8 : 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: compact ? 16 : 19, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if media.permission == .denied
                            || media.status == .permissionDenied {
                            // Permission loss with a (stale) live
                            // track on screen must be visible
                            // here, not only in the empty state.
                            Button {
                                media.openAutomationSettings()
                            } label: {
                                Text("Spotify permission needed — tap to allow")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                        } else if let error = media.lastError {
                            // Live track too, not just the
                            // remembered song: a failed command
                            // or launch is shown where it happened.
                            Text(error)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        } else {
                            Text(track.artist)
                                .font(.system(size: compact ? 12.5 : 14, weight: .medium))
                                .foregroundStyle(DesignTokens.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if !compact && !track.album.isEmpty {
                            Text(track.album)
                                .font(.system(size: 12))
                                .foregroundStyle(DesignTokens.tertiaryText)
                                .lineLimit(1)
                        }
                    }
                    HStack(spacing: compact ? 10
                           : (isNarrowHome ? 12 : 16)) {
                        transportButton("backward.fill", size: compact ? 17 : 20,
                                        dimmed: media.isLaunchingSpotify) { media.previous() }
                        if media.isLaunchingSpotify {
                            ProgressView()
                                .controlSize(compact ? .small : .regular)
                                .frame(width: transportWidth,
                                       height: compact ? 34 : 44)
                        } else {
                            transportButton(track.isPlaying ? "pause.fill" : "play.fill",
                                            size: compact ? 24 : 30) {
                                media.togglePlayPause()
                            }
                        }
                        transportButton("forward.fill", size: compact ? 17 : 20,
                                        dimmed: media.isLaunchingSpotify) { media.next() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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
                // Frozen at the remembered position while
                // Spotify is quit; play resumes from there.
                .disabled(media.isShowingLastTrack)
                .opacity(media.isShowingLastTrack ? 0.55 : 1)
                Text(StatsFormat.trackTime(track.durationSeconds))
            }
            .font(.system(size: 10, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(DesignTokens.tertiaryText)
        }
    }

    private func artwork(size: CGFloat) -> some View {
        Group {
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
        // Decorative: title/artist text carries the meaning.
        .accessibilityHidden(true)
    }

    private func transportButton(_ icon: String, size: CGFloat,
                                 dimmed: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: transportWidth, height: compact ? 34 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.transportLabel(for: icon))
        // While Spotify is launching, prev/next are inert
        // (the service guards them): show that instead of
        // looking tappable and doing nothing.
        .disabled(dimmed)
        .opacity(dimmed ? 0.35 : 1)
    }

    private static func transportLabel(for icon: String) -> String {
        switch icon {
        case "backward.fill": return "Previous track"
        case "forward.fill": return "Next track"
        case "pause.fill": return "Pause"
        default: return "Play"
        }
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
            let safeDuration = duration.isFinite && duration > 0
                ? duration : 1
            let safePosition = position.isFinite ? position : 0
            let fraction = min(max(safePosition / safeDuration, 0), 1)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seek")
        .accessibilityValue(
            "\(StatsFormat.trackTime(min(max(position, 0), duration))) of \(StatsFormat.trackTime(duration))")
        .accessibilityAdjustableAction { direction in
            // VoiceOver increment/decrement: 5-second steps,
            // committed immediately like a drag release.
            let step: Double = direction == .increment ? 5 : -5
            let target = min(max(position + step, 0), duration)
            onScrub(target)
            onCommit(target)
        }
    }

    private func clamped(_ x: CGFloat, width: CGFloat) -> Double {
        guard width > 0, x.isFinite,
              duration.isFinite, duration > 0 else { return 0 }
        let target = Double(x / width) * duration
        guard target.isFinite else { return 0 }
        return min(max(target, 0), duration)
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var appState: AppState
    /// A file/image drag is over the expanded panel on a tab
    /// other than Shelf or Starvii: show the drop highlight.
    /// Both of those tabs have their own onDrop + highlight
    /// (Shelf saves the file; Starvii attaches it to the
    /// chat) and are excluded here, so a drop is never
    /// handled twice.
    @State private var shelfDropTargeted = false
    /// Tab under the cursor, for hover feedback in the header.
    @State private var hoveredTab: PanelTab?
    @State private var shelfToastIsFailure = false
    @State private var shelfToastClearWork: DispatchWorkItem?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(DesignTokens.cardBorder)
            Group {
                switch appState.tab {
                case .home: HomeView(appState: appState)
                case .starvii: StarviiView(appState: appState)
                case .clips: ClipsView(appState: appState)
                case .battery: BatteryView(appState: appState)
                case .shelf: ShelfView(appState: appState)
                case .stats: StatsView(appState: appState)
                case .settings: SettingsPanelView(appState: appState)
                }
            }
            // Every tab gets exactly the same content height:
            // shorter tabs flex/centre inside it, longer tabs
            // scroll inside it. No per-tab resizing, ever.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Drop-to-Shelf from any tab except Shelf and Starvii:
        // dragging a file, screenshot or recording over the
        // open panel highlights the whole panel; dropping saves
        // to the Shelf WITHOUT switching tabs, with a brief
        // toast as confirmation. Dragging away clears the
        // highlight. Starvii is excluded because dropping
        // there attaches the file to the chat instead. Only
        // file/image drags target this — text drags still go
        // to the Clipboard input, and controls never see the drag.
        .overlay {
            if shelfDropTargeted, appState.tab != .shelf,
               appState.tab != .starvii {
                shelfDropHighlight
            }
        }
        .overlay(alignment: .bottom) { shelfToastView }
        .animation(DesignTokens.microAnimation(duration: 0.15),
                   value: shelfDropTargeted)
        .animation(DesignTokens.microAnimation(duration: 0.18),
                   value: appState.shelfToast)
        // Fixed at the final panel size from the first frame, so
        // content never reflows or clips during the reveal.
        .frame(width: appState.expandedPanelSize.width - 2, // minus .padding(1) below
               height: appState.expandedPanelSize.height - 2)
        .panelBackground(appearance: appState.settings.appearance,
                         cornerRadius: DesignTokens.panelCornerRadius)
        .padding(1)
        .modifier(ShelfDropModifier(
            enabled: appState.tab != .shelf && appState.tab != .starvii,
            isTargeted: $shelfDropTargeted,
            perform: handleShelfDrop))
    }

    private var shelfDropHighlight: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.black.opacity(0.55))
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(DesignTokens.spotifyGreen,
                              style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            VStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(DesignTokens.spotifyGreen)
                Text("Drop to save to Shelf")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .padding(6)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    @ViewBuilder
    private var shelfToastView: some View {
        if let toast = appState.shelfToast {
            HStack(spacing: 7) {
                            Image(systemName: shelfToastIsFailure
                      ? "exclamationmark.circle.fill"
                      : "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(shelfToastIsFailure
                                     ? Color.orange
                                     : DesignTokens.spotifyGreen)
                Text(toast)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(DesignTokens.cardFill))
            .overlay(Capsule().strokeBorder(DesignTokens.cardBorder,
                                            lineWidth: 1))
            .padding(.bottom, 14)
            .allowsHitTesting(false)
            .transition(DesignTokens.reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .move(edge: .bottom)))
        }
    }

    /// Drop on a non-Shelf tab: load every file/image, save to
    /// the Shelf, stay on the current tab. The toast appears
    /// only after the service reports the real added/failed
    /// counts — never optimistically at drop time, and
    /// failures (folders, unreadable providers, copy errors)
    /// are shown as failures, not hidden.
    private func handleShelfDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        let imageProviders = providers.filter {
            !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !fileProviders.isEmpty || !imageProviders.isEmpty else {
            return false
        }
        let shelf = appState.shelf
        let group = DispatchGroup()
        // Completions land on arbitrary queues; collection is
        // main-queue-only, boxed so Swift 6 concurrency is happy.
        final class Collector: @unchecked Sendable {
            var urls: [URL] = []
            var images: [Data] = []
            var failures = 0
        }
        let collected = Collector()
        for provider in fileProviders {
            group.enter()
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil) { data, error in
                var url: URL?
                if error == nil {
                    if let data = data as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let direct = data as? URL {
                        url = direct
                    }
                }
                DispatchQueue.main.async {
                    if let url, url.isFileURL {
                        collected.urls.append(url)
                    } else {
                        collected.failures += 1
                    }
                    group.leave()
                }
            }
        }
        for provider in imageProviders {
            group.enter()
            provider.loadDataRepresentation(
                forTypeIdentifier: UTType.png.identifier) { data, error in
                DispatchQueue.main.async {
                    if error == nil, let data, !data.isEmpty {
                        collected.images.append(data)
                    } else {
                        collected.failures += 1
                    }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            // Folders can't be shelved (the service copies
            // files); count them as failures so the toast is
            // honest instead of silently ignoring them.
            var files: [URL] = []
            var failures = collected.failures
            for url in collected.urls {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(
                    atPath: url.path, isDirectory: &isDirectory),
                   !isDirectory.boolValue {
                    files.append(url)
                } else {
                    failures += 1
                }
            }
            shelf.add(fileURLs: files, imageDatas: collected.images,
                      preFailed: failures) { result in
                showShelfDropToast(result)
            }
        }
        return true
    }

    /// Toast from the service's real result, shown only once
    /// the copies have finished; owns the auto-clear here.
    private func showShelfDropToast(_ result: FileShelfService.AddResult) {
        let text: String
        let failure: Bool
        if result.added == 0, result.cancelled > 0 {
            text = "Shelf was cleared — drop wasn't saved"
            failure = true
        } else if !result.metadataSaved {
            text = "Saved to Shelf, but the list couldn't be saved"
            failure = true
        } else if result.added > 0, result.failed == 0 {
            text = result.added == 1
                ? "Saved to Shelf"
                : "Saved \(result.added) files to Shelf"
            failure = false
        } else if result.added > 0 {
            text = "Saved \(result.added) to Shelf · \(result.failed) couldn't be added"
            failure = true
        } else {
            text = result.failed == 1
                ? "Couldn't save to Shelf"
                : "Couldn't save \(result.failed) files to Shelf"
            failure = true
        }
        shelfToastIsFailure = failure
        appState.shelfToast = text
        shelfToastClearWork?.cancel()
        let appState = self.appState
        let work = DispatchWorkItem { appState.shelfToast = nil }
        shelfToastClearWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (failure ? 3 : 1.8), execute: work)
    }

    private var header: some View {
        // Seven categories spread evenly across the full
        // header width: a flexible spacer after every tab
        // (including Settings, before the close chevron)
        // divides the slack into seven equal gaps, so the
        // spacing is balanced at every panel width instead
        // of the tabs packing left with one big empty gap
        // before the chevron.
        //
        // Measured at 540: inner width 538, header padding
        // 10×2 and the 28pt chevron leave 490 for pills +
        // seven spacers. Full-size pills (14 icon + 4
        // spacing + ~256 of 11.5pt labels + 12 padding)
        // total ~466, leaving ~24 of slack — barely 3pt a
        // gap, and any label measuring wider clips. So at
        // 540 the pills shrink slightly (12 icon, 3 spacing,
        // 11pt labels, 5 padding, 8 header padding, 24
        // chevron), freeing ~50pt for ~10pt even gaps. 560
        // and 600 keep the original metrics untouched.
        let narrow = appState.expandedPanelSize.width <= 545
        return HStack(spacing: 0) {
            ForEach(PanelTab.allCases, id: \.self) { tab in
                Button {
                    // A modal alert/picker owns its tab.
                    guard !appState.modalPinned
                            || tab == appState.tab else { return }
                    appState.tab = tab
                } label: {
                    HStack(spacing: narrow ? 3 : 4) {
                        // Every icon sits in the same 14×14 box
                        // so labels start on one line and the
                        // Starvii star matches the SF symbols
                        // optically instead of floating larger.
                        Group {
                            if tab == .starvii {
                                Image("StarviiLogo")
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                            } else {
                                Image(systemName: tab.icon)
                                    .font(.system(size: narrow ? 9.5 : 10.5,
                                                  weight: .semibold))
                            }
                        }
                        .frame(width: narrow ? 12 : 14,
                               height: narrow ? 12 : 14)
                        Text(tab.rawValue)
                            .font(.system(size: narrow ? 11 : 11.5,
                                          weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true,
                                       vertical: false)
                    }
                    .padding(.horizontal, narrow ? 5 : 6)
                    .frame(height: 26)
                    .background(Capsule().fill(
                        appState.tab == tab
                            ? Color.white.opacity(0.16)
                            : hoveredTab == tab
                                ? Color.white.opacity(0.08)
                                : Color.clear))
                    .foregroundStyle(appState.tab == tab
                                     || hoveredTab == tab
                                     ? .white
                                     : DesignTokens.secondaryText)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.rawValue)
                .accessibilityAddTraits(
                    appState.tab == tab ? [.isSelected] : [])
                .onHover { inside in
                    hoveredTab = inside ? tab : nil
                }
                Spacer(minLength: 2)
            }
            Button {
                appState.collapsePanel()
            } label: {
                Image(systemName: "chevron.compact.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .frame(width: narrow ? 24 : 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close NotchDesk")
        }
        .padding(.horizontal, narrow ? 8 : 10)
        .padding(.vertical, 10)
        .animation(DesignTokens.microAnimation(duration: 0.12),
                   value: hoveredTab)
        .animation(DesignTokens.microAnimation(duration: 0.12),
                   value: appState.tab)
    }
}

/// Whole-panel file/image drop target, active on every expanded
/// tab except Shelf and Starvii (which have their own).
/// Conditional attachment rather than a perform-time check, so
/// those tabs' drops are never double-handled or
/// double-highlighted.
struct ShelfDropModifier: ViewModifier {
    var enabled: Bool
    @Binding var isTargeted: Bool
    var perform: ([NSItemProvider]) -> Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onDrop(of: [.fileURL, .image],
                           isTargeted: $isTargeted,
                           perform: perform)
        } else {
            content
        }
    }
}

// MARK: - Home: time (left) + Spotify (right), nothing else

/// Time + Spotify, larger than hover, with favourite apps under
/// the date (weather lives in the hover peek) and live synced
/// lyrics in the full-width space below the seek slider
/// (Home only — hover never shows
/// lyrics). This tab defines the fixed expanded height (305).
struct HomeView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 16) {
                TimeSideView(appState: appState, compact: false)
                Divider().frame(height: 150).overlay(DesignTokens.cardBorder)
                SpotifyNowPlayingView(appState: appState, compact: false)
            }
            Divider().overlay(DesignTokens.cardBorder)
            // The lyrics space is always present at the same size,
            // so Home is the same height with lyrics off or with
            // nothing playing — the state is shown honestly inside it.
            if appState.settings.showLyrics {
                LyricsView(appState: appState)
            } else {
                Text("Lyrics off")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.tertiaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 70)
            }
        }
        // 14 at the 540 width (transport-row fit, measured
        // in SpotifyNowPlayingView); 18 otherwise.
        .padding(.horizontal,
                 appState.expandedPanelSize.width <= 545 ? 14 : 18)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            appState.lyrics.setActive(appState.settings.showLyrics)
        }
    }
}

// MARK: - Panel scroll

/// Scroll area inside the fixed-height expanded panel: it fills
/// whatever height the tab is given and longer content scrolls
/// inside it. No measurement machinery — the panel height never
/// changes, so there is nothing to fit. (The old content-fit
/// measurement inside scroll content also made Stats/Settings
/// scrolling laggy.)
struct PanelScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            content
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Clock formatting

enum ClockFormat {
    // Formatters are expensive to allocate; create once, reuse forever.
    // (Previously 2-3 fresh DateFormatters per clock tick.)
    // autoupdatingCurrent time zone/locale on every cached
    // formatter: a plain DateFormatter snapshots the zone at
    // creation, so the clock would keep the old zone after
    // travel/DST until relaunch.
    private static let time12: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "h:mm"
        return f
    }()
    private static let time24: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "EEE d MMM"
        return f
    }()
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "EEE, d MMMM yyyy"
        return f
    }()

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
        uses24Hour(settings: settings)
            ? time24.string(from: date)
            : time12.string(from: date)
    }

    static func shortDate(_ date: Date) -> String {
        shortDateFormatter.string(from: date)
    }

    static func date(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}
