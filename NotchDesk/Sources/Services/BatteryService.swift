import Foundation
import IOKit.ps

/// Battery levels for this Mac and every connected accessory that
/// reports one (AirPods, Bluetooth headphones, mouse, keyboard…),
/// read from IOKit power sources — the same data `pmset -g accps`
/// and System Settings show. No permission needed.
///
/// Live updates: an IOPS run-loop notification fires the moment a
/// device connects, disconnects, or changes level, so the tab
/// updates immediately; the view additionally polls every couple
/// of seconds while visible as a safety net. Nothing runs on a
/// timer in the background — the notification is event-driven.
///
/// Parsing is deliberately tolerant: accessory entries (written by
/// the Bluetooth daemon) don't always store values with the same
/// CF types as the internal battery — numbers may arrive as
/// CFNumber rather than a bridged Int, booleans as CFNumber 0/1
/// rather than CFBoolean, and Max Capacity may be missing when
/// Current Capacity is already a percentage. Every value is read
/// through NSNumber so none of those variants can silently drop
/// a device that macOS itself reports.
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

    /// IOPS change-notification source, added to the main run loop
    /// for the service's lifetime (the service lives as long as
    /// the app; deinit still cleans up properly).
    private nonisolated(unsafe) var notificationSource: CFRunLoopSource?

    init() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource(
            Self.powerSourceChanged, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            notificationSource = source
        }
    }

    deinit {
        if let source = notificationSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source,
                                  .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
    }

    /// C callback for IOPS changes. Fires on the main run loop
    /// (where the source was added); hop to main anyway before
    /// touching published state.
    private static let powerSourceChanged: IOPowerSourceCallbackType = {
        context in
        guard let context else { return }
        let service = Unmanaged<BatteryService>.fromOpaque(context)
            .takeUnretainedValue()
        DispatchQueue.main.async { service.refresh() }
    }

    func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refresh() }
            return
        }
        let found = Self.readDevices()
        if found != devices { devices = found }
        if !hasLoaded { hasLoaded = true }
    }

    // MARK: - Reading power sources

    private static func readDevices() -> [Device] {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?
                .takeRetainedValue() as? [CFTypeRef] else {
            return []
        }
        var devices: [Device] = []
        var seenIDs: Set<String> = []
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            // Skip only an explicit "not present". A missing or
            // oddly-typed value must not hide a connected device.
            if boolValue(desc, (kIOPSIsPresentKey as String), "Is Present") == false {
                continue
            }
            guard let percent = percentValue(desc) else { continue }
            let type = stringValue(desc, (kIOPSTypeKey as String), "Type") ?? ""
            let rawName = stringValue(desc, (kIOPSNameKey as String), "Name") ?? ""
            let isInternal = type == (kIOPSInternalBatteryType as String)
                || rawName.hasPrefix("InternalBattery")
            let name = isInternal
                ? "MacBook"
                : (rawName.isEmpty ? "Accessory" : rawName)
            let charging = boolValue(desc, (kIOPSIsChargingKey as String),
                                     "Is Charging") ?? false
            let transport = stringValue(desc, (kIOPSTransportTypeKey as String),
                                        "Transport Type")
            let category = stringValue(desc, "Accessory Category")
            // Stable, unique identity even if two accessories
            // report the same name/type/transport.
            var id = "\(name)|\(type)|\(transport ?? "")"
            if seenIDs.contains(id) {
                var suffix = 2
                while seenIDs.contains("\(id)|\(suffix)") { suffix += 1 }
                id = "\(id)|\(suffix)"
            }
            seenIDs.insert(id)
            devices.append(Device(
                id: id,
                name: name,
                percent: percent,
                isCharging: charging,
                isInternal: isInternal,
                transport: transport,
                icon: icon(name: name, category: category,
                           transport: transport,
                           isInternal: isInternal)))
        }
        // Mac first, then accessories alphabetically.
        return devices.sorted {
            if $0.isInternal != $1.isInternal { return $0.isInternal }
            return $0.name.localizedCaseInsensitiveCompare($1.name)
                == .orderedAscending
        }
    }

    /// Percentage from Current/Max Capacity. Accessories often
    /// report current as a plain percent with max 100 — and some
    /// omit max entirely, in which case a current value within
    /// 0…100 is already the percentage.
    private static func percentValue(_ desc: [String: Any]) -> Int? {
        guard let current = numberValue(desc, (kIOPSCurrentCapacityKey as String),
                                        "Current Capacity") else {
            return nil
        }
        let maxCapacity = numberValue(desc, (kIOPSMaxCapacityKey as String),
                                      "Max Capacity") ?? 0
        let raw: Double
        if maxCapacity > 0 {
            raw = current / maxCapacity * 100
        } else if (0...100).contains(current) {
            raw = current
        } else {
            return nil
        }
        return min(100, max(0, Int(raw.rounded())))
    }

    // MARK: - Tolerant value extraction
    //
    // Keys are CFString constants; look them up bridged to String
    // and also by their literal names, and read every value via
    // NSNumber/String bridging so CFNumber, CFBoolean, and plain
    // Swift values all parse the same way.

    private static func rawValue(_ desc: [String: Any],
                                 _ keys: [String]) -> Any? {
        for key in keys {
            if let value = desc[key] { return value }
        }
        return nil
    }

    private static func numberValue(_ desc: [String: Any],
                                    _ keys: String...) -> Double? {
        switch rawValue(desc, keys) {
        case let number as NSNumber:
            return number.doubleValue
        case let text as String:
            return Double(text)
        default:
            return nil
        }
    }

    private static func boolValue(_ desc: [String: Any],
                                  _ keys: String...) -> Bool? {
        switch rawValue(desc, keys) {
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            switch text.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func stringValue(_ desc: [String: Any],
                                    _ keys: String...) -> String? {
        switch rawValue(desc, keys) {
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    // MARK: - Icons

    private static func icon(name: String, category: String?,
                             transport: String?,
                             isInternal: Bool) -> String {
        if isInternal { return "laptopcomputer" }
        let text = (name + " " + (category ?? "")).lowercased()
        if text.contains("airpods") { return "airpods" }
        if text.contains("headphone") || text.contains("headset")
            || text.contains("earbud") || text.contains("buds")
            || text.contains("audio") {
            return "headphones"
        }
        if text.contains("mouse") { return "computermouse.fill" }
        if text.contains("keyboard") { return "keyboard.fill" }
        if text.contains("trackpad") {
            return "rectangle.and.hand.point.up.left.fill"
        }
        if text.contains("controller") || text.contains("gamepad") {
            return "gamecontroller.fill"
        }
        if text.contains("iphone") { return "iphone" }
        if text.contains("ipad") { return "ipad" }
        if text.contains("watch") { return "applewatch" }
        if text.contains("speaker") { return "hifispeaker.fill" }
        // Unknown Bluetooth accessory (e.g. "ZEB-THUNDER PRO"):
        // headphones are by far the common case, and mouse /
        // keyboard / controller names were matched above.
        if (transport ?? "").lowercased().contains("bluetooth") {
            return "headphones"
        }
        return "battery.100percent"
    }
}
