import Combine
import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

/// Detailed system stats from sanctioned APIs. Any field that cannot be
/// read stays nil and the UI shows "—", never a fake number.
final class SystemMetricsService: ObservableObject, @unchecked Sendable {
    struct Metrics: Sendable, Equatable {
        // CPU
        var cpuPercent: Double?
        var cpuUserPercent: Double?
        var cpuSystemPercent: Double?
        var cpuIdlePercent: Double?
        var perCorePercent: [Double] = []
        var coreCount: Int = 0
        // Memory (GiB)
        var memoryUsedGB: Double?
        var memoryTotalGB: Double?
        var memoryFreeGB: Double?
        var memoryAppGB: Double?
        var memoryWiredGB: Double?
        var memoryCompressedGB: Double?
        var memoryCachedGB: Double?
        var memoryActiveGB: Double?
        var memoryInactiveGB: Double?
        var memoryPressure: String?      // Normal / Warning / Critical
        var swapUsedGB: Double?
        var swapTotalGB: Double?
        // Battery
        var batteryPercent: Double?
        var batteryCharging: Bool?
        var batteryCharged: Bool?
        var batteryOnAC: Bool?
        var batteryMinutesRemaining: Int?  // to empty, or to full when charging
        var batteryHealth: String?
        var batteryCycles: Int?
        var batteryDesignCapacity: Int?    // mAh
        var batteryFullCapacity: Int?      // mAh
        var batteryTemperatureC: Double?
        var adapterWatts: Int?
        // Disk (decimal GB)
        var diskUsedGB: Double?
        var diskFreeGB: Double?            // available incl. purgeable
        var diskTotalGB: Double?
        var diskPurgeableGB: Double?
        // Network
        var networkDownKBps: Double?
        var networkUpKBps: Double?
        var networkInterface: String?
        var networkIP: String?
    }

