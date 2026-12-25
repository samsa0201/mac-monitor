import AppKit
import IOKit
import IOKit.ps
import UserNotifications

struct Snapshot {
    var status = SystemStatus()
    var cpu = 0.0             // 0...100, toàn máy
    var gpu: Double?
    var temperature: Double?
    var battery: BatteryInfo?
    var power = PowerFlow()
    var load = 0.0
    var history: [Double] = []
}

/// Chỉ dùng trên một hàng đợi nối tiếp.
final class Sampler: @unchecked Sendable {
    private var ticks: host_cpu_load_info?
    private var tracker = ProcessTracker()
    private var energyTracker = EnergyTracker()
    private lazy var meter = PowerMeter()
    private lazy var sensors = TemperatureSensors()

    func cpu() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        defer { ticks = info }
        guard let old = ticks else { return nil }
        // Bộ đếm 32 bit có thể quay vòng nên dùng &-.
        let user = Double(info.cpu_ticks.0 &- old.cpu_ticks.0), sys = Double(info.cpu_ticks.1 &- old.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- old.cpu_ticks.2), nice = Double(info.cpu_ticks.3 &- old.cpu_ticks.3)
        let total = user + sys + idle + nice
        return total > 0 ? (total - idle) / total * 100 : nil
    }

    func gpu() -> Double? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var best: Double?
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            if let p = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, nil, 0)?.takeRetainedValue() as? [String: Any],
               let v = (p["Device Utilization %"] as? NSNumber)?.doubleValue { best = max(best ?? 0, v) }
        }
        return best
    }

    func power() -> PowerFlow { meter.read() }
    func temperature() -> Double? { sensors?.average() }

    func energy() -> [AppEnergy] { energyTracker.update(EnergyTracker.read(), at: Date()) }

    func processes() -> [ProcessUsage]? {
        guard let text = try? StartupManager.runProcess("/bin/ps", ["-axo", "pid=,time=,comm="]) else { return nil }
        return tracker.update(parsePS(text), at: Date())
    }
}

/// Cảm biến nhiệt của chip Apple. Đây là API riêng của macOS nên tìm lúc chạy; không có thì ẩn nhiệt độ.
final class TemperatureSensors {
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Int32
    private typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias FloatValue = @convention(c) (CFTypeRef, Int32) -> Double

    private let client: CFTypeRef
    private let services: [CFTypeRef]
    private let copyEvent: CopyEvent
    private let floatValue: FloatValue

    init?() {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return nil }
        func f<T>(_ name: String, _ type: T.Type) -> T? { dlsym(lib, name).map { unsafeBitCast($0, to: type) } }
        guard let create = f("IOHIDEventSystemClientCreate", Create.self),
              let match = f("IOHIDEventSystemClientSetMatching", SetMatching.self),
              let copyServices = f("IOHIDEventSystemClientCopyServices", CopyServices.self),
              let property = f("IOHIDServiceClientCopyProperty", CopyProperty.self),
              let event = f("IOHIDServiceClientCopyEvent", CopyEvent.self),
              let value = f("IOHIDEventGetFloatValue", FloatValue.self),
              let c = create(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
        _ = match(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let all = (copyServices(c)?.takeRetainedValue() as? [AnyObject]) ?? []
        services = all.filter { ((property($0, "Product" as CFString)?.takeRetainedValue() as? String) ?? "").contains("tdie") }
        guard !services.isEmpty else { return nil }
        client = c
        copyEvent = event
        floatValue = value
    }

    func average() -> Double? {
        let v = services.compactMap { copyEvent($0, 15, 0, 0)?.takeRetainedValue() }.map { floatValue($0, 15 << 16) }.filter { $0 > 5 && $0 < 130 }
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }
}

@MainActor
final class Monitor: ObservableObject {
    static let shared = Monitor()
    static let interval = 3.0

    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var processes: [ProcessUsage] = []
    @Published private(set) var apps: [AppMemory] = []
    @Published private(set) var energy: [AppEnergy] = []
    @Published private(set) var blockers: [SleepBlocker] = []
    @Published var alerts = UserDefaults.standard.bool(forKey: "alerts") {
        didSet { UserDefaults.standard.set(alerts, forKey: "alerts") }
    }
    var popoverShown = false
    var onUpdate: (() -> Void)?

