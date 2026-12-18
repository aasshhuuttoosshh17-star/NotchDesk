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
        /// When the slow fields (battery, disk, primary
        /// interface/IP) were last actually read, so the UI
        /// can label their age instead of implying every
        /// number on the card is one second old.
        var slowUpdatedAt: Date?

        /// Values rounded to (slightly finer than) what the UI
        /// prints, so equality means "nothing on screen would
        /// change". Non-finite values become nil — never a fake
        /// number, and never a NaN that breaks equality forever.
        func roundedForDisplay() -> Metrics {
            func round(_ value: Double?, places: Double) -> Double? {
                guard let value, value.isFinite else { return nil }
                return (value * places).rounded() / places
            }
            var m = self
            m.cpuPercent = round(cpuPercent, places: 10)
            m.cpuUserPercent = round(cpuUserPercent, places: 10)
            m.cpuSystemPercent = round(cpuSystemPercent, places: 10)
            m.cpuIdlePercent = round(cpuIdlePercent, places: 10)
            m.perCorePercent = perCorePercent.map {
                $0.isFinite ? ($0 * 10).rounded() / 10 : 0
            }
            m.memoryUsedGB = round(memoryUsedGB, places: 100)
            m.memoryTotalGB = round(memoryTotalGB, places: 100)
            m.memoryFreeGB = round(memoryFreeGB, places: 100)
            m.memoryAppGB = round(memoryAppGB, places: 100)
            m.memoryWiredGB = round(memoryWiredGB, places: 100)
            m.memoryCompressedGB = round(memoryCompressedGB, places: 100)
            m.memoryCachedGB = round(memoryCachedGB, places: 100)
            m.memoryActiveGB = round(memoryActiveGB, places: 100)
            m.memoryInactiveGB = round(memoryInactiveGB, places: 100)
            m.swapUsedGB = round(swapUsedGB, places: 100)
            m.swapTotalGB = round(swapTotalGB, places: 100)
            m.batteryPercent = round(batteryPercent, places: 10)
            m.batteryTemperatureC = round(batteryTemperatureC, places: 10)
            m.diskUsedGB = round(diskUsedGB, places: 100)
            m.diskFreeGB = round(diskFreeGB, places: 100)
            m.diskTotalGB = round(diskTotalGB, places: 100)
            m.diskPurgeableGB = round(diskPurgeableGB, places: 100)
            m.networkDownKBps = round(networkDownKBps, places: 10)
            m.networkUpKBps = round(networkUpKBps, places: 10)
            return m
        }
    }

    @Published private(set) var metrics = Metrics()
    private var timer: Timer?
    // Everything below except `timer`/`runningInterval`/
    // `generation` is owned by `queue`: sampling reads and
    // writes it only there. The old sample() read the
    // @Published `metrics` (written on main) from the queue —
    // a data race — so the queue keeps its own last sample
    // and only the finished value hops to main.
    private var lastSample = Metrics()
    private var lastSampleAt: Date?
    private var lastCores: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)]?
    private var lastNetworkCounters: [String: (received: UInt32, sent: UInt32)]?
    private var lastNetworkSampleAt: Date?
    private var tick = 0
    /// Wall-clock of the last slow-field read. The old
    /// tick % 15 cadence meant "every 15 ticks": 15s at a 1s
    /// interval but 75s at 5s, with nothing on screen saying
    /// so. Slow fields now refresh on elapsed time.
    private var lastSlowSampleAt: Date?
    private var cachedPrimary: (name: String?, ip: String?) = (nil, nil)
    private let queue = DispatchQueue(label: "notchdesk.metrics", qos: .utility)
    /// Bumped on every start/stop (main thread). A sample or
    /// publish carrying an older generation is dropped, so
    /// stop() really cancels queued work instead of letting a
    /// sample land after the Stats tab has closed.
    /// `queueGeneration` is the queue-owned mirror, updated in
    /// queue order so a sample can check it without racing the
    /// main-thread value.
    private var generation = 0
    private var queueGeneration = 0

    private var runningInterval: Int?

    func start(refreshSeconds: Int = 1) {
        let interval = min(60, max(1, refreshSeconds))
        // Already sampling at this rate (e.g. an unrelated
        // settings change): restarting would force an immediate
        // extra sample + publish for nothing.
        guard runningInterval != interval else { return }
        stop()
        runningInterval = interval
        generation += 1
        let gen = generation
        // Fresh open, fresh everything: reset the tick so the
        // slow fields (battery/disk/interface/IP) are read on
        // the first sample instead of up to 15 ticks later,
        // and drop the CPU/network baselines so the first
        // sample is not an average over the time the tab was
        // closed. Enqueued before refresh()'s sample, so queue
        // order guarantees it lands first.
        queue.async { [weak self] in
            guard let self else { return }
            self.queueGeneration = gen
            self.tick = 0
            self.lastSlowSampleAt = nil
            self.lastCores = nil
            self.lastNetworkCounters = nil
            self.lastNetworkSampleAt = nil
            self.lastSampleAt = nil
        }
        refresh()
        let timer = Timer(timeInterval: TimeInterval(interval),
                          repeats: true) { [weak self] _ in self?.refresh() }
        // Leeway lets the system coalesce wakeups instead of
        // interrupting scrolling for an exact-second sample.
        timer.tolerance = Double(interval) * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        runningInterval = nil
        generation += 1
        let gen = generation
        queue.async { [weak self] in self?.queueGeneration = gen }
    }

    func refresh() {
        // Sample off the main thread; only the publish hops back.
        let gen = generation
        queue.async { [weak self] in self?.sample(generation: gen) }
    }

    private func sample(generation gen: Int) {
        guard gen == queueGeneration else { return }
        tick += 1
        var m = lastSample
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
        // Real core count even on the first sample, where there
        // is no baseline for per-core percentages yet — the UI
        // used to show "Cores 0" until the second tick.
        m.coreCount = cpu.coreCount

        memory(into: &m)

        // Battery/disk/interface change slowly: refresh on
        // wall-clock (~every 15 seconds whatever the sample
        // interval), and stamp the read so Stats can label
        // how old those fields are. Primary is refreshed
        // before the rates so the rate filter below uses the
        // current primary, not last cycle's.
        if lastSlowSampleAt == nil
            || now.timeIntervalSince(lastSlowSampleAt!) >= 15 {
            lastSlowSampleAt = now
            battery(into: &m)
            disk(into: &m)
            cachedPrimary = primaryInterface()
        }
        m.slowUpdatedAt = lastSlowSampleAt

        let net = networkRates(now: now,
                               primary: cachedPrimary.name)
        m.networkDownKBps = net?.down
        m.networkUpKBps = net?.up
        m.networkInterface = cachedPrimary.name
        m.networkIP = cachedPrimary.ip

        // Round to display precision before comparing/publishing:
        // unrounded doubles differ in the last bits on every
        // sample, so the equality gate below never held and
        // Stats re-rendered even when nothing shown had changed.
        m = m.roundedForDisplay()
        lastSample = m
        DispatchQueue.main.async { [weak self] in
            guard let self, gen == self.generation else { return }
            if self.metrics != m { self.metrics = m }
        }
    }

    // MARK: - CPU (host_processor_info, per-core tick deltas)

    private func cpuSample()
        -> (total: Double?, user: Double?, system: Double?, idle: Double?,
            perCore: [Double], coreCount: Int) {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                     &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else {
            // Percentages unknown, but the core count is still
            // a fact the UI can show instead of "Cores 0".
            return (nil, nil, nil, nil, [],
                    ProcessInfo.processInfo.processorCount)
        }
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
            return (nil, nil, nil, nil, [], cores.count)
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
            perCore.append(total > 0
                ? min(100, max(0, (u + s + n) / total * 100)) : 0)
        }
        let total = dUser + dSystem + dIdle + dNice
        guard total > 0 else { return (nil, nil, nil, nil, perCore, cores.count) }
        func percent(_ part: Double) -> Double {
            min(100, max(0, part / total * 100))
        }
        return (total: percent(dUser + dSystem + dNice),
                user: percent(dUser + dNice),
                system: percent(dSystem),
                idle: percent(dIdle),
                perCore: perCore,
                coreCount: cores.count)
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
        guard kr == KERN_SUCCESS else {
            // A failed read clears the fields: showing the last
            // good numbers forever would be a stale lie.
            m.memoryUsedGB = nil; m.memoryTotalGB = nil
            m.memoryFreeGB = nil; m.memoryAppGB = nil
            m.memoryWiredGB = nil; m.memoryCompressedGB = nil
            m.memoryCachedGB = nil; m.memoryActiveGB = nil
            m.memoryInactiveGB = nil; m.memoryPressure = nil
            m.swapUsedGB = nil; m.swapTotalGB = nil
            return
        }
        let page = Double(sysconf(Int32(_SC_PAGESIZE)))
        guard page > 0 else {
            m.memoryUsedGB = nil; m.memoryTotalGB = nil
            m.memoryFreeGB = nil; m.memoryAppGB = nil
            m.memoryWiredGB = nil; m.memoryCompressedGB = nil
            m.memoryCachedGB = nil; m.memoryActiveGB = nil
            m.memoryInactiveGB = nil; m.memoryPressure = nil
            m.swapUsedGB = nil; m.swapTotalGB = nil
            return
        }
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
        } else {
            m.memoryPressure = nil
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            m.swapUsedGB = Double(swap.xsu_used) / gib
            m.swapTotalGB = Double(swap.xsu_total) / gib
        } else {
            m.swapUsedGB = nil
            m.swapTotalGB = nil
        }
    }

    /// NSNumber → Int with the clamp done in Double first:
    /// `intValue` on an out-of-range or non-finite number is
    /// undefined behaviour territory, and these values come
    /// from IOKit dictionaries whose contents are not ours to
    /// trust. Nil for missing/non-finite.
    private static func safeInt(_ number: NSNumber?,
                                in range: ClosedRange<Double>) -> Int? {
        guard let value = number?.doubleValue, value.isFinite else {
            return nil
        }
        return Int(min(max(value, range.lowerBound), range.upperBound))
    }

    // MARK: - Battery (IOPowerSources + AppleSmartBattery registry)

    private func battery(into m: inout Metrics) {
        // Start from cleared: every field below is rewritten
        // from this read or stays nil. The old code only
        // overwrote fields it found, so a battery that stopped
        // reporting (or an adapter unplugged) left its last
        // values on screen forever.
        m.batteryPercent = nil
        m.batteryCharging = nil
        m.batteryCharged = nil
        m.batteryOnAC = nil
        m.batteryMinutesRemaining = nil
        m.batteryHealth = nil
        m.adapterWatts = nil
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for source in list {
                guard let desc = IOPSGetPowerSourceDescription(blob, source)?
                    .takeUnretainedValue() as? [String: Any],
                      (desc[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String),
                      (desc[kIOPSIsPresentKey as String] as? Bool) == true
                else { continue }
                let current = (desc[kIOPSCurrentCapacityKey as String] as? NSNumber)?.doubleValue
                let maxCap = (desc[kIOPSMaxCapacityKey as String] as? NSNumber)?.doubleValue ?? 100
                if let current, current.isFinite, maxCap > 0, maxCap.isFinite {
                    m.batteryPercent = min(100, max(0, current / maxCap * 100))
                }
                m.batteryCharging = desc[kIOPSIsChargingKey as String] as? Bool
                m.batteryCharged = desc[kIOPSIsChargedKey as String] as? Bool
                let state = desc[kIOPSPowerSourceStateKey as String] as? String
                m.batteryOnAC = state.map { $0 == (kIOPSACPowerValue as String) }
                let minutes = Self.safeInt(
                    m.batteryCharging == true
                        ? desc[kIOPSTimeToFullChargeKey as String] as? NSNumber
                        : desc[kIOPSTimeToEmptyKey as String] as? NSNumber,
                    in: 0...100_000)
                m.batteryMinutesRemaining = (minutes ?? 0) > 0 ? minutes : nil
                m.batteryHealth = desc[kIOPSBatteryHealthKey as String] as? String
                break
            }
        }
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            m.adapterWatts = Self.safeInt(
                adapter[kIOPSPowerAdapterWattsKey as String] as? NSNumber,
                in: 0...1_000)
        }
        batteryRegistry(into: &m)
    }

    /// Best-effort extras (cycles, capacities, temperature). Keys are
    /// undocumented and move between releases — every field optional.
    private func batteryRegistry(into m: inout Metrics) {
        // Cleared first, like battery(into:): a registry read
        // that starts failing must not leave stale cycles /
        // capacities / temperature on screen.
        m.batteryCycles = nil
        m.batteryDesignCapacity = nil
        m.batteryFullCapacity = nil
        m.batteryTemperatureC = nil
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
                if let n = dict[key] as? NSNumber {
                    return Self.safeInt(n, in: 0...10_000_000)
                }
                if let n = nested[key] as? NSNumber {
                    return Self.safeInt(n, in: 0...10_000_000)
                }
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
              let total = values.volumeTotalCapacity, total > 0 else {
            m.diskUsedGB = nil; m.diskFreeGB = nil
            m.diskTotalGB = nil; m.diskPurgeableGB = nil
            return
        }
        let totalBytes = Int64(total)
        let freeNow = min(max(Int64(values.volumeAvailableCapacity ?? 0), 0),
                          totalBytes)
        var available = values.volumeAvailableCapacityForImportantUsage ?? 0
        if available <= 0 { available = freeNow }
        // Available (incl. purgeable) can be reported above the
        // volume size; used must never go negative and free
        // must never exceed the disk it is free on.
        available = min(max(available, freeNow), totalBytes)
        let gb = 1_000_000_000.0
        m.diskTotalGB = Double(totalBytes) / gb
        m.diskFreeGB = Double(available) / gb
        m.diskUsedGB = Double(max(0, totalBytes - available)) / gb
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

    private func networkRates(now: Date,
                              primary: String?) -> (down: Double, up: Double)? {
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
                                 elapsed: now.timeIntervalSince(sampledAt),
                                 primary: primary)
    }

    static func networkRates(previous: [String: (received: UInt32, sent: UInt32)],
                             current: [String: (received: UInt32, sent: UInt32)],
                             elapsed: TimeInterval,
                             primary: String? = nil) -> (down: Double, up: Double)? {
        // A non-positive or very long elapsed (sleep, clock
        // change) makes any delta meaningless as a rate.
        guard elapsed > 0, elapsed <= 60 else { return nil }
        // Spike/reset cap: 32-bit counters wrap, and the
        // modulo delta handles a genuine wrap — but an
        // interface reset (driver reload, link renegotiation)
        // zeroes the counter, which modulo arithmetic reads
        // as ~4 GB transferred in one interval. No interface
        // on this Mac sustains more than ~10 Gbit/s, so a
        // per-interface delta past that bound for the elapsed
        // time is a reset, not traffic: that direction is
        // dropped for this sample instead of flashing a
        // multi-GB/s spike. If every direction is dropped,
        // the rate is unknown (nil), never a fake number.
        let maxPlausibleBytes = elapsed * 1_250_000_000
        var downBytes: UInt64 = 0
        var upBytes: UInt64 = 0
        var matched = false
        var counted = false
        for (name, now) in current {
            // Primary interface only, when it is among the
            // counters: summing every physical interface
            // double-counts bridged/virtual pairs carrying
            // the same traffic. No primary (or it vanished)
            // falls back to the sum, as before.
            if let primary, current[primary] != nil,
               name != primary {
                continue
            }
            guard let before = previous[name] else { continue }
            matched = true
            let down = UInt64(now.received &- before.received)
            let up = UInt64(now.sent &- before.sent)
            if Double(down) <= maxPlausibleBytes {
                downBytes += down
                counted = true
            }
            if Double(up) <= maxPlausibleBytes {
                upBytes += up
                counted = true
            }
        }
        guard matched, counted else { return nil }
        return (down: Double(downBytes) / elapsed / 1000,
                up: Double(upBytes) / elapsed / 1000)
    }
}

/// Formatting helpers shared by stats views (pure, testable).
enum StatsFormat {
    // Every Double → Int conversion clamps in Double first:
    // Int(hugeOrNaN) traps, and these values ultimately come
    // from system counters and Spotify's replies.
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(Int(min(100, max(0, value)).rounded()))%"
    }
    static func gb(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f GB", max(0, value))
    }
    static func rate(kbps: Double?) -> String {
        guard let kbps, kbps.isFinite else { return "—" }
        if kbps < 1 { return "0 KB/s" }
        if kbps < 1000 { return String(format: "%.0f KB/s", kbps) }
        return String(format: "%.1f MB/s", kbps / 1000)
    }
    static func minutes(_ value: Int?) -> String {
        guard let value, value > 0 else { return "—" }
        return "\(value / 60):\(String(format: "%02d", value % 60))"
    }
    static func trackTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(min(1_000_000, max(0, seconds)).rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}
