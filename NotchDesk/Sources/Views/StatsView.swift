import SwiftUI

/// Advanced, detailed system stats.
struct StatsView: View {
    // Metrics + settings observed: observing AppState
    // re-rendered the whole stats list on any app-state
    // publish. Settings is observed so the per-core toggle
    // takes effect immediately, without a tab switch (the old
    // captured Bool only refreshed when the tab was recreated).
    @ObservedObject var metrics: SystemMetricsService
    @ObservedObject var settings: SettingsStore

    init(appState: AppState) {
        self.metrics = appState.metrics
        self.settings = appState.settings
    }

    var body: some View {
        let m = metrics.metrics
        PanelScroll {
            // Lazy: cards below the fold are not built/laid out
            // until scrolled to (fixed panel height means no
            // content measurement depends on them).
            LazyVStack(alignment: .leading, spacing: 12) {
                cpuCard(m)
                memoryCard(m)
                HStack(alignment: .top, spacing: 12) {
                    batteryCard(m)
                    VStack(spacing: 12) {
                        diskCard(m)
                        networkCard(m)
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: CPU

    private func cpuCard(_ m: SystemMetricsService.Metrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("CPU Usage", value: StatsFormat.percent(m.cpuPercent))
            bar(m.cpuPercent)
            HStack(spacing: 16) {
                detail("User", StatsFormat.percent(m.cpuUserPercent))
                detail("System", StatsFormat.percent(m.cpuSystemPercent))
                detail("Idle", StatsFormat.percent(m.cpuIdlePercent))
                detail("Cores", m.coreCount > 0 ? "\(m.coreCount)" : "—")
            }
            if settings.showPerCore, !m.perCorePercent.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)],
                          alignment: .leading, spacing: 8) {
                    ForEach(Array(m.perCorePercent.enumerated()), id: \.offset) { index, value in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Core \(index + 1) · \(StatsFormat.percent(value))")
                                .font(.system(size: 10, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DesignTokens.tertiaryText)
                            bar(value, height: 5)
                        }
                    }
                }
            }
        }
        .padding(14)
        .card()
    }

    // MARK: Memory

