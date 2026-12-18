import Foundation
import IOKit.ps

/// Battery levels for this Mac and every connected accessory that
/// reports one (AirPods, Bluetooth headphones, mouse, keyboard…),
/// read from IOKit power sources — the same data System Settings
/// shows. No permission needed. Refreshed only while the Battery
/// tab is on screen (the view drives `refresh()`), never in the
/// background.
final class BatteryService: ObservableObject, @unchecked Sendable {
    struct Device: Identifiable, Equatable {
        var id: String
        var name: String
        var percent: Int
        var isCharging: Bool
        var isInternal: Bool
        var transport: String?
        var icon: String
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var hasLoaded = false

    func refresh() {
        let found = Self.readDevices()
        if found != devices { devices = found }
        if !hasLoaded { hasLoaded = true }
    }

    private static func readDevices() -> [Device] {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue()
                as? [CFTypeRef] else {
            return []
        }
        var devices: [Device] = []
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            if let present = desc[kIOPSIsPresentKey] as? Bool, !present {
                continue
            }
            guard let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let maxCapacity = desc[kIOPSMaxCapacityKey] as? Int,
                  maxCapacity > 0 else { continue }
            let percent = min(100, max(0,
                Int((Double(current) / Double(maxCapacity) * 100).rounded())))
            let type = desc[kIOPSTypeKey] as? String ?? ""
            let isInternal = type == kIOPSInternalBatteryType
            let rawName = (desc[kIOPSNameKey] as? String) ?? ""
            let name = isInternal
                ? "MacBook"
                : (rawName.isEmpty ? "Accessory" : rawName)
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let transport = desc[kIOPSTransportTypeKey] as? String
            let category = desc["Accessory Category"] as? String
            devices.append(Device(
                id: "\(name)|\(type)|\(transport ?? "")",
                name: name,
                percent: percent,
                isCharging: charging,
                isInternal: isInternal,
                transport: transport,
                icon: icon(name: name, category: category,
                           isInternal: isInternal)))
        }
        // Mac first, then accessories alphabetically.
        return devices.sorted {
            if $0.isInternal != $1.isInternal { return $0.isInternal }
            return $0.name.localizedCaseInsensitiveCompare($1.name)
                == .orderedAscending
        }
    }

    private static func icon(name: String, category: String?,
                             isInternal: Bool) -> String {
        if isInternal { return "laptopcomputer" }
        let text = (name + " " + (category ?? "")).lowercased()
        if text.contains("airpods") { return "airpods" }
        if text.contains("headphone") || text.contains("headset")
            || text.contains("earbud") || text.contains("buds") {
            return "headphones"
        }
        if text.contains("mouse") { return "computermouse.fill" }
        if text.contains("keyboard") { return "keyboard.fill" }
        if text.contains("trackpad") { return "rectangle.and.hand.point.up.left.fill" }
        if text.contains("controller") || text.contains("gamepad") {
            return "gamecontroller.fill"
        }
        if text.contains("iphone") { return "iphone" }
        if text.contains("ipad") { return "ipad" }
        if text.contains("watch") { return "applewatch" }
        if text.contains("speaker") { return "hifispeaker.fill" }
        return "battery.100percent"
    }
}
