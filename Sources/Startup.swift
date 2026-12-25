import Foundation

/// Ứng dụng trong danh sách "Opens at login" của macOS.
struct LoginItem: Identifiable, Codable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let hidden: Bool
    var enabled = true
}

/// Tác vụ nền cài bằng file .plist của launchd.
struct LaunchJob: Identifiable, Equatable {
    enum Kind { case userAgent, sharedAgent, daemon }
    let id: String        // đường dẫn file .plist
    let label: String
    let kind: Kind
    let target: String    // chương trình hoặc script thật sự được chạy
    let missing: Bool     // chương trình đã bị gỡ, chỉ còn file .plist
    let enabled: Bool

    /// Tên app chứa chương trình nếu có, không thì dùng nhãn.
    var title: String { appPath(target).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? label }
    /// Daemon chạy bằng quyền root nên app chỉ cho xem.
    var canToggle: Bool { kind != .daemon }
}

/// Đường dẫn .app ngoài cùng chứa `path`.
func appPath(_ path: String) -> String? {
    if path.hasSuffix(".app"), !path.contains(".app/") { return path }
    guard let r = path.range(of: ".app/") else { return nil }
    return String(path[..<r.lowerBound]) + ".app"
}

/// Mọi mục khởi động của cùng một ứng dụng, dùng chung một công tắc.
struct StartupGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let path: String
    var item: LoginItem?
    var jobs: [LaunchJob] = []

    var toggleable: [LaunchJob] { jobs.filter(\.canToggle) }
    var canToggle: Bool { item != nil || !toggleable.isEmpty }
    var states: [Bool] { (item.map { [$0.enabled] } ?? []) + toggleable.map(\.enabled) }
    var enabled: Bool { canToggle ? states.contains(true) : jobs.contains(where: \.enabled) }

    var detail: String {
        var parts: [String] = []
        if item != nil { parts.append("Opens at login") }
        if !toggleable.isEmpty { parts.append("background task") }
        if jobs.contains(where: { !$0.canToggle }) { parts.append(canToggle ? "system service (view only)" : "system service") }
        let on = states.filter { $0 }.count
        let text = parts.joined(separator: ", ") + (on > 0 && on < states.count ? ". \(on) of \(states.count) on" : "")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    var warning: String? {
        if item.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? false || jobs.contains(where: \.missing) { return "Program no longer exists" }
        return item.flatMap { riskyLocation($0.path) }
    }

    static func make(_ items: [LoginItem], _ jobs: [LaunchJob]) -> [StartupGroup] {
        var groups: [String: StartupGroup] = [:]
        for i in items { groups[appPath(i.path) ?? i.path] = StartupGroup(id: i.path, title: i.name, path: i.path, item: i) }
        for j in jobs {
            let key = appPath(j.target) ?? j.id
            groups[key, default: StartupGroup(id: j.id, title: j.title, path: j.target)].jobs.append(j)
        }
        return groups.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
}

/// App khởi động từ nơi dễ bị xoá nhầm.
func riskyLocation(_ path: String) -> String? {
    if path.contains("/Downloads/") { return "Stored in Downloads" }
    if path.contains("/scratch-workspaces/") || path.hasPrefix("/tmp/") || path.hasPrefix("/private/") || path.contains("/.Trash/") { return "Stored in a temporary folder" }
    return nil
}

struct CommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    var needsAutomation: Bool { message.contains("-1743") }
}

struct StartupManager {
    typealias Runner = (_ tool: String, _ args: [String]) throws -> String
    var root = URL(fileURLWithPath: "/")
    var home = FileManager.default.homeDirectoryForCurrentUser
    var defaults = UserDefaults.standard
    var run: Runner = StartupManager.runProcess
    var exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    private var domain: String { "gui/\(getuid())" }
    private static let savedKey = "loginItemsTurnedOff"

    // MARK: Tác vụ nền

    func jobs() throws -> [LaunchJob] {
        let off = Self.parseDisabled(try run("/bin/launchctl", ["print-disabled", domain]))
        let places: [(URL, LaunchJob.Kind)] = [
            (home.appendingPathComponent("Library/LaunchAgents"), .userAgent),
            (root.appendingPathComponent("Library/LaunchAgents"), .sharedAgent),
            (root.appendingPathComponent("Library/LaunchDaemons"), .daemon),
        ]
        return places.flatMap { dir, kind in
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
                .filter { $0.hasSuffix(".plist") && !$0.hasPrefix("com.apple.") }
                .compactMap { job(dir.appendingPathComponent($0), kind, off) }
        }
    }