    private func memoryCard(_ m: SystemMetricsService.Metrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("RAM Usage",
                         value: "\(StatsFormat.gb(m.memoryUsedGB)) / \(StatsFormat.gb(m.memoryTotalGB))")
            bar(percentOf(m.memoryUsedGB, m.memoryTotalGB))
            HStack(spacing: 16) {
                detail("App", StatsFormat.gb(m.memoryAppGB))
                detail("Wired", StatsFormat.gb(m.memoryWiredGB))
                detail("Compressed", StatsFormat.gb(m.memoryCompressedGB))
                detail("Cached", StatsFormat.gb(m.memoryCachedGB))
            }
            HStack(spacing: 16) {
                detail("Free", StatsFormat.gb(m.memoryFreeGB))
                detail("Active", StatsFormat.gb(m.memoryActiveGB))
                detail("Inactive", StatsFormat.gb(m.memoryInactiveGB))
                detail("Pressure", m.memoryPressure ?? "—")
            }
            HStack(spacing: 16) {
                detail("Swap used", StatsFormat.gb(m.swapUsedGB))
                detail("Swap allocated", StatsFormat.gb(m.swapTotalGB))
            }
            // App/Wired/Compressed make up Used; Cached, Free,
            // Active and Inactive overlap those figures (the
            // kernel counts the same pages in several buckets),
            // so the rows must not be added together.
            Text("App + Wired + Compressed = Used. Cached, Free, Active and Inactive overlap — don't add them to Used.")
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.tertiaryText)
        }
        .padding(14)
        .card()
    }

    // MARK: Battery

    private func batteryCard(_ m: SystemMetricsService.Metrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Battery Usage", value: StatsFormat.percent(m.batteryPercent))
            if m.batteryPercent == nil {
                Text("No battery on this Mac.")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignTokens.secondaryText)
            } else {
                bar(m.batteryPercent)
                detail("State", batteryState(m))
                if let minutes = m.batteryMinutesRemaining {
                    detail(m.batteryCharging == true ? "Until full" : "Remaining",
                           StatsFormat.minutes(minutes))
                }
                if let health = m.batteryHealth { detail("Health", health) }
                if let cycles = m.batteryCycles { detail("Cycles", "\(cycles)") }
                if let full = m.batteryFullCapacity, let design = m.batteryDesignCapacity,
                   design > 0 {
                    detail("Capacity", "\(full) / \(design) mAh")
                    detail("Vs design (raw)",
                           "\(Int(min(999, max(0, Double(full) / Double(design) * 100)).rounded()))%")
                }
                if let temp = m.batteryTemperatureC {
                    detail("Temperature", String(format: "%.1f °C", temp))
                }
                if let watts = m.adapterWatts, m.batteryOnAC == true {
                    detail("Adapter", "\(watts) W")
                }
            }
            slowLabel(m)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func batteryState(_ m: SystemMetricsService.Metrics) -> String {
        if m.batteryCharged == true { return "Fully charged" }
        if m.batteryCharging == true { return "Charging" }
        if m.batteryOnAC == true { return "On AC, not charging" }
        return "On battery"
    }

    // MARK: Disk + network

    private func diskCard(_ m: SystemMetricsService.Metrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Storage",
                         value: "\(StatsFormat.gb(m.diskUsedGB)) / \(StatsFormat.gb(m.diskTotalGB))")
            bar(percentOf(m.diskUsedGB, m.diskTotalGB))
            HStack(spacing: 16) {
                detail("Available", StatsFormat.gb(m.diskFreeGB))
                detail("Purgeable", StatsFormat.gb(m.diskPurgeableGB))
            }
            slowLabel(m)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func networkCard(_ m: SystemMetricsService.Metrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Network Speed", value: "")
            HStack(spacing: 16) {
                detail("Download", "↓ \(StatsFormat.rate(kbps: m.networkDownKBps))")
                detail("Upload", "↑ \(StatsFormat.rate(kbps: m.networkUpKBps))")
            }
            HStack(spacing: 16) {
                detail("Interface", m.networkInterface ?? "—")
                detail("IP address", m.networkIP ?? "—")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// Battery/disk/interface refresh about every 15 seconds
    /// (wall-clock), slower than CPU/RAM/network: label the
    /// read time so the card never implies second-fresh data.
    @ViewBuilder
    private func slowLabel(_ m: SystemMetricsService.Metrics) -> some View {
        if let updated = m.slowUpdatedAt {
            Text("Updated \(updated.formatted(date: .omitted, time: .standard)) · refreshes about every 15s")
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.tertiaryText)
        }
    }

    // MARK: Pieces

    private func percentOf(_ part: Double?, _ total: Double?) -> Double? {
        guard let part, let total, part.isFinite, total > 0 else { return nil }
        return min(100, max(0, part / total * 100))
    }

    private func sectionTitle(_ title: String, value: String) -> some View {
        HStack {
            // Exact casing as named ("CPU Usage", "RAM Usage",
            // "Battery Usage", "Storage", "Network Speed") —
            // no uppercased() transform.
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DesignTokens.tertiaryText)
            Spacer()
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
        }
    }

    private func bar(_ percent: Double?, height: CGFloat = 7) -> some View {
        // Scale transform instead of GeometryReader: no layout pass
        // per bar (there are ~15) on every metrics publish/scroll frame.
        let clamped = (percent?.isFinite == true)
            ? min(100, max(0, percent ?? 0)) : 0
        return Capsule().fill(Color(red: 0.20, green: 0.20, blue: 0.21))
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(barColor(percent))
                    .scaleEffect(x: CGFloat(clamped) / 100,
                                 y: 1, anchor: .leading)
            }
            .frame(height: height)
    }

    private func barColor(_ percent: Double?) -> Color {
        guard let percent, percent.isFinite else { return .white.opacity(0.25) }
        if percent >= 90 { return .red }
        if percent >= 70 { return .orange }
        return DesignTokens.spotifyGreen
    }
}
