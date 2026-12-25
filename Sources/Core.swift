import Foundation

/// Một dòng có thể dọn. `paths` là đúng những gì sẽ bị xoá, không hơn.
struct CleanItem: Identifiable {
    let id: String
    let name: String
    let paths: [URL]
    let size: Int64
    let inUse: Bool
    let recommended: Bool
}

struct CleanCategory: Identifiable {
    let id: String
    let title: String
    let detail: String
    let items: [CleanItem]
}

struct RunningApp {
    let bundleID: String
    let name: String
}

struct CleanResult {
    var processed: Int64 = 0
    var failures: [String] = []
    var skipped: [String] = []
}

struct Cleaner {
    let home: URL
    var now = Date()
    /// Ẩn mục quá nhỏ: dọn cũng không đáng kể, chỉ làm danh sách dài ra.
    var minSize: Int64 = 1_000_000
    let fm = FileManager.default

    var caches: URL { home.appendingPathComponent("Library/Caches") }
    var logs: URL { home.appendingPathComponent("Library/Logs") }
    var derived: URL { home.appendingPathComponent("Library/Developer/Xcode/DerivedData") }
    var npm: URL { home.appendingPathComponent(".npm") }
    var downloads: URL { home.appendingPathComponent("Downloads") }

    /// Cache tải lại tốn thời gian hoặc không rõ nguồn gốc thì không chọn sẵn.
    static let knownSafe: Set<String> = ["homebrew", "pip", "yarn", "go-build", "node-gyp", "typescript", "cocoapods"]

    // MARK: Quét (chỉ đọc)

    func scan(running: [RunningApp]) -> [CleanCategory] {
        [
            CleanCategory(id: "caches", title: "App caches",
                          detail: "Apps rebuild these when needed. The first launch afterwards may be slower.",
                          items: scanCaches(running)),
            CleanCategory(id: "logs", title: "Old logs",
                          detail: "Log files that haven’t changed in the last 7 days.",
                          items: scanLogs()),
            CleanCategory(id: "dev", title: "Developer tools",
                          detail: "Xcode build files and the npm cache. Your next build will take longer.",
                          items: scanDev(running)),
            CleanCategory(id: "installers", title: "Old installers in Downloads",
                          detail: ".dmg and .pkg files older than 30 days. Check them before you select any.",
                          items: scanInstallers()),
        ].filter { !$0.items.isEmpty }
    }

    private func scanCaches(_ running: [RunningApp]) -> [CleanItem] {
        children(caches).compactMap { url in
            let name = url.lastPathComponent
            // File lẻ trong Caches có thể là cơ sở dữ liệu đang mở nên bỏ qua.
            guard !Self.isSystem(name), isDirectory(url) else { return nil }
            let reverseDNS = name.split(separator: ".").count >= 3
            return item(name, [url], inUse: Self.isInUse(name, running),
                        recommended: reverseDNS || Self.knownSafe.contains(name.lowercased()))
        }.sorted { $0.size > $1.size }
    }

    private func scanLogs() -> [CleanItem] {
        let limit = now.addingTimeInterval(-7 * 86400)
        return children(logs).compactMap { url -> CleanItem? in
            guard !Self.isSystem(url.lastPathComponent) else { return nil }
            let old = regularFiles(url).filter { Self.isLog($0.lastPathComponent) && modified($0).map { $0 < limit } ?? false }
            return old.isEmpty ? nil : item(url.lastPathComponent, old, inUse: false, recommended: true)
        }.sorted { $0.size > $1.size }
    }

    private func scanDev(_ running: [RunningApp]) -> [CleanItem] {
        let xcode = running.contains { $0.bundleID == "com.apple.dt.Xcode" }
        var out = children(derived).compactMap {
            item("Xcode: " + $0.lastPathComponent, [$0], inUse: xcode, recommended: true)
        }
        let cache = npm.appendingPathComponent("_cacache")
        if isRealItem(cache), let i = item("npm cache", [cache], inUse: false, recommended: true) { out.append(i) }
        return out.sorted { $0.size > $1.size }
    }