    @Published private(set) var metrics = Metrics()
    private var timer: Timer?
    private var lastSampleAt: Date?
    private var lastCores: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)]?
    private var lastNetworkCounters: [String: (received: UInt32, sent: UInt32)]?
    private var lastNetworkSampleAt: Date?
    private var tick = 0
    private var cachedPrimary: (name: String?, ip: String?) = (nil, nil)
    private let queue = DispatchQueue(label: "notchdesk.metrics", qos: .utility)

    private var runningInterval: Int?

    func start(refreshSeconds: Int = 1) {
        let interval = max(1, refreshSeconds)
        // Already sampling at this rate (e.g. an unrelated
        // settings change): restarting would force an immediate
        // extra sample + publish for nothing.
        guard runningInterval != interval else { return }
        stop()
        runningInterval = interval
        refresh()
        let timer = Timer(timeInterval: TimeInterval(interval),
                          repeats: true) { [weak self] _ in self?.refresh() }
        // Leeway lets the system coalesce wakeups instead of
        // interrupting scrolling for an exact-second sample.
        timer.tolerance = Double(interval) * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() { timer?.invalidate(); timer = nil; runningInterval = nil }

    func refresh() {
        // Sample off the main thread; only the publish hops back.
        queue.async { [weak self] in self?.sample() }
    }

    private func sample() {
        tick += 1
        var m = metrics
        let now = Date()
        // Long gap (sleep): baselines are meaningless, reset them.
        if let last = lastSampleAt, now.timeIntervalSince(last) > 30 {
            lastCores = nil
            lastNetworkCounters = nil
            lastNetworkSampleAt = nil
        }
        lastSampleAt = now

        let cpu = cpuSample()
        m.cpuPercent = cpu.total
        m.cpuUserPercent = cpu.user
        m.cpuSystemPercent = cpu.system
        m.cpuIdlePercent = cpu.idle
        m.perCorePercent = cpu.perCore
        m.coreCount = cpu.perCore.count

        memory(into: &m)

        // Battery/disk change slowly: every ~15 ticks is plenty.
        if tick == 1 || tick % 15 == 0 {
            battery(into: &m)
            disk(into: &m)
        }

        let net = networkRates(now: now)
        m.networkDownKBps = net?.down
        m.networkUpKBps = net?.up
        // Primary interface/IP rarely change; SCDynamicStore + getifaddrs
        // every second was wasted work. Refresh every ~15 ticks.
        if tick == 1 || tick % 15 == 0 {
            cachedPrimary = primaryInterface()
        }
        m.networkInterface = cachedPrimary.name
        m.networkIP = cachedPrimary.ip

        DispatchQueue.main.async { if self.metrics != m { self.metrics = m } }
    }

    // MARK: - CPU (host_processor_info, per-core tick deltas)

    private func cpuSample()
        -> (total: Double?, user: Double?, system: Double?, idle: Double?, perCore: [Double]) {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                     &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else { return (nil, nil, nil, nil, []) }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: info),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        var cores: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []
        for i in 0..<Int(cpuCount) {
            let base = i * Int(CPU_STATE_MAX)
            cores.append((
                user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])))
        }
        guard let previous = lastCores, previous.count == cores.count else {
            lastCores = cores
            return (nil, nil, nil, nil, [])
        }
        lastCores = cores
        var perCore: [Double] = []
        var dUser = 0.0, dSystem = 0.0, dIdle = 0.0, dNice = 0.0
        for (now, before) in zip(cores, previous) {
            let u = Double(now.user &- before.user)
            let s = Double(now.system &- before.system)
            let i = Double(now.idle &- before.idle)
            let n = Double(now.nice &- before.nice)
            dUser += u; dSystem += s; dIdle += i; dNice += n
            let total = u + s + i + n
            perCore.append(total > 0 ? min(100, (u + s + n) / total * 100) : 0)
        }
        let total = dUser + dSystem + dIdle + dNice
        guard total > 0 else { return (nil, nil, nil, nil, perCore) }
        return (total: min(100, (dUser + dSystem + dNice) / total * 100),
                user: (dUser + dNice) / total * 100,
                system: dSystem / total * 100,
                idle: dIdle / total * 100,
                perCore: perCore)
    }

    // MARK: - Memory (host_statistics64, Activity Monitor convention)

    private func memory(into m: inout Metrics) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let page = Double(sysconf(Int32(_SC_PAGESIZE)))
        let gib = 1_073_741_824.0
        func gb(_ pages: UInt64) -> Double { Double(pages) * page / gib }
        let total = Double(ProcessInfo.processInfo.physicalMemory) / gib
        let appPages = stats.internal_page_count > stats.purgeable_count
            ? stats.internal_page_count - stats.purgeable_count : 0
        let app = gb(UInt64(appPages))
        let wired = gb(UInt64(stats.wire_count))
        let compressed = gb(UInt64(stats.compressor_page_count))
        let used = min(total, app + wired + compressed)
        let cached = min(max(0, total - used),
                         gb(UInt64(stats.external_page_count) + UInt64(stats.purgeable_count)))
        m.memoryTotalGB = total
        m.memoryUsedGB = used
        m.memoryAppGB = app
        m.memoryWiredGB = wired
        m.memoryCompressedGB = compressed
        m.memoryCachedGB = cached
        m.memoryFreeGB = max(0, total - used - cached)
        m.memoryActiveGB = gb(UInt64(stats.active_count))
        m.memoryInactiveGB = gb(UInt64(stats.inactive_count))

        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            m.memoryPressure = switch level {
            case 1: "Normal"
            case 2: "Warning"
            case 4: "Critical"
            default: nil
            }
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            m.swapUsedGB = Double(swap.xsu_used) / gib
            m.swapTotalGB = Double(swap.xsu_total) / gib
        }
    }

    // MARK: - Battery (IOPowerSources + AppleSmartBattery registry)

    private func battery(into m: inout Metrics) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?
                .takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String),
                  (desc[kIOPSIsPresentKey as String] as? Bool) == true
            else { continue }
            let current = (desc[kIOPSCurrentCapacityKey as String] as? NSNumber)?.doubleValue
            let maxCap = (desc[kIOPSMaxCapacityKey as String] as? NSNumber)?.doubleValue ?? 100
            if let current, maxCap > 0 {
                m.batteryPercent = min(100, current / maxCap * 100)
            }
            m.batteryCharging = desc[kIOPSIsChargingKey as String] as? Bool
            m.batteryCharged = desc[kIOPSIsChargedKey as String] as? Bool
            let state = desc[kIOPSPowerSourceStateKey as String] as? String
            m.batteryOnAC = state == (kIOPSACPowerValue as String)
            let minutes = m.batteryCharging == true
                ? (desc[kIOPSTimeToFullChargeKey as String] as? NSNumber)?.intValue
                : (desc[kIOPSTimeToEmptyKey as String] as? NSNumber)?.intValue
            m.batteryMinutesRemaining = (minutes ?? 0) > 0 ? minutes : nil
            m.batteryHealth = desc[kIOPSBatteryHealthKey as String] as? String
            break
        }
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            m.adapterWatts = (adapter[kIOPSPowerAdapterWattsKey as String] as? NSNumber)?.intValue
        }
        batteryRegistry(into: &m)
    }

    /// Best-effort extras (cycles, capacities, temperature). Keys are
    /// undocumented and move between releases — every field optional.
    private func batteryRegistry(into m: inout Metrics) {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(
            service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { return }
        let nested = dict["BatteryData"] as? [String: Any] ?? [:]
        func intValue(_ keys: [String]) -> Int? {
            for key in keys {
                if let n = dict[key] as? NSNumber { return n.intValue }
                if let n = nested[key] as? NSNumber { return n.intValue }
            }
            return nil
        }
        m.batteryCycles = intValue(["CycleCount"])
        m.batteryDesignCapacity = intValue(["DesignCapacity"])
        m.batteryFullCapacity = intValue(
            ["AppleRawMaxCapacity", "NominalChargeCapacity", "FullChargeCapacity"])
        if let temp = intValue(["Temperature"]) {
            let celsius = Double(temp) / 100.0
            if celsius > 0, celsius < 80 { m.batteryTemperatureC = celsius }
        }
    }

    // MARK: - Disk (URLResourceValues, purgeable-aware)

    private func disk(into m: inout Metrics) {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return }
        let freeNow = Int64(values.volumeAvailableCapacity ?? 0)
        var available = values.volumeAvailableCapacityForImportantUsage ?? 0
        if available <= 0 { available = freeNow }
        available = max(available, freeNow)
        let gb = 1_000_000_000.0
        m.diskTotalGB = Double(total) / gb
        m.diskFreeGB = Double(available) / gb
        m.diskUsedGB = Double(Int64(total) - available) / gb
        m.diskPurgeableGB = Double(max(0, available - freeNow)) / gb
    }

    // MARK: - Network

    private func primaryInterface() -> (name: String?, ip: String?) {
        var name: String?
        if let store = SCDynamicStoreCreate(nil, "NotchDesk" as CFString, nil, nil),
           let dict = SCDynamicStoreCopyValue(
               store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
            name = dict["PrimaryInterface"] as? String
        }
        var ip: String?
        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0, let first = head {
            defer { freeifaddrs(head) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ifa = cursor {
                cursor = ifa.pointee.ifa_next
                guard let address = ifa.pointee.ifa_addr,
                      address.pointee.sa_family == UInt8(AF_INET) else { continue }
                let ifName = String(cString: ifa.pointee.ifa_name)
                if let name, ifName != name { continue }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0,
                               NI_NUMERICHOST) == 0 {
                    ip = String(cString: host)
                    if name == nil { name = ifName }
                    break
                }
            }
        }
        return (name, ip)
    }

    /// Per-interface byte counters (32-bit, wrap-tolerant deltas below).
    /// Tunnel interfaces are excluded when a physical interface is up,
    /// so VPN traffic is not counted twice.
    private func networkCounters() -> [String: (received: UInt32, sent: UInt32)]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var physical: [String: (received: UInt32, sent: UInt32)] = [:]
        var tunnel: [String: (received: UInt32, sent: UInt32)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            cursor = ifa.pointee.ifa_next
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_LOOPBACK == 0,
                  let address = ifa.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_LINK),
                  let data = ifa.pointee.ifa_data else { continue }
            let counters = data.assumingMemoryBound(to: if_data.self).pointee
            let name = String(cString: ifa.pointee.ifa_name)
            let entry = (received: counters.ifi_ibytes, sent: counters.ifi_obytes)
            if name.hasPrefix("utun") { tunnel[name] = entry } else { physical[name] = entry }
        }
        return physical.isEmpty ? tunnel : physical
    }

    private func networkRates(now: Date) -> (down: Double, up: Double)? {
        guard let current = networkCounters() else {
            lastNetworkCounters = nil
            lastNetworkSampleAt = nil
            return nil
        }
        defer {
            lastNetworkCounters = current
            lastNetworkSampleAt = now
        }
        guard let previous = lastNetworkCounters,
              let sampledAt = lastNetworkSampleAt else { return nil }
        return Self.networkRates(previous: previous, current: current,
                                 elapsed: now.timeIntervalSince(sampledAt))
    }

    static func networkRates(previous: [String: (received: UInt32, sent: UInt32)],
                             current: [String: (received: UInt32, sent: UInt32)],
                             elapsed: TimeInterval) -> (down: Double, up: Double)? {
        guard elapsed > 0 else { return nil }
        var downBytes: UInt64 = 0
        var upBytes: UInt64 = 0
        var matched = false
        for (name, now) in current {
            guard let before = previous[name] else { continue }
            matched = true
            downBytes += UInt64(now.received &- before.received)
            upBytes += UInt64(now.sent &- before.sent)
        }
        guard matched else { return nil }
        return (down: Double(downBytes) / elapsed / 1000,
                up: Double(upBytes) / elapsed / 1000)
    }
}

/// Formatting helpers shared by stats views (pure, testable).
enum StatsFormat {
    static func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\(Int(value.rounded()))%"
    }
    static func gb(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f GB", value)
    }
    static func rate(kbps: Double?) -> String {
        guard let kbps else { return "—" }
        if kbps < 1 { return "0 KB/s" }
        if kbps < 1000 { return String(format: "%.0f KB/s", kbps) }
        return String(format: "%.1f MB/s", kbps / 1000)
    }
    static func minutes(_ value: Int?) -> String {
        guard let value, value > 0 else { return "—" }
        return "\(value / 60):\(String(format: "%02d", value % 60))"
    }
    static func trackTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}
