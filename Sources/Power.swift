import Foundation
import IOKit
import IOKit.pwr_mgt

struct BatteryInfo: Equatable {
    var percent = 0
    var plugged = false
    var charging = false
    var full = false
    var minutes: Int?        // tới khi đầy hoặc cạn
    var cycles = 0
    var systemWatts: Double? // cả máy đang dùng
    var batteryWatts = 0.0   // dương: đang sạc, âm: đang xả
    var adapterWatts: Int?

    static let keys = ["BatteryInstalled", "CurrentCapacity", "ExternalConnected", "IsCharging", "FullyCharged", "TimeRemaining",
                       "CycleCount", "Voltage", "Amperage", "PowerTelemetryData", "AdapterDetails"]

    /// nil nếu máy không có pin.
    init?(_ p: [String: Any]) {
        func int(_ d: [String: Any], _ k: String) -> Int64? { (d[k] as? NSNumber)?.int64Value }
        guard p["BatteryInstalled"] as? Bool == true, let c = int(p, "CurrentCapacity") else { return nil }
        percent = Int(c)
        plugged = p["ExternalConnected"] as? Bool ?? false
        charging = p["IsCharging"] as? Bool ?? false
        full = p["FullyCharged"] as? Bool ?? false
        // 65535 nghĩa là macOS chưa ước tính được.
        if let m = int(p, "TimeRemaining"), m > 0, m < 65535, charging || !plugged { minutes = Int(m) }
        cycles = Int(int(p, "CycleCount") ?? 0)
        batteryWatts = Double(int(p, "Voltage") ?? 0) * Double(int(p, "Amperage") ?? 0) / 1_000_000
        if let t = p["PowerTelemetryData"] as? [String: Any], let load = int(t, "SystemLoad"), load > 0 { systemWatts = Double(load) / 1000 }
        else if !plugged, batteryWatts < 0 { systemWatts = -batteryWatts }
        if plugged, let a = p["AdapterDetails"] as? [String: Any], let w = int(a, "Watts"), w > 0 { adapterWatts = Int(w) }
    }

    static func read() -> BatteryInfo? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var p: [String: Any] = [:]
        for k in keys { p[k] = IORegistryEntryCreateCFProperty(s, k as CFString, nil, 0)?.takeRetainedValue() }
        return BatteryInfo(p)
    }

    var state: String {
        if charging { return "Charging" + (minutes.map { ", full in \(formatMinutes($0))" } ?? "") }
        if plugged { return full ? "Full, plugged in" : "Plugged in, not charging" }
        return "On battery" + (minutes.map { ", about \(formatMinutes($0)) left" } ?? "")
    }
}

/// Độ chai pin đúng như trong Cài đặt của macOS. Lệnh này chậm nên chỉ gọi khi mở tab Điện năng.
struct BatteryHealth {
    let maximum: String
    let condition: String

    static func read() -> BatteryHealth? {
        (try? StartupManager.runProcess("/usr/sbin/system_profiler", ["SPPowerDataType"])).flatMap(parse)
    }
    static func parse(_ text: String) -> BatteryHealth? {
        func value(_ key: String) -> String? {
            text.split(separator: "\n").first { $0.contains(key + ":") }
                .flatMap { $0.split(separator: ":", maxSplits: 1).last }.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let m = value("Maximum Capacity") else { return nil }
        return BatteryHealth(maximum: m, condition: value("Condition") == "Normal" ? "Normal" : "Service recommended")
    }
}

func formatMinutes(_ m: Int) -> String {
    m < 60 ? "\(m) min" : m % 60 == 0 ? "\(m / 60) hr" : "\(m / 60) hr \(m % 60) min"
}
func formatWatts(_ w: Double) -> String { String(format: w < 10 ? "%.1f W" : "%.0f W", locale: Locale(identifier: "en_US"), w) }

// MARK: Điện năng theo ứng dụng

struct EnergySample {
    let pid: Int32
    let path: String
    let nanojoules: UInt64
}

struct AppEnergy: Identifiable, Equatable {
    let id: String
    let path: String
    let name: String
    let watts: Double
}

struct EnergyTracker {
    private var previous: [Int32: EnergySample] = [:]
    private var time: Date?

    mutating func update(_ samples: [EnergySample], at now: Date) -> [AppEnergy] {
        let old = previous, last = time
        previous = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        time = now
        guard let last, case let gap = now.timeIntervalSince(last), gap > 0.5, gap < 90 else { return [] }
        var watts: [String: Double] = [:]
        for s in samples {
            guard let o = old[s.pid], o.path == s.path, o.nanojoules <= s.nanojoules else { continue }
            watts[appPath(s.path) ?? s.path, default: 0] += Double(s.nanojoules - o.nanojoules) / 1e9 / gap
        }
        return watts.filter { $0.value >= 0.01 }.map {
            AppEnergy(id: "energy:" + $0.key, path: $0.key, name: displayName($0.key), watts: $0.value)
        }.sorted { $0.watts > $1.watts }
    }

    /// Chỉ thấy tiến trình của người dùng hiện tại.
    static func read() -> [EnergySample] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, n)).compactMap { pid in
            var info = rusage_info_v6()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            }
            guard rc == 0, let path = processPath(pid), !isSystemService(path) else { return nil }
            return EnergySample(pid: pid, path: path, nanojoules: info.ri_energy_nj)
        }
    }
}

func processPath(_ pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}
/// Dịch vụ của macOS. Safari và các app Apple nằm trong /System/…/Applications/ vẫn tính là ứng dụng.
func isSystemService(_ path: String) -> Bool {
    (path.hasPrefix("/System/") || path.hasPrefix("/usr/")) && !path.contains("/Applications/")
}
func displayName(_ path: String) -> String {
    let n = (path as NSString).lastPathComponent
    return n.hasSuffix(".app") ? (n as NSString).deletingPathExtension : n
}

// MARK: Ứng dụng ngăn máy ngủ

struct SleepBlocker: Identifiable, Equatable {
    let id: String
    let path: String
    let name: String
    var display: Bool   // giữ cả màn hình sáng
    var since: Date

    var detail: String {
        let m = max(0, Int(Date().timeIntervalSince(since) / 60))
        return (display ? "Keeping the display on" : "Keeping your Mac awake") + (m > 0 ? " for \(formatMinutes(m))" : "")
    }

    static func read() -> [SleepBlocker] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let d = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        return parse(d, path: processPath)
    }

    static func parse(_ all: [NSNumber: [[String: Any]]], path: (Int32) -> String?) -> [SleepBlocker] {
        let system: Set<String> = ["PreventUserIdleSystemSleep", "NoIdleSleepAssertion", "PreventSystemSleep"]
        let screen: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]
        var out: [String: SleepBlocker] = [:]
        for (pid, list) in all {
            // Tiến trình của macOS chỉ làm thay cho ứng dụng (ví dụ phát âm thanh) nên bỏ qua.
            guard let p = path(pid.int32Value), !isSystemService(p) else { continue }
            let key = appPath(p) ?? p
            for a in list {
                guard let type = a["AssertType"] as? String, system.contains(type) || screen.contains(type),
                      (a["AssertLevel"] as? NSNumber)?.intValue ?? 255 != 0 else { continue }
                let since = a["AssertStartWhen"] as? Date ?? Date()
                var b = out[key] ?? SleepBlocker(id: "sleep:" + key, path: key, name: displayName(key), display: false, since: since)
                b.display = b.display || screen.contains(type)
                b.since = min(b.since, since)
                out[key] = b
            }
        }
        return out.values.sorted { $0.since < $1.since }
    }
}