    private func job(_ file: URL, _ kind: LaunchJob.Kind, _ off: [String: Bool]) -> LaunchJob? {
        guard let data = try? Data(contentsOf: file),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = d["Label"] as? String, !label.isEmpty else { return nil }
        let args = d["ProgramArguments"] as? [String] ?? []
        let program = d["Program"] as? String ?? args.first ?? ""
        // `open App.app`, `node script.js`: thứ đáng quan tâm là tham số, không phải công cụ chạy nó.
        let wrappers: Set<String> = ["open", "node", "sh", "bash", "zsh", "env", "python3"]
        let isWrapper = wrappers.contains((program as NSString).lastPathComponent)
        let target = (isWrapper ? args.dropFirst().first { $0.hasPrefix("/") } : nil) ?? program
        let disabled = kind == .daemon ? (d["Disabled"] as? Bool ?? false) : (off[label] ?? (d["Disabled"] as? Bool ?? false))
        return LaunchJob(id: file.path, label: label, kind: kind, target: target,
                         missing: target.hasPrefix("/") && !exists(target), enabled: !disabled)
    }

    /// Trả về nhãn -> đang bị tắt hay không.
    static func parseDisabled(_ text: String) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.components(separatedBy: "=>")
            guard parts.count == 2 else { continue }
            let label = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if ["disabled", "true"].contains(value) { out[label] = true }
            if ["enabled", "false"].contains(value) { out[label] = false }
        }
        return out
    }

    /// Chỉ đổi cờ bật/tắt của launchd: không xoá file, không dừng tiến trình đang chạy.
    func set(_ job: LaunchJob, enabled: Bool) throws {
        guard job.canToggle else { throw CommandError(message: "This item needs administrator access.") }
        _ = try run("/bin/launchctl", [enabled ? "enable" : "disable", "\(domain)/\(job.label)"])
        let now = Self.parseDisabled(try run("/bin/launchctl", ["print-disabled", domain]))[job.label] ?? false
        guard now == !enabled else { throw CommandError(message: "macOS didn’t save the change for \(job.title).") }
    }

    func set(_ group: StartupGroup, enabled: Bool) throws {
        for job in group.toggleable where job.enabled != enabled { try set(job, enabled: enabled) }
        if let item = group.item, item.enabled != enabled { try set(item, enabled: enabled) }
    }

    // MARK: Mở khi đăng nhập

    static let listScript = """
    with timeout of 60 seconds
    tell application "System Events"
    set o to ""
    repeat with x in login items
    try
    set o to o & (name of x) & tab & (path of x) & tab & (hidden of x) & linefeed
    end try
    end repeat
    return o
    end tell
    end timeout
    """
    static let removeScript = """
    on run argv
    tell application "System Events" to delete (every login item whose path is (item 1 of argv))
    end run
    """
    static let addScript = """
    on run argv
    tell application "System Events" to make new login item at end of login items with properties {path:(item 1 of argv), hidden:((item 2 of argv) is "true")}
    end run
    """

    /// Gồm cả những mục đã tắt bằng app này để có thể bật lại.
    func loginItems() throws -> [LoginItem] {
        let on = Self.parseLoginItems(try run("/usr/bin/osascript", ["-e", Self.listScript]))
        let off = savedOff().filter { s in !on.contains { $0.path == s.path } }
        return (on + off).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func parseLoginItems(_ text: String) -> [LoginItem] {
        var seen = Set<String>()
        return text.split(separator: "\n").compactMap { line in
            let f = line.components(separatedBy: "\t")
            guard f.count == 3, f[1].hasPrefix("/"), seen.insert(f[1]).inserted else { return nil }
            return LoginItem(name: f[0], path: f[1], hidden: f[2] == "true")
        }
    }

    func set(_ item: LoginItem, enabled: Bool) throws {
        if enabled {
            guard exists(item.path) else { throw CommandError(message: "\(item.name) is no longer at \(item.path).") }
            _ = try run("/usr/bin/osascript", ["-e", Self.addScript, item.path, String(item.hidden)])
            save(savedOff().filter { $0.path != item.path })
        } else {
            // Lưu trước khi gỡ, để nếu có trục trặc thì vẫn còn thông tin bật lại.
            var copy = item
            copy.enabled = false
            save(savedOff().filter { $0.path != item.path } + [copy])
            _ = try run("/usr/bin/osascript", ["-e", Self.removeScript, item.path])
        }
    }

    private func savedOff() -> [LoginItem] {
        defaults.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([LoginItem].self, from: $0) } ?? []
    }
    private func save(_ items: [LoginItem]) { defaults.set(try? JSONEncoder().encode(items), forKey: Self.savedKey) }

    static func runProcess(_ tool: String, _ args: [String]) throws -> String {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        // App mở từ Finder không có locale, ps sẽ làm hỏng tên có dấu.
        p.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { $1 }
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let error = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw CommandError(message: String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: data, as: UTF8.self)
    }
}
