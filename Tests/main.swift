import Foundation

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("donmac-" + UUID().uuidString)
let home = base.appendingPathComponent("home")
defer { try? fm.removeItem(at: base) }
var failed = 0
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { failed += 1 } }
@discardableResult func file(_ rel: String, days: Double = 0) -> URL {
    let u = home.appendingPathComponent(rel)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(repeating: 1, count: 9000).write(to: u)
    let d = Date().addingTimeInterval(-days * 86400)
    try! fm.setAttributes([.modificationDate: d, .creationDate: d], ofItemAtPath: u.path)
    return u
}
func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }

let app = file("Library/Caches/com.foo.bar/a")
let apple = file("Library/Caches/com.apple.Safari/a")
let google = file("Library/Caches/Google/a")
let heavy = file("Library/Caches/ms-playwright/a")
let oldLog = file("Library/Logs/X/sub/old.log", days: 10)
let logZip = file("Library/Logs/X/bundle.zip", days: 10)
let db = file("Library/Caches/player.db.sqlite")
let newLog = file("Library/Logs/X/new.log")
let build = file("Library/Developer/Xcode/DerivedData/P-1/o")
let npmCache = file(".npm/_cacache/x")
let npmOther = file(".npm/keep")
let dmg = file("Downloads/old.dmg")
let doc = file("Documents/thesis.txt", days: 99)
let outside = base.appendingPathComponent("outside")
try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
try! Data("x".utf8).write(to: outside.appendingPathComponent("precious"))
try! fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.evil.link"), withDestinationURL: outside)

let chrome = [RunningApp(bundleID: "com.google.Chrome", name: "Google Chrome")]
let c = Cleaner(home: home, minSize: 0)
let cats = c.scan(running: chrome)
let items = cats.flatMap(\.items)
func named(_ n: String) -> CleanItem? { items.first { $0.name == n } }

check(named("com.foo.bar")?.recommended == true, "cache app được chọn sẵn")
check(named("com.apple.Safari") == nil, "bỏ qua cache của Apple")
check(named("com.evil.link") == nil, "bỏ qua symlink")
check(named("Google")?.inUse == true, "Google bị khoá khi Chrome mở")
check(named("ms-playwright")?.recommended == false, "cache không rõ không chọn sẵn")
check(named("X")?.paths.map(\.lastPathComponent) == ["old.log"], "chỉ lấy log cũ")
check(named("old.dmg") == nil, "bộ cài mới tải không bị liệt kê")
let later = Cleaner(home: home, now: Date().addingTimeInterval(40 * 86400), minSize: 0).scan(running: []).flatMap(\.items)
check(later.first { $0.name == "old.dmg" }?.recommended == false, "bộ cài cũ liệt kê, không chọn sẵn")

check(named("player.db.sqlite") == nil && !c.isAllowed(db), "bỏ qua file lẻ trong Caches")
check(!c.isAllowed(logZip), "cấm file không phải log")
check(Cleaner.isLog("a.log.1") && Cleaner.isLog("a.log.gz") && !Cleaner.isLog("a.1") && !Cleaner.isLog("a.zip"), "nhận dạng log xoay vòng")
check(Cleaner(home: home).scan(running: []).isEmpty, "ẩn mục dưới 1 MB")
check(!c.isAllowed(home), "cấm home")
check(!c.isAllowed(c.caches), "cấm thư mục Caches gốc")
check(!c.isAllowed(doc), "cấm Documents")
check(!c.isAllowed(npmOther), "cấm file npm khác")
check(!c.isAllowed(URL(fileURLWithPath: c.caches.path + "/../../Documents")), "cấm đường dẫn ..")
check(!c.isAllowed(newLog), "cấm log mới")

// Thư mục cha bị thay bằng symlink sau khi quét.
let home2 = base.appendingPathComponent("home2")
try! fm.createDirectory(at: home2.appendingPathComponent("Library"), withIntermediateDirectories: true)
try! fm.createSymbolicLink(at: home2.appendingPathComponent("Library/Caches"), withDestinationURL: outside)
check(!Cleaner(home: home2).isAllowed(home2.appendingPathComponent("Library/Caches/precious")), "cấm thư mục cha là symlink")

