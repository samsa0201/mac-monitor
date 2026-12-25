import AppKit
import Darwin

struct AppMemory: Identifiable {
    let id: String        // đường dẫn .app
    let name: String
    let bytes: Int64
    let running: NSRunningApplication?
}

struct SystemStatus {
    var memoryTotal: Int64 = 0
    var memoryUsed: Int64 = 0
    var pressure = 1      // 1 bình thường, 2 cảnh báo, 4 nghiêm trọng
    var swapUsed: Int64 = 0
    var diskTotal: Int64 = 0
    var diskFree: Int64 = 0
    var uptimeDays = 0

    static func read() -> SystemStatus {
        var s = SystemStatus()
        s.memoryTotal = Int64(ProcessInfo.processInfo.physicalMemory)

        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if ok == KERN_SUCCESS {
            // Giống Activity Monitor: bộ nhớ app + wired + nén.
            let app = Int64(vm.internal_page_count) - Int64(vm.purgeable_count)
            s.memoryUsed = (app + Int64(vm.wire_count) + Int64(vm.compressor_page_count)) * Int64(getpagesize())
        }

        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { s.pressure = Int(level) }

        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { s.swapUsed = Int64(swap.xsu_used) }

        let home = FileManager.default.homeDirectoryForCurrentUser
        if let v = try? home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
            s.diskTotal = Int64(v.volumeTotalCapacity ?? 0)
            // Không dùng ...ForImportantUsage: nó bắt macOS tính lại phần có thể giải phóng, rất tốn CPU.
            s.diskFree = Int64(v.volumeAvailableCapacity ?? 0)
        }

        var boot = timeval()
        size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 {
            s.uptimeDays = Int(Date().timeIntervalSince1970 - Double(boot.tv_sec)) / 86400
        }
        return s
    }

    /// Gộp tiến trình con vào ứng dụng chứa nó. Chỉ thấy tiến trình của người dùng hiện tại.
    static func memoryByApp() -> [String: Int64] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var totals: [String: Int64] = [:]
        for pid in pids.prefix(max(0, n)) where pid > 0 {
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
            let path = String(cString: buf)
            guard let r = path.range(of: ".app/") else { continue }
            var info = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard rc == 0 else { continue }
            totals[String(path[..<r.lowerBound]) + ".app", default: 0] += Int64(info.ri_phys_footprint)
        }
        return totals
    }

    static func readApps() -> [AppMemory] {
        let running = NSWorkspace.shared.runningApplications
        return memoryByApp().sorted { $0.value > $1.value }.prefix(8).map { path, bytes in
            let app = running.first { $0.bundleURL?.path == path && $0.activationPolicy == .regular }
            return AppMemory(id: path, name: app?.localizedName ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                             bytes: bytes, running: app)
        }
    }

    func advice(load: Double, hot: ProcessUsage?, cpu: Double, top: ProcessUsage?) -> String {
        if memoryTotal == 0 { return "Checking your Mac…" }
        let diskLow = diskTotal > 0 && Double(diskFree) / Double(diskTotal) < 0.1
        if pressure >= 2 { return "Your Mac is low on memory. Quitting heavy apps will help more than clearing caches." }
        if let hot { return "\(hot.name) has kept the CPU busy for \(plural(hot.hotMinutes(), "minute")). \(hot.explanation.map { $0 + "." } ?? "If you don’t need it, try quitting it.")" }
        if load > Double(ProcessInfo.processInfo.activeProcessorCount) * 4 { return "Many background tasks are queued. This is common after a restart or update and usually settles by itself." }
        if diskLow { return "Your disk is almost full. Cleaning up now can help your Mac run more reliably." }
        if cpu >= 50, let top { return "The CPU is busy, mostly with \(top.name). \(top.explanation.map { $0 + "." } ?? "")" }
        if swapUsed > 2 << 30 { return "Your Mac is using the disk as extra memory (swap). If it feels slow, quit heavy apps or restart." }
        if uptimeDays >= 14 { return "Your Mac has been on for \(plural(uptimeDays, "day")). If it feels slow, try restarting." }
        return "Your Mac is running well. Cleaning up mainly frees disk space."
    }
}

func runningApps() -> [RunningApp] {
    NSWorkspace.shared.runningApplications.map { RunningApp(bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") }
}