    private let queue = DispatchQueue(label: "donmac.sampler", qos: .utility)
    private let sampler = Sampler()
    private var timer: Timer?
    private var tick = 0
    private var pressureSince: Date?
    private var notified: [String: Date] = [:]

    var advice: String { snapshot.status.advice(load: snapshot.load, hot: processes.first(where: \.isSustained),
                                                      cpu: snapshot.history.suffix(5).reduce(0, +) / Double(max(1, min(5, snapshot.history.count))), top: processes.first) }

    /// Phần tốn kém chỉ đo dày khi có người đang xem.
    private var watched: Bool { popoverShown || (NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }) }

    func start() {
        guard timer == nil else { return }
        let c = NSWorkspace.shared.notificationCenter
        c.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Monitor.shared.pause() } }
        c.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Monitor.shared.resume() } }
        // macOS báo ngay khi cắm hoặc rút sạc, không phải chờ tới lượt đo pin.
        if let source = IOPSCreateLimitedPowerNotification({ _ in MainActor.assumeIsolated { Monitor.shared.sample(force: true) } }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        resume()
    }
    private func pause() { timer?.invalidate(); timer = nil }
    private func resume() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.interval, repeats: true) { _ in MainActor.assumeIsolated { Monitor.shared.sample() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        sample(force: true)
        // CPU và điện năng cần hai lần đo mới ra số, nên đo lại sớm.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { Monitor.shared.sample(force: true) } }
    }

    func sample(force: Bool = false) {
        let details = force || tick % (watched ? 2 : 10) == 0
        let memory = details && (force || watched)
        let heat = force || tick % 3 == 0
        tick += 1
        let sampler = sampler
        queue.async {
            let status = SystemStatus.read()
            let cpu = sampler.cpu(), gpu = sampler.gpu(), power = sampler.power()
            let temperature = heat ? sampler.temperature() : nil
            let battery = heat ? BatteryInfo.read() : nil
            let processes = details ? sampler.processes() : nil
            let apps = memory ? SystemStatus.readApps() : nil
            let energy = memory ? sampler.energy() : []
            let blockers = memory ? SleepBlocker.read() : nil
            var load = [0.0]
            getloadavg(&load, 1)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    var s = self.snapshot
                    s.status = status
                    s.gpu = gpu
                    s.power = power
                    s.load = load[0]
                    if heat { s.temperature = temperature; s.battery = battery }
                    if let cpu { s.cpu = cpu; s.history = (s.history + [cpu]).suffix(60) }
                    self.snapshot = s
                    if let processes, !processes.isEmpty { self.processes = processes }
                    if let apps { self.apps = apps }
                    if !energy.isEmpty { self.energy = energy }
                    if let blockers { self.blockers = blockers }
                    self.checkAlerts()
                    self.onUpdate?()
                }
            }
        }
    }

    // MARK: Cảnh báo

    func setAlerts(_ on: Bool) async -> Bool {
        guard on else { alerts = false; return true }
        let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
        alerts = ok
        return ok
    }

    private func checkAlerts() {
        pressureSince = snapshot.status.pressure >= 2 ? (pressureSince ?? Date()) : nil
        guard alerts else { return }
        if let since = pressureSince, Date().timeIntervalSince(since) > 180 {
            notify("ram", "Your Mac is low on memory", apps.first.map { "Using the most: \($0.name), \(formatMemory($0.bytes))." } ?? "Quit apps that use a lot of memory.")
        }
        if let p = processes.first(where: \.isSustained) {
            notify(p.id, "\(p.name) has kept the CPU busy for \(plural(p.hotMinutes(), "minute"))", p.explanation ?? "If you don’t need it, try quitting it.")
        }
    }

    private func notify(_ key: String, _ title: String, _ body: String) {
        if let last = notified[key], Date().timeIntervalSince(last) < 3600 { return }
        notified[key] = Date()
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: c, trigger: nil))
    }
}