// Dọn mọi mục, kể cả mục đang dùng, để chắc rằng lớp kiểm tra cuối chặn được.
let r = c.clean(items, running: chrome) { try fm.removeItem(at: $0) }
check(!exists(app) && !exists(oldLog) && !exists(build) && !exists(npmCache), "đã xoá mục được phép")
check([apple, google, newLog, logZip, db, npmOther, dmg, doc, outside.appendingPathComponent("precious")].allSatisfy(exists), "giữ nguyên mọi thứ khác")
check(r.failures.isEmpty && r.skipped.count == 1 && r.processed > 0, "báo cáo kết quả đúng")

file("Library/Caches/com.err.app/a")
let bad = Cleaner(home: home, minSize: 0).scan(running: []).flatMap(\.items).filter { $0.name == "com.err.app" }
let r2 = c.clean(bad, running: []) { _ in throw CocoaError(.fileWriteNoPermission) }
check(r2.failures.count == 1 && r2.processed == 0, "lỗi xoá được báo, không tính dung lượng")

let xc = [RunningApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")]
let b2 = file("Library/Developer/Xcode/DerivedData/P-2/o")
_ = c.clean(c.scan(running: []).flatMap(\.items).filter { $0.name.hasPrefix("Xcode") }, running: xc) { try fm.removeItem(at: $0) }
check(exists(b2), "giữ DerivedData khi Xcode mở")

// MARK: Khởi động (launchctl và osascript được giả lập)
func plist(_ rel: String, _ d: [String: Any]) {
    let u = home.appendingPathComponent(rel)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: u)
}
plist("Library/LaunchAgents/a.plist", ["Label": "x.agent", "ProgramArguments": ["/usr/bin/open", "-W", "/Applications/Gone.app"]])
plist("Library/LaunchAgents/empty.plist", [:])
plist("Library/LaunchAgents/com.apple.z.plist", ["Label": "com.apple.z", "Program": "/bin/ls"])
plist("sys/Library/LaunchDaemons/d.plist", ["Label": "x.daemon", "Program": "/bin/ls"])
let suite = "donmac-test-" + UUID().uuidString
var offLabels: Set<String> = [], login = ["/Applications/Foo.app"], calls: [[String]] = [], ignoreChanges = false
var m = StartupManager(root: home.appendingPathComponent("sys"), home: home, defaults: UserDefaults(suiteName: suite)!)
m.exists = { $0 != "/Applications/Gone.app" }
m.run = { tool, args in
    calls.append(args)
    if args[0] == "print-disabled" { return offLabels.map { "\t\"\($0)\" => disabled\n" }.joined() }
    if args[0] == "disable" || args[0] == "enable" {
        let l = String(args[1].split(separator: "/").last!)
        if !ignoreChanges { if args[0] == "disable" { offLabels.insert(l) } else { offLabels.remove(l) } }
    }
    if args[0] == "-e" {
        if args[1] == StartupManager.listScript { return login.map { "Foo\t\($0)\tfalse\n" }.joined() }
        if args[1] == StartupManager.removeScript { login.removeAll { $0 == args[2] } }
        if args[1] == StartupManager.addScript { login.append(args[2]) }
    }
    return ""
}
let js = try! m.jobs()
check(js.map(\.label) == ["x.agent", "x.daemon"], "bỏ qua plist rỗng và mục của Apple")
check(js[0].missing && js[0].title == "Gone", "nhận ra app đã gỡ qua lệnh open")
try! m.set(js[0], enabled: false)
check(calls.contains(["disable", "gui/\(getuid())/x.agent"]) && !(try! m.jobs())[0].enabled, "tắt tác vụ nền")
try! m.set(js[0], enabled: true)
check((try! m.jobs())[0].enabled, "bật lại tác vụ nền")
check((try? m.set(js[1], enabled: false)) == nil && !offLabels.contains("x.daemon"), "không đụng daemon")
ignoreChanges = true
check((try? m.set(js[0], enabled: false)) == nil, "báo lỗi khi macOS không lưu")
let foo = try! m.loginItems()[0]
try! m.set(foo, enabled: false)
let offItem = try! m.loginItems()
check(login.isEmpty && offItem.count == 1 && !offItem[0].enabled, "app đã tắt vẫn hiện để bật lại")
try! m.set(offItem[0], enabled: true)
check(login == ["/Applications/Foo.app"] && (try! m.loginItems()) == [foo], "bật lại app khi đăng nhập")
check(StartupManager.parseDisabled("\"a\" => enabled\n\"b\" => true\nrác") == ["a": false, "b": true], "đọc cả hai kiểu đầu ra launchctl")

