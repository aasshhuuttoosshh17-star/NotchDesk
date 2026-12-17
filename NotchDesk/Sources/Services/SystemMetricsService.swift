import Combine
import Darwin
import Foundation
import IOKit.ps

/// System monitoring. Sanctioned APIs only.
/// Temperature / fan: private SMC, model-dependent, can vanish — OMITTED.
/// Any field that cannot be read returns nil and the UI shows `n/a`, never
/// A fake number. Refresh is configurable; the service never
/// polls faster than the user asked.
/// @unchecked Sendable: @Published state is written on the
/// main queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class SystemMetricsService: ObservableObject, @unchecked Sendable {
    struct Metrics: Sendable {
        var cpuPercent: Double? // 0...100 across all cores
        var memoryUsedGB: Double?
        var memoryTotalGB: Double?
        var batteryPercent: Double?
        var batteryCharging: Bool?
        var diskFreeGB: Double?
        var diskTotalGB: Double?
        var networkDownKBps: Double?
        var networkUpKBps: Double?
        var gpuName: String?
    }

    @Published private(set) var metrics = Metrics()
    private var timer: Timer?
    private var lastCPU = host_cpu_load_info_data_t()
    /// False until the first sample has been taken: the first sample has no
    /// previous reading to delta against, so cpuPercent returns nil
    /// instead of the since-boot average.
    private var hasPreviousCPUSample = false
    /// Per-interface byte counters from the previous sample
    /// . Keyed by interface name because the kernel
    /// counters are 32-bit and wrap at 4 GB — wrap handling
    /// must happen per interface, before summing.
    private var lastNetworkCounters: [String: (received: UInt32, sent: UInt32)]?
    private var lastNetworkSampleAt: Date?

    func start(refreshSeconds: Int = 2) {
        stop()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(refreshSeconds, 1)), repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func refresh() {
        var m = Metrics()
        m.cpuPercent = cpuPercent()
        let mem = memoryInfo()
        m.memoryUsedGB = mem.used; m.memoryTotalGB = mem.total
        let batt = batteryInfo()
        m.batteryPercent = batt.level; m.batteryCharging = batt.charging
        let disk = diskInfo()
        m.diskFreeGB = disk.free; m.diskTotalGB = disk.total
        let network = networkRates()
        m.networkDownKBps = network?.down
        m.networkUpKBps = network?.up
        m.gpuName = gpuName()
        DispatchQueue.main.async { self.metrics = m }
    }

    // MARK: - CPU (host_statistics, sanctioned)

    private func cpuPercent() -> Double? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let user = Double(info.cpu_ticks.0) + Double(info.cpu_ticks.1)
        let system = Double(info.cpu_ticks.2)
        let idle = Double(info.cpu_ticks.3)
        let total = user + system + idle
        guard total > 0 else { return nil }
        // Delta against the previous sample so the number is a rate, not a
        // since-boot average. First sample after launch returns nil: there
        // is no previous reading to delta against (the old code
        // delta-ed against a zero struct, returning the since-boot average
        // while the comment claimed nil).
        guard hasPreviousCPUSample else {
            lastCPU = info
            hasPreviousCPUSample = true
            return nil
        }
        let prev = lastCPU
        let prevTotal = Double(prev.cpu_ticks.0) + Double(prev.cpu_ticks.1) + Double(prev.cpu_ticks.2) + Double(prev.cpu_ticks.3)
        let prevIdle = Double(prev.cpu_ticks.3)
        lastCPU = info
        let deltaTotal = total - prevTotal
        let deltaIdle = idle - prevIdle
        guard deltaTotal > 0 else { return nil }
        return max(0, min(100, (1 - deltaIdle / deltaTotal) * 100))
    }

    // MARK: - Memory (host_statistics64, sanctioned)

    private func memoryInfo() -> (used: Double?, total: Double?) {
        var size = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        var stats = vm_statistics64_data_t()
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
            }
        }
        guard kr == KERN_SUCCESS else { return (nil, nil) }
        // Sysconf, not the vm_page_size global: the global is a
        // mutable C var and not concurrency-safe under Swift 6.
        let page = Double(sysconf(Int32(_SC_PAGESIZE)))
        let total = Double(ProcessInfo.processInfo.physicalMemory) / 1e9
        // Inactive pages are reclaimable cache — Activity
        // monitor does not count them as used, and counting them
        // made NotchDesk report noticeably more memory use than
        // the system tool users compare against. Used is active
        // + wired + compressed, the same definition Activity
        // monitor uses.
        let used = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * page / 1e9
        return (used, total)
    }

    // MARK: - Battery (IOPowerSources, sanctioned)

    private func batteryInfo() -> (level: Double?, charging: Bool?) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              let source = list.first,
              let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any] else {
            return (nil, nil) // Desktop Mac: no battery — UI shows n/a
        }
        let level = (desc[kIOPSCurrentCapacityKey as String] as? Double)
        let charging = (desc[kIOPSIsChargingKey as String] as? Bool)
        return (level, charging)
    }

    // MARK: - Disk (FileManager, sanctioned)

    private func diskInfo() -> (free: Double?, total: Double?) {
        do {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
            let free = (attrs[.systemFreeSize] as? NSNumber)?.doubleValue
            let total = (attrs[.systemSize] as? NSNumber)?.doubleValue
            return (free.map { $0 / 1e9 }, total.map { $0 / 1e9 })
        } catch { return (nil, nil) }
    }

    // MARK: - Network (getifaddrs interface counters, sanctioned)

    /// Current per-interface byte counters for interfaces that
    /// are up and not loopback. nil when getifaddrs fails —
    /// the panel then shows n/a, never a fake number.
    /// Bytes traversing both a physical interface and a
    /// VPN/tunnel interface are the same traffic twice — a
    /// VPN's utun interface carries the decrypted packets
    /// while en0 carries the encrypted ones. Counting both
    /// inflates the rate whenever a VPN is active. So tunnel
    /// interfaces (utun*) are counted only when no physical
    /// interface is up at all (a VPN-only route); otherwise
    /// the physical interfaces are the whole story.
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
            if name.hasPrefix("utun") {
                tunnel[name] = entry
            } else {
                physical[name] = entry
            }
        }
        return physical.isEmpty ? tunnel : physical
    }

    /// Down/up rates since the previous sample. First sample
    /// returns nil (no previous reading to delta against —
    /// same rule as CPU).
    private func networkRates(now: Date = Date()) -> (down: Double, up: Double)? {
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

    /// Pure delta math: only interfaces present in both
    /// samples count (an interface appearing/disappearing
    /// mid-interval must not invent traffic), 32-bit wrap is
    /// unwound per interface, result in KB/s (1000 bytes —
    /// the unit network rates are conventionally quoted in;
    /// the panel formats MB/s from the same base).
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

    // MARK: - GPU name (best effort; nil is fine)

    private func gpuName() -> String? {
        // No sanctioned public API returns a friendly GPU name on Apple
        // silicon without IOKit matching; returning nil keeps the UI honest.
        nil
    }
}