    private func scanInstallers() -> [CleanItem] {
        let limit = now.addingTimeInterval(-30 * 86400)
        return children(downloads).compactMap { url -> CleanItem? in
            guard ["dmg", "pkg"].contains(url.pathExtension.lowercased()),
                  let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]),
                  let newest = [v.contentModificationDate, v.creationDate, v.addedToDirectoryDate].compactMap({ $0 }).max(),
                  newest < limit else { return nil }
            return item(url.lastPathComponent, [url], inUse: false, recommended: false)
        }.sorted { $0.size > $1.size }
    }

    // MARK: Dọn

    /// Kiểm tra lại từng đường dẫn ngay trước khi xoá, vì tình trạng có thể đã đổi từ lúc quét.
    func clean(_ items: [CleanItem], running: [RunningApp], remove: (URL) throws -> Void) -> CleanResult {
        var result = CleanResult()
        for item in items {
            for path in item.paths {
                guard isAllowed(path) else {
                    result.skipped.append("\(path.lastPathComponent): already gone, or not something this app may delete")
                    continue
                }
                if isCache(path), Self.isInUse(path.lastPathComponent, running) {
                    result.skipped.append("\(path.lastPathComponent): the app is open")
                    continue
                }
                if isInside(path, derived), running.contains(where: { $0.bundleID == "com.apple.dt.Xcode" }) {
                    result.skipped.append("\(path.lastPathComponent): Xcode is open")
                    continue
                }
                let bytes = size(path)
                do {
                    try remove(path)
                    result.processed += bytes
                } catch {
                    result.failures.append("\(path.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        return result
    }

    /// Chỉ cho phép đúng các vị trí app biết, không qua symlink.
    func isAllowed(_ url: URL) -> Bool {
        let path = url.standardizedFileURL
        guard path.path == url.path, isRealItem(path) else { return false }
        // Thư mục cha không được dẫn sang nơi khác qua symlink.
        let parent = path.deletingLastPathComponent()
        let relative = parent.path.dropFirst(home.path.count)
        guard parent.path == home.path || parent.path.hasPrefix(home.path + "/"),
              parent.resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path + relative else { return false }

        if parent.path == caches.path { return !Self.isSystem(path.lastPathComponent) && isDirectory(path) }
        if parent.path == derived.path { return true }
        if path.path == npm.appendingPathComponent("_cacache").path { return true }
        if parent.path == downloads.path { return ["dmg", "pkg"].contains(path.pathExtension.lowercased()) }
        if isInside(path, logs) {
            guard !isDirectory(path), Self.isLog(path.lastPathComponent),
                  let date = modified(path) else { return false }
            return date < now.addingTimeInterval(-7 * 86400)
        }
        return false
    }

    /// Chỉ nhận định dạng nhật ký (kể cả bản xoay vòng như a.log.1), không nhận .zip hay tài liệu.
    static func isLog(_ name: String) -> Bool {
        var n = name.lowercased() as NSString
        while !n.pathExtension.isEmpty, n.pathExtension == "gz" || n.pathExtension.allSatisfy(\.isNumber) {
            n = n.deletingPathExtension as NSString
        }
        return ["log", "ips", "crash", "diag", "asl"].contains(n.pathExtension)
    }

    static func isSystem(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix("com.apple.") || n.hasPrefix(".")
            || ["cloudkit", "familycircle", "familycircled", "geoservices", "passkit", "apple",
                "gamekit", "animoji", "sirientitycache", "phtphenotype", "softwareupdate", "askpermissiond"].contains(n)
    }

    /// Cố ý thận trọng: "Google" được coi là đang dùng khi com.google.Chrome đang mở.
    static func isInUse(_ name: String, _ running: [RunningApp]) -> Bool {
        let n = name.lowercased()
        return running.contains { app in
            let id = app.bundleID.lowercased()
            if !id.isEmpty, n == id || n.hasPrefix(id + ".") { return true }
            if n == app.name.lowercased() { return true }
            return id.split(separator: ".").contains { $0.count > 3 && $0 == n }
        }
    }

    // MARK: Tiện ích file

    private func isCache(_ url: URL) -> Bool { url.deletingLastPathComponent().path == caches.path }
    private func isInside(_ url: URL, _ root: URL) -> Bool { url.path.hasPrefix(root.path + "/") }

    private func isRealItem(_ url: URL) -> Bool {
        guard let type = try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory || type == .typeRegular
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
    }

    private func children(_ url: URL) -> [URL] {
        guard isRealItem(url), let names = try? fm.contentsOfDirectory(atPath: url.path) else { return [] }
        return names.map { url.appendingPathComponent($0) }.filter(isRealItem)
    }

    private func modified(_ url: URL) -> Date? {
        (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func item(_ name: String, _ paths: [URL], inUse: Bool, recommended: Bool) -> CleanItem? {
        let total = paths.reduce(Int64(0)) { $0 + size($1) }
        guard total > 0, total >= minSize else { return nil }
        // Phải dùng thư mục gốc để id của cache và log trùng tên không đụng nhau.
        return CleanItem(id: paths[0].path + "|" + name, name: name, paths: paths, size: total,
                         inUse: inUse, recommended: recommended && !inUse)
    }

    private func regularFiles(_ url: URL) -> [URL] {
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { return [url] }
        // Duyệt theo đường dẫn tương đối để giữ nguyên tiền tố của thư mục home.
        guard let e = fm.enumerator(atPath: url.path) else { return [] }
        var out: [URL] = []
        while let rel = e.nextObject() as? String {
            if e.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                out.append(url.appendingPathComponent(rel))
            }
        }
        return out
    }

    func size(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        func one(_ u: URL) -> Int64 {
            guard let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true else { return 0 }
            return Int64(v.totalFileAllocatedSize ?? 0)
        }
        var total = one(url)
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }) {
            for case let f as URL in e { total += one(f) }
        }
        return total
    }
}

// Giao diện tiếng Anh nên số cũng theo kiểu Anh, không phụ thuộc vùng của máy.
private let english = Locale(identifier: "en_US")
func formatBytes(_ n: Int64) -> String { n.formatted(.byteCount(style: .file, spellsOutZero: false).locale(english)) }
func formatMemory(_ n: Int64) -> String { n.formatted(.byteCount(style: .memory, spellsOutZero: false).locale(english)) }
func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
