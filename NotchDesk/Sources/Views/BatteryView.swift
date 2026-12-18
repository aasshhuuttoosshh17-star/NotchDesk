import SwiftUI

/// Battery tab: this MacBook as a hero card with a detail strip
/// (time remaining, health, cycles, temperature, adapter — from
/// SystemMetrics, "—" when a value can't be read), then every
/// connected device that reports a battery (headphones, AirPods,
/// mouse, keyboard…). Organised to fill the fixed panel height:
/// with only the MacBook it still reads as a full section, and
/// with several devices the list scrolls inside the same height.
struct BatteryView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var battery: BatteryService

    init(appState: AppState) {
        self.appState = appState
        self.battery = appState.battery
    }

    private var mac: BatteryService.Device? {
        battery.devices.first(where: \.isInternal)
    }

    private var accessories: [BatteryService.Device] {
        battery.devices.filter { !$0.isInternal }
    }

    var body: some View {
        PanelScroll {
            VStack(alignment: .leading, spacing: 10) {
                if battery.devices.isEmpty {
                    emptyState
                } else {
                    if let mac {
                        hero(mac)
                        BatteryDetailStrip(metrics: appState.metrics)
                    }
                    devicesSection
                    Spacer(minLength: 0)
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity,
                   minHeight: DesignTokens.expandedContentHeight,
                   alignment: .top)
        }
        .task {
            // The service also refreshes instantly on IOPS change
            // notifications (connect/disconnect/level); this short
            // poll while the tab is visible is just a safety net.
            while !Task.isCancelled {
                battery.refresh()
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
    }

    // MARK: - MacBook hero

    private func hero(_ device: BatteryService.Device) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 14) {
                Image(systemName: device.icon)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(RoundedRectangle(cornerRadius: 12,
                                                 style: .continuous)
                        .fill(Color.white.opacity(0.08)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(device.isCharging ? "Charging" : "On battery")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if device.isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                    }
                    Text("\(device.percent)%")
                        .font(.system(size: 34, weight: .heavy,
                                      design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
            bar(percent: device.percent, charging: device.isCharging,
                height: 8)
        }
        .padding(13)
        .card()
    }

    // MARK: - Connected devices

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Connected devices")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                if !accessories.isEmpty {
                    Text("\(accessories.count)")
                        .font(.system(size: 11, weight: .bold,
                                      design: .rounded))
                        .foregroundStyle(DesignTokens.tertiaryText)
                }
                Spacer()
            }
            if accessories.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "headphones")
                        .font(.system(size: 15))
                        .foregroundStyle(DesignTokens.tertiaryText)
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 9,
                                                     style: .continuous)
                            .fill(Color.white.opacity(0.06)))
                    Text("No connected devices — Bluetooth headphones and accessories will show up here.")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .card()
            } else {
                ForEach(accessories) { device in
                    row(device)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "battery.100percent")
                .font(.system(size: 30))
                .foregroundStyle(DesignTokens.tertiaryText)
            Text(battery.hasLoaded
                 ? "No battery devices found"
                 : "Checking batteries…")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text("Connect Bluetooth headphones or other devices and they'll show up here.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(DesignTokens.secondaryText)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity,
               minHeight: DesignTokens.expandedContentHeight - 26)
    }

    private func row(_ device: BatteryService.Device) -> some View {
        HStack(spacing: 12) {
            Image(systemName: device.icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9,
                                             style: .continuous)
                    .fill(Color.white.opacity(0.08)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if device.isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                    }
                    Spacer()
                    Text("\(device.percent)%")
                        .font(.system(size: 13, weight: .bold,
                                      design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                bar(percent: device.percent, charging: device.isCharging,
                    height: 6)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .card()
    }

    private func bar(percent: Int, charging: Bool,
                     height: CGFloat) -> some View {
        let fraction = min(max(Double(percent) / 100, 0), 1)
        let color: Color = charging
            ? DesignTokens.spotifyGreen
            : (percent <= 15 ? .red : (percent <= 35 ? .orange
                                       : DesignTokens.spotifyGreen))
        return Capsule()
            .fill(Color.white.opacity(0.14))
            .frame(height: height)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(color)
                    .scaleEffect(x: max(fraction, 0.02), y: 1,
                                 anchor: .leading)
            }
            .clipShape(Capsule())
    }
}

/// MacBook detail tiles. A leaf view observing SystemMetrics so
/// its ~1s publishes re-render only this strip, not the tab.
private struct BatteryDetailStrip: View {
    @ObservedObject var metrics: SystemMetricsService

    var body: some View {
        let m = metrics.metrics
        HStack(spacing: 8) {
            tile(m.batteryCharging == true ? "Until full" : "Remaining",
                 minutesText(m.batteryMinutesRemaining))
            tile("Health", healthText(m))
            tile("Cycles", m.batteryCycles.map(String.init) ?? "—")
            tile("Temp", m.batteryTemperatureC
                    .map { String(format: "%.0f°C", $0) } ?? "—")
            tile("Adapter", adapterText(m))
        }
    }

    private func tile(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DesignTokens.tertiaryText)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 52,
               alignment: .leading)
        .padding(.horizontal, 10)
        .card()
    }

    private func minutesText(_ minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "—" }
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private func healthText(_ m: SystemMetricsService.Metrics) -> String {
        if let full = m.batteryFullCapacity,
           let design = m.batteryDesignCapacity, design > 0 {
            return "\(Int((Double(full) / Double(design) * 100).rounded()))%"
        }
        return m.batteryHealth ?? "—"
    }

    private func adapterText(_ m: SystemMetricsService.Metrics) -> String {
        guard m.batteryOnAC == true, let watts = m.adapterWatts else {
            return "—"
        }
        return "\(watts)W"
    }
}
