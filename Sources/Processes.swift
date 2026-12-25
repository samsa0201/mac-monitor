import Foundation

struct ProcessSample: Equatable {
    let pid: Int32
    let seconds: Double   // CPU tích luỹ
    let path: String
}

struct ProcessUsage: Identifiable, Equatable {
    let id: String        // "cpu:" + đường dẫn .app, hoặc chương trình nếu không thuộc app nào
    let name: String
    let cpu: Double       // 100 = trọn một nhân
    let hotSince: Date?

    func hotMinutes(_ now: Date = Date()) -> Int { hotSince.map { Int(now.timeIntervalSince($0) / 60) } ?? 0 }
    var isSustained: Bool { hotMinutes() >= ProcessTracker.sustainedMinutes }
    var explanation: String? { processExplanations[name.lowercased()] }
}

/// Đọc `ps -axo pid=,time=,comm=`. Dùng ps vì nó thấy cả tiến trình của hệ thống.
func parsePS(_ text: String) -> [ProcessSample] {
    text.split(separator: "\n").compactMap { line in
        let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard f.count == 3, let pid = Int32(f[0]) else { return nil }
        var seconds = 0.0
        for part in f[1].split(separator: ":") {
            guard let n = Double(part) else { return nil }
            seconds = seconds * 60 + n
        }
        return ProcessSample(pid: pid, seconds: seconds, path: f[2].trimmingCharacters(in: .whitespaces))
    }
}

/// Tính CPU giữa hai lần đo và nhớ thứ gì đã nóng liên tục từ bao giờ.
struct ProcessTracker {
    static let sustainedMinutes = 3
    static let hotStart = 50.0, hotEnd = 30.0
    private var previous: [Int32: ProcessSample] = [:]
    private var previousTime: Date?
    private var hot: [String: Date] = [:]

    mutating func update(_ samples: [ProcessSample], at now: Date) -> [ProcessUsage] {
        let last = previousTime, old = previous
        previous = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        previousTime = now
        // Lần đầu, hoặc vừa ngủ dậy: chưa có gì đáng tin để so.
        guard let last, case let gap = now.timeIntervalSince(last), gap > 0.5, gap < 90 else { hot = [:]; return [] }

        var cpu: [String: Double] = [:]
        for s in samples {
            // pid có thể được dùng lại cho chương trình khác.
            let before = old[s.pid].flatMap { $0.path == s.path && $0.seconds <= s.seconds ? $0.seconds : nil } ?? s.seconds
            cpu[appPath(s.path) ?? s.path, default: 0] += (s.seconds - before) / gap * 100
        }
        for (key, value) in cpu {
            if value >= Self.hotStart, hot[key] == nil { hot[key] = last }
            if value < Self.hotEnd { hot[key] = nil }
        }
        hot = hot.filter { cpu[$0.key] != nil }
        return cpu.filter { $0.value >= 0.5 }.map { key, value in
            var name = (key as NSString).lastPathComponent
            if name.hasSuffix(".app") { name = (name as NSString).deletingPathExtension }
            // Tiền tố để không trùng id với danh sách RAM trong cùng một List.
            return ProcessUsage(id: "cpu:" + key, name: name, cpu: value, hotSince: hot[key])
        }.sorted { $0.cpu > $1.cpu }
    }
}

let processExplanations: [String: String] = {
    let groups: [(String, [String])] = [
        ("Spotlight is indexing, usually settles by itself", ["mds", "mds_stores", "mdworker", "mdworker_shared", "corespotlightd", "spotlightknowledged", "spotlightknowledged.updater"]),
        ("Draws the screen; grows with windows, resolution and effects", ["windowserver"]),
        ("macOS is downloading system components", ["mobileassetd", "softwareupdated", "nsurlsessiond"]),
        ("Time Machine is backing up", ["backupd", "backupd-helper"]),
        ("Photos is analyzing your library, usually settles by itself", ["photoanalysisd", "mediaanalysisd", "photolibraryd"]),
        ("iCloud is syncing", ["cloudd", "bird", "fileproviderd"]),
        ("Siri and Shortcuts are preparing data", ["siriactionsd", "siriinferenced", "backgroundshortcutrunner", "duetexpertd"]),
        ("macOS is preparing AI models", ["anecompilerservice", "modelcatalogd"]),
        ("macOS is checking apps for security", ["syspolicyd", "xprotectservice", "xprotectremediator"]),
        ("Handles audio", ["coreaudiod"]),
        ("macOS is recording diagnostics for an app that hung or crashed", ["spindump", "reportcrash"]),
    ]
    return Dictionary(groups.flatMap { g in g.1.map { ($0, g.0) } }, uniquingKeysWith: { a, _ in a })
}()
