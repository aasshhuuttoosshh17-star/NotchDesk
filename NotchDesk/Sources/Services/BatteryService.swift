import Darwin
import Foundation
import IOKit.ps

/// Battery levels for this Mac and every connected accessory that
/// reports one (AirPods, Bluetooth headphones, mouse, keyboard…),
/// read from IOKit power sources — the same data `pmset -g accps`
/// and System Settings show. No permission needed.
///
/// The public `IOPSCopyPowerSourcesInfo()` snapshot contains only
/// the Mac's own battery (verified on device Dec 18, 2026: the
/// list held InternalBattery-0 alone while `pmset -g accps`
/// showed the connected headphones). Accessories live in the
/// by-type snapshots behind `IOPSCopyPowerSourcesByType`, which
/// IOKit exports but does not declare in its headers — the same
/// entry point `pmset -g accps` uses. It is resolved with dlsym
/// at runtime, so if a future macOS removes it, accessories
/// simply stop appearing and the Mac battery keeps working.
///
/// Live updates: an IOPS run-loop notification fires the moment a
/// device connects, disconnects, or changes level, so the tab
/// updates immediately; the view additionally polls every ten
/// seconds while visible as a safety net. Nothing runs on a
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
        /// Fully charged (IOPS Is Charged).
        var isCharged: Bool = false
        /// Running on AC power (power-source state), whether or
        /// not it is actively charging. Without carrying this,
        /// the hero could only say Charging / On battery, so a
        /// MacBook plugged in at 100% read "On battery".
        var isOnAC: Bool = false
        var isInternal: Bool
        var transport: String?
        var icon: String

        /// Hero state line, most specific first.
        var stateText: String {
            if isCharging { return "Charging" }
            if isCharged { return "Fully charged" }
            if isOnAC { return "Plugged in" }
            return "On battery"
        }
    }

    @Published private(set) var devices: [Device] = []
    /// True only after a snapshot was actually read. The old
    /// code set it after any refresh attempt, so a failed
    /// IOKit read showed "No battery devices found" — a claim
    /// the read never established.
    @Published private(set) var hasLoaded = false
    /// Last read failure, shown in the tab instead of an
    /// empty list pretending to be a result.
    @Published private(set) var readError: String?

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

    /// Refresh coalescing, main-thread-owned: a poll tick or
    /// IOPS notification arriving while a read is in flight
    /// queues exactly one follow-up read instead of stacking
    /// reads or dropping the change.
    private var refreshInFlight = false
    private var refreshPending = false
    private let readQueue = DispatchQueue(
        label: "notchdesk.battery", qos: .utility)

    func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refresh() }
            return
        }
        if refreshInFlight {
            refreshPending = true
            return
        }
        refreshInFlight = true
        // The snapshot walk (9 IOPS snapshots + description
        // dictionaries) is not main-thread work; only the
        // publish hops back.
        readQueue.async { [weak self] in
            let result = Self.readDevices()
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                if let found = result {
                    if found != self.devices { self.devices = found }
                    if !self.hasLoaded { self.hasLoaded = true }
                    if self.readError != nil { self.readError = nil }
                } else {
                    // Failed read: keep whatever was last known
                    // (stale beats fabricated-empty) and say so.
                    self.readError = "Battery levels couldn't be read just now."
                }
                if self.refreshPending {
                    self.refreshPending = false
                    self.refresh()
                }
            }
        }
    }

    // MARK: - Reading power sources

    /// `IOPSCopyPowerSourcesByType(Int32) -> CFTypeRef?` — the
    /// undeclared IOKit export behind `pmset -g accps`. The type
    /// argument selects which family of sources the snapshot
    /// holds (system battery, UPS, accessories…); the accessory
    /// value is `kIOPSSourceForAccessories` in Apple's private
    /// header. Resolved once via dlsym; nil if unavailable.
    private typealias CopyPowerSourcesByType =
        @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    private static let copyPowerSourcesByType: CopyPowerSourcesByType? = {
        // Check the dlopen handle itself: dlsym(nil, …) searches
        // the whole process and could bind an unrelated symbol
        // of the same name. The handle is deliberately never
        // dlclosed — the function pointer must stay valid for
        // the app's lifetime.
        guard let handle = dlopen(
            "/System/Library/Frameworks/IOKit.framework/IOKit",
            RTLD_NOW) else { return nil }
        guard let symbol = dlsym(handle, "IOPSCopyPowerSourcesByType")
        else { return nil }
        return unsafeBitCast(symbol, to: CopyPowerSourcesByType.self)
    }()

    /// Every power-source description macOS will give us: the
    /// public snapshot first (the Mac's own battery), then the
    /// by-type snapshots, which are where accessories live. The
    /// exact accessory type value isn't public and reports of it
    /// differ between macOS versions, so a small range of type
    /// values is queried and the results merged — a type with no
    /// sources returns an empty snapshot, and duplicates across
    /// snapshots are removed by Power Source ID in `readDevices`.
    /// Nil when no snapshot could be obtained at all (the
    /// read failed); an empty array is a successful read that
    /// found nothing. Callers must not conflate the two.
    private static func allDescriptions() -> [[String: Any]]? {
        var snapshots: [CFTypeRef] = []
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            snapshots.append(info)
        }
        if let copyByType = copyPowerSourcesByType {
            for type: Int32 in 0...7 {
                if let info = copyByType(type)?.takeRetainedValue() {
                    snapshots.append(info)
                }
            }
        }
        guard !snapshots.isEmpty else { return nil }
        var descriptions: [[String: Any]] = []
        for info in snapshots {
            guard let list = IOPSCopyPowerSourcesList(info)?
                .takeRetainedValue() as? [CFTypeRef] else { continue }
            for source in list {
                if let desc = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as? [String: Any] {
                    descriptions.append(desc)
                }
            }
        }
        return descriptions
    }

    private static func readDevices() -> [Device]? {
        guard let descriptions = allDescriptions() else {
            return nil
        }
        var devices: [Device] = []
        var seenIDs: Set<String> = []
        var seenSourceIDs: Set<String> = []
        for desc in descriptions {
            // The same source can appear in several snapshots
            // (e.g. the internal battery in the public snapshot
            // and again in a by-type one). First *usable*
            // sighting wins — the public snapshot is read first,
            // so its adjusted percentage is the one kept. The
            // source is only marked seen after the present and
            // percent checks pass: an early snapshot entry that
            // is not-present or has no readable percent must not
            // block a later snapshot's good entry for the same
            // device. (No Int conversion of the ID: it arrives
            // as a Double and Int(huge/NaN) would trap.)
            // Fallback identity when there is no Power Source
            // ID: name+type alone merged two identical
            // accessories (two pairs of the same headphones)
            // into one row. Transport, category and any
            // serial/address-ish field the daemon provides
            // distinguish them; fields that are absent simply
            // contribute nothing.
            let serialish = [
                "Serial Number", "Serial", "Device Address",
                "Bluetooth Address", "Accessory Identifier",
                "Vendor ID", "Product ID",
            ].compactMap { stringValue(desc, $0) }
                .joined(separator: "|")
            let sourceID = numberValue(desc, "Power Source ID")
                .flatMap { $0.isFinite ? "id:\($0)" : nil }
                ?? "name:\(stringValue(desc, "Name") ?? "")|"
                    + "\(stringValue(desc, "Type") ?? "")|"
                    + "\(stringValue(desc, "Transport Type") ?? "")|"
                    + "\(stringValue(desc, "Accessory Category") ?? "")|"
                    + serialish
            if seenSourceIDs.contains(sourceID) { continue }
            // Skip only an explicit "not present". A missing or
            // oddly-typed value must not hide a connected device.
            if boolValue(desc, (kIOPSIsPresentKey as String), "Is Present") == false {
                continue
            }
            guard let percent = percentValue(desc) else { continue }
            let type = stringValue(desc, (kIOPSTypeKey as String), "Type") ?? ""
            // The by-type snapshots can carry the power adapter
            // itself; it is not a battery device and must not
            // become a row. Only this explicit non-device type
            // is filtered — unknown accessory types are kept,
            // since their type strings are not public and
            // guessing would hide real devices.
            if type.lowercased().contains("adapter") { continue }
            seenSourceIDs.insert(sourceID)
            let rawName = stringValue(desc, (kIOPSNameKey as String), "Name") ?? ""
            let isInternal = type == (kIOPSInternalBatteryType as String)
                || rawName.hasPrefix("InternalBattery")
            let name = isInternal
                ? "MacBook"
                : (rawName.isEmpty ? "Accessory" : rawName)
            let charging = boolValue(desc, (kIOPSIsChargingKey as String),
                                     "Is Charging") ?? false
            let charged = boolValue(desc, (kIOPSIsChargedKey as String),
                                    "Is Charged") ?? false
            let powerState = stringValue(
                desc, (kIOPSPowerSourceStateKey as String),
                "Power Source State")
            let onAC = powerState == (kIOPSACPowerValue as String)
            let transport = stringValue(desc, (kIOPSTransportTypeKey as String),
                                        "Transport Type")
            let category = stringValue(desc, "Accessory Category")
            // Stable, unique identity even if two accessories
            // report the same name/type/transport.
            var id = "\(name)|\(type)|\(transport ?? "")|\(serialish)"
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
                isCharged: charged,
                isOnAC: onAC,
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
                                        "Current Capacity"),
              current.isFinite else {
            return nil
        }
        let maxCapacity = numberValue(desc, (kIOPSMaxCapacityKey as String),
                                      "Max Capacity") ?? 0
        let raw: Double
        if maxCapacity > 0, maxCapacity.isFinite {
            raw = current / maxCapacity * 100
        } else if (0...100).contains(current) {
            raw = current
        } else {
            return nil
        }
        guard raw.isFinite else { return nil }
        // Clamp in Double before converting: Int() of an
        // out-of-range Double traps.
        return Int(min(100, max(0, raw)).rounded())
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
