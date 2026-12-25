import Foundation
import IOKit

struct ChipWatts: Equatable {
    var cpu: Double?
    var gpu: Double?
}

/// Công suất CPU và GPU từ bộ đếm năng lượng của chip Apple (nhóm "Energy Model").
/// Đây là API riêng của macOS nên tìm lúc chạy; không có thì app ẩn hai số này.
final class ChipPower {
    private typealias CopyChannels = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<CFTypeRef>?
    private typealias Samples = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias Integer = @convention(c) (CFDictionary, Int32) -> Int64

    private let subscription: CFTypeRef
    private let channels: CFMutableDictionary
    private let samples: Samples, delta: Delta, name: Text, unit: Text, integer: Integer
    private var previous: (CFDictionary, Date)?

    init?() {
        guard let lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY) else { return nil }
        func f<T>(_ n: String, _ t: T.Type) -> T? { dlsym(lib, n).map { unsafeBitCast($0, to: t) } }
        guard let copy = f("IOReportCopyChannelsInGroup", CopyChannels.self), let subscribe = f("IOReportCreateSubscription", Subscribe.self),
              let samples = f("IOReportCreateSamples", Samples.self), let delta = f("IOReportCreateSamplesDelta", Delta.self),
              let name = f("IOReportChannelGetChannelName", Text.self), let unit = f("IOReportChannelGetUnitLabel", Text.self),
              let integer = f("IOReportSimpleGetIntegerValue", Integer.self),
              let found = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let wanted = CFDictionaryCreateMutableCopy(nil, 0, found) else { return nil }
        var out: Unmanaged<CFMutableDictionary>?
        guard let s = subscribe(nil, wanted, &out, 0, nil)?.takeRetainedValue() else { return nil }
        subscription = s
        channels = wanted
        (self.samples, self.delta, self.name, self.unit, self.integer) = (samples, delta, name, unit, integer)
    }

    /// Công suất trung bình từ lần gọi trước.
    func read() -> ChipWatts? {
        joules().map { Self.watts($0.0, seconds: $0.1) } ?? nil
    }

    func joules() -> ([String: Double], Double)? {
        guard let now = samples(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        let time = Date()
        defer { previous = (now, time) }
        guard let (old, last) = previous, case let gap = time.timeIntervalSince(last), gap > 0.5, gap < 90,
              let d = delta(old, now, nil)?.takeRetainedValue() as? [String: Any], let list = d["IOReportChannels"] as? [CFDictionary] else { return nil }
        var out: [String: Double] = [:]
        for c in list {
            guard let n = name(c)?.takeUnretainedValue() as String? else { continue }
            let u = (unit(c)?.takeUnretainedValue() as String?) ?? ""
            guard let scale = ["mJ": 1e-3, "uJ": 1e-6, "nJ": 1e-9][u.trimmingCharacters(in: .whitespaces)] else { continue }
            out[n, default: 0] += Double(integer(c, 0)) * scale
        }
        return (out, gap)
    }

    /// Dùng kênh tổng "CPU Energy"/"GPU Energy", không cộng từng nhân để khỏi tính hai lần.
    static func watts(_ joules: [String: Double], seconds: Double) -> ChipWatts? {
        func total(_ suffix: String) -> Double? {
            let v = joules.filter { $0.key == suffix || $0.key.hasSuffix("_" + suffix) }.map(\.value)
            return v.isEmpty ? nil : max(0, v.reduce(0, +)) / seconds
        }
        guard seconds > 0 else { return nil }
        // Trên macOS 27 bộ đếm CPU đứng im. CPU không bao giờ dùng đúng 0 J, nên 0 nghĩa là không đo được.
        return ChipWatts(cpu: total("CPU Energy").flatMap { $0 > 0 ? $0 : nil }, gpu: total("GPU Energy"))
    }
}

/// Đọc cảm biến công suất từ SMC. Chỉ dùng lệnh đọc, không bao giờ ghi.
final class SMC {
    private var connection: io_connect_t = 0

    init?() {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        guard IOServiceOpen(s, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }
    deinit { IOServiceClose(connection) }

    /// Giá trị số thực của một khoá bốn ký tự, nil nếu máy không có khoá đó.
    func float(_ key: String) -> Double? {
        let code = key.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        // Lệnh 9 hỏi kiểu và cỡ dữ liệu, lệnh 5 đọc giá trị.
        guard let info = call(code, command: 9), Self.uint(info, 28) == 4, Self.uint(info, 32) == 0x666c_7420 /* "flt " */,
              let value = call(code, command: 5, size: 4) else { return nil }
        let v = Double(Float(bitPattern: Self.uint(value, 48)))
        return v.isFinite ? v : nil
    }

    /// Cấu trúc 80 byte của AppleSMC: khoá ở 0, cỡ ở 28, kiểu ở 32, kết quả ở 40, lệnh ở 42, dữ liệu ở 48.
    private func call(_ key: UInt32, command: UInt8, size: UInt32 = 0) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80), output = input, length = 80
        withUnsafeBytes(of: key) { input.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: size) { input.replaceSubrange(28..<32, with: $0) }
        input[42] = command
        guard IOConnectCallStructMethod(connection, 2, input, 80, &output, &length) == KERN_SUCCESS, output[40] == 0 else { return nil }
        return output
    }
    private static func uint(_ a: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(a[at + $1]) << (8 * UInt32($1)) }
    }
}

struct PowerFlow: Equatable {
    var input: Double?     // từ bộ sạc
    var volts: Double?
    var amps: Double?
    var system: Double?    // cả máy
    var cpu: Double?
    var gpu: Double?

    /// Giữ ba lần đo gần nhất; vừa cắm hoặc rút sạc thì bỏ số cũ để không trộn hai trạng thái.
    static func window(_ old: [PowerFlow], adding f: PowerFlow) -> [PowerFlow] {
        func fed(_ p: PowerFlow) -> Bool { (p.input ?? 0) > 0.5 }
        return Array(((old.last.map { fed($0) == fed(f) } ?? true ? old : []) + [f]).suffix(3))
    }

    /// Trung bình vài lần đo gần nhất, vì số tức thời nhảy rất mạnh.
    static func average(_ all: [PowerFlow]) -> PowerFlow {
        func mean(_ k: KeyPath<PowerFlow, Double?>) -> Double? {
            let v = all.compactMap { $0[keyPath: k] }
            return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
        }
        return PowerFlow(input: mean(\.input), volts: mean(\.volts), amps: mean(\.amps), system: mean(\.system), cpu: mean(\.cpu), gpu: mean(\.gpu))
    }
}

final class PowerMeter {
    private let chip = ChipPower()
    private let smc = SMC()
    private var recent: [PowerFlow] = []
    /// PP0b là đường cấp điện cho CPU. Đã đối chiếu bằng tải thật trên M3; chip khác có thể dùng khoá khác.
    private let cpuRail: String? = {
        var buf = [CChar](repeating: 0, count: 64), n = 64
        return sysctlbyname("machdep.cpu.brand_string", &buf, &n, nil, 0) == 0 && String(cString: buf) == "Apple M3" ? "PP0b" : nil
    }()

    func read() -> PowerFlow {
        var f = PowerFlow()
        let c = chip?.read()
        f.gpu = c?.gpu
        f.cpu = c?.cpu ?? cpuRail.flatMap { smc?.float($0) }
        f.input = smc?.float("PDTR").map { max(0, $0) }
        f.system = smc?.float("PSTR").map { max(0, $0) }
        f.volts = smc?.float("VD0R")
        f.amps = smc?.float("ID0R")
        recent = PowerFlow.window(recent, adding: f)
        return .average(recent)
    }
}
