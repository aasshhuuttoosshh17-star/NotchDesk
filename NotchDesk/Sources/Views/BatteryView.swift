import SwiftUI

/// Battery tab: this MacBook as a big hero card, then every
/// connected device that reports a battery (headphones, AirPods,
/// mouse, keyboard…). Sized to fill the fixed panel height
/// (305 total / 256 content) exactly: hero + devices header +
/// one comfortable device row fill it with no dead band, and
/// several devices scroll inside the same height.
struct BatteryView: View {
    @ObservedObject var battery: BatteryService

    init(appState: AppState) {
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
            VStack(alignment: .leading, spacing: 12) {
                if let readError = battery.readError {
                    Text(readError)
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                }
                if battery.devices.isEmpty {
                    emptyState
                } else {
                    if let mac {
                        hero(mac)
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
            // notifications (connect/disconnect/level); this poll
            // while the tab is visible is just a safety net, so
            // 10s is plenty — the notification covers changes.
            while !Task.isCancelled {
                battery.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    // MARK: - MacBook hero

    private func hero(_ device: BatteryService.Device) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: device.icon)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(RoundedRectangle(cornerRadius: 15,
                                                 style: .continuous)
                        .fill(Color(red: 0.17, green: 0.17, blue: 0.18)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(device.stateText)
                        .font(.system(size: 13))
                        .foregroundStyle(DesignTokens.secondaryText)
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if device.isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                    }
                    Text("\(device.percent)%")
                        .font(.system(size: 44, weight: .heavy,
                                      design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
            bar(percent: device.percent, charging: device.isCharging,
                height: 10)
        }
        .padding(18)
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
                        .font(.system(size: 18))
                        .foregroundStyle(DesignTokens.tertiaryText)
                        .frame(width: 42, height: 42)
                        .background(RoundedRectangle(cornerRadius: 9,
                                                     style: .continuous)
                            .fill(Color(red: 0.15, green: 0.15, blue: 0.16)))
                    Text("No connected devices — Bluetooth headphones and accessories will show up here.")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 13)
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
                 : (battery.readError == nil
                    ? "Checking batteries…"
                    : "Batteries couldn't be checked"))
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
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(RoundedRectangle(cornerRadius: 11,
                                             style: .continuous)
                    .fill(Color(red: 0.17, green: 0.17, blue: 0.18)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if device.isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                    }
                    Spacer()
                    Text("\(device.percent)%")
                        .font(.system(size: 15, weight: .bold,
                                      design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                bar(percent: device.percent, charging: device.isCharging,
                    height: 7)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 13)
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
            .fill(Color(red: 0.22, green: 0.22, blue: 0.23))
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

