import SwiftUI

/// Battery tab: this MacBook plus every connected device that
/// reports a battery (headphones, AirPods, mouse, keyboard…).
struct BatteryView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var battery: BatteryService

    init(appState: AppState) {
        self.appState = appState
        self.battery = appState.battery
    }

    var body: some View {
        PanelScroll {
            VStack(alignment: .leading, spacing: 10) {
                Spacer(minLength: 0)
                if battery.devices.isEmpty {
                    VStack(spacing: 8) {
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
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                } else {
                    ForEach(battery.devices) { device in
                        row(device)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            // At least the full content height, so a short device
            // list centres in the fixed panel instead of sticking
            // to the top; more devices simply scroll.
            .frame(minHeight: DesignTokens.expandedContentHeight)
        }
        .task {
            // Refresh while the tab is visible; stops when it leaves.
            while !Task.isCancelled {
                battery.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func row(_ device: BatteryService.Device) -> some View {
        HStack(spacing: 14) {
            Image(systemName: device.icon)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.08)))
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if device.isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                    }
                    Spacer()
                    Text("\(device.percent)%")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                bar(percent: device.percent, charging: device.isCharging)
                Text(subtitle(device))
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .card()
    }

    private func subtitle(_ device: BatteryService.Device) -> String {
        if device.isInternal {
            return device.isCharging ? "Charging" : "On battery"
        }
        var parts: [String] = []
        if let transport = device.transport, !transport.isEmpty {
            parts.append(transport)
        }
        parts.append(device.isCharging ? "Charging" : "Connected")
        return parts.joined(separator: " · ")
    }

    private func bar(percent: Int, charging: Bool) -> some View {
        let fraction = min(max(Double(percent) / 100, 0), 1)
        let color: Color = charging
            ? DesignTokens.spotifyGreen
            : (percent <= 15 ? .red : (percent <= 35 ? .orange
                                       : DesignTokens.spotifyGreen))
        return Capsule()
            .fill(Color.white.opacity(0.14))
            .frame(height: 7)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(color)
                    .scaleEffect(x: max(fraction, 0.02), y: 1,
                                 anchor: .leading)
            }
            .clipShape(Capsule())
    }
}