// Gộp theo ứng dụng
ignoreChanges = false
func job(_ l: String, _ k: LaunchJob.Kind, _ t: String, _ on: Bool = true) -> LaunchJob { LaunchJob(id: "/p/\(l)", label: l, kind: k, target: t, missing: false, enabled: on) }
let oplus = "/Applications/O+Connect.app"
let gs = StartupGroup.make([LoginItem(name: "O+ Connect", path: oplus, hidden: false)],
    [job("o.rc", .sharedAgent, oplus + "/Contents/Library/LoginItems/r.app/Contents/MacOS/r"), job("o.core", .daemon, oplus + "/Contents/d"), job("warp", .daemon, "/Applications/W.app/x")])
check(gs.count == 2 && gs[0].jobs.count == 2 && gs[0].item != nil, "gộp ba mục của O+ Connect")
check(gs[0].canToggle && !gs[1].canToggle, "nhóm chỉ có daemon thì chỉ xem")
login = [oplus]; offLabels = []
try! m.set(gs[0], enabled: false)
check(login.isEmpty && offLabels == ["o.rc"], "một công tắc tắt mọi mục được phép")
let half = StartupGroup.make([LoginItem(name: "O", path: oplus, hidden: false, enabled: false)], [job("o.rc", .sharedAgent, oplus + "/x")])[0]
check(half.enabled && half.detail.contains("1 of 2 on"), "nhóm tắt dở vẫn hiện đang bật")
check(riskyLocation("/Users/a/Downloads/S.app") != nil && riskyLocation("/Applications/S.app") == nil, "cảnh báo vị trí dễ bị xoá")
UserDefaults.standard.removePersistentDomain(forName: suite)

// MARK: CPU theo tiến trình
let ps = parsePS("  12   1:30.50 /usr/libexec/mds\n 7 728:44.12 /Applications/My App.app/Contents/MacOS/My App\n 9 1:02:03 x\nrác\n")
check(ps.map(\.seconds) == [90.5, 43724.12, 3723] && ps[1].path.hasSuffix("MacOS/My App"), "đọc đầu ra ps")
var tr = ProcessTracker()
let t0 = Date().addingTimeInterval(-600)
func at(_ s: Double, _ list: [(Int32, Double, String)]) -> [ProcessUsage] { tr.update(list.map { ProcessSample(pid: $0.0, seconds: $0.1, path: $0.2) }, at: t0.addingTimeInterval(s)) }
let A = "/Applications/A.app/Contents/MacOS/A", H = "/Applications/A.app/Contents/Helpers/H.app/Contents/MacOS/H"
check(at(0, [(1, 100, A), (2, 5, H)]).isEmpty, "lần đo đầu chưa có số")
let u1 = at(10, [(1, 104, A), (2, 8, H), (3, 500, "/bin/new")])
check(u1.count == 1 && u1[0].name == "A" && abs(u1[0].cpu - 70) < 0.01, "gộp tiến trình con, tiến trình mới không tính vọt")
check(u1[0].id == "cpu:/Applications/A.app", "id không trùng danh sách RAM")
check(u1[0].hotSince == t0, "ghi lúc bắt đầu nóng")
let u2 = at(20, [(1, 108, A), (2, 8, H)])
check(u2[0].hotSince == t0 && u2[0].isSustained, "nóng liên tục thì giữ mốc cũ")
check(at(30, [(1, 109, A), (2, 8, H)])[0].hotSince == nil, "nguội thì xoá mốc")
check(at(40, [(1, 3, "/bin/reused"), (2, 8, H)]).isEmpty, "pid dùng lại không ra số sai")
check(at(400, [(1, 300, "/bin/reused")]).isEmpty, "bỏ qua khoảng máy ngủ")

// MARK: Pin và điện năng
func bat(_ d: [String: Any]) -> BatteryInfo? { BatteryInfo(["BatteryInstalled": true, "CurrentCapacity": 80, "Voltage": 12000].merging(d) { $1 }) }
check(BatteryInfo(["BatteryInstalled": false]) == nil && BatteryInfo([:]) == nil, "máy không có pin")
let onBattery = bat(["ExternalConnected": false, "Amperage": NSNumber(value: UInt64(bitPattern: -1000)), "TimeRemaining": 90])!
check(onBattery.batteryWatts == -12 && onBattery.systemWatts == 12, "dòng xả âm lưu dạng không dấu")
check(onBattery.state == "On battery, about 1 hr 30 min left", "thời gian còn lại")
let plug = bat(["ExternalConnected": true, "FullyCharged": true, "TimeRemaining": 65535, "PowerTelemetryData": ["SystemLoad": 19117], "AdapterDetails": ["Watts": 100]])!
check(plug.minutes == nil && plug.adapterWatts == 100 && abs(plug.systemWatts! - 19.117) < 0.001 && plug.state.hasPrefix("Full"), "đang cắm sạc")
check(BatteryHealth.parse("  Condition: Normal\n  Maximum Capacity: 87%\n")?.maximum == "87%" && BatteryHealth.parse("") == nil, "đọc độ chai pin")
check(isSystemService("/usr/libexec/x") && isSystemService("/System/Library/CoreServices/WindowManager.app/x") && !isSystemService("/System/Applications/Music.app/x") && !isSystemService("/Applications/A.app/x"), "phân biệt dịch vụ macOS và ứng dụng")
var en = EnergyTracker()
_ = en.update([EnergySample(pid: 1, path: A, nanojoules: 0), EnergySample(pid: 2, path: H, nanojoules: 0)], at: t0)
let e1 = en.update([EnergySample(pid: 1, path: A, nanojoules: 10_000_000_000), EnergySample(pid: 2, path: H, nanojoules: 5_000_000_000), EnergySample(pid: 3, path: "/bin/n", nanojoules: 9_000_000_000)], at: t0.addingTimeInterval(10))
check(e1.count == 1 && e1[0].name == "A" && abs(e1[0].watts - 1.5) < 1e-9, "công suất gộp theo ứng dụng")
let old = Date().addingTimeInterval(-7200)
let bl = SleepBlocker.parse([1: [["AssertType": "NoIdleSleepAssertion", "AssertStartWhen": old], ["AssertType": "NoDisplaySleepAssertion", "AssertStartWhen": Date()]],
                             2: [["AssertType": "PreventUserIdleSystemSleep"]], 3: [["AssertType": "UserIsActive"]]],
                            path: { [1: A, 2: "/usr/sbin/coreaudiod", 3: "/Applications/B.app/x"][$0] })
check(bl.count == 1 && bl[0].display && bl[0].detail == "Keeping the display on for 2 hr", "ứng dụng ngăn máy ngủ")

let w1 = ChipPower.watts(["CPU Energy": 0, "PCPU": 0, "GPU Energy": 6], seconds: 3)
check(w1 == ChipWatts(cpu: nil, gpu: 2), "bộ đếm CPU đứng im không bị hiện thành 0 W")
check(ChipPower.watts(["CPU Energy": 9, "PCPU": 7, "PCPU0": 3], seconds: 3) == ChipWatts(cpu: 3, gpu: nil), "không cộng trùng từng nhân")
let avgFlow = PowerFlow.average([PowerFlow(input: 10, cpu: nil), PowerFlow(input: 20, cpu: 4)])
check(avgFlow.input == 15 && avgFlow.cpu == 4 && avgFlow.gpu == nil, "trung bình bỏ qua lần thiếu số")
let kept = [15.0, 16, 17, 18].reduce([PowerFlow]()) { PowerFlow.window($0, adding: PowerFlow(input: $1)) }
check(kept.map(\.input) == [16, 17, 18], "giữ ba lần đo gần nhất")
check(PowerFlow.window(kept, adding: PowerFlow(input: 0.001)).count == 1, "rút sạc thì bỏ số cũ")
check(PowerFlow.window([PowerFlow(input: 0)], adding: PowerFlow(input: 20)).count == 1, "cắm sạc thì bỏ số cũ")

print(failed == 0 ? "Tất cả đều đạt" : "\(failed) lỗi")
try? fm.removeItem(at: base)
exit(failed == 0 ? 0 : 1)
