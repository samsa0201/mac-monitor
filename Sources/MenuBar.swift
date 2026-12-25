import SwiftUI
import ServiceManagement

enum Metric: String, CaseIterable, Identifiable {
    case cpu = "CPU", gpu = "GPU", ram = "RAM", heat = "Temp", power = "Power", battery = "Battery"
    var id: String { rawValue }
    private var key: String { "menu." + rawValue }
    var shown: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? (self != .battery) }   // macOS đã có biểu tượng pin riêng
        nonmutating set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    func watts(_ s: Snapshot) -> Double? { self == .cpu ? s.power.cpu : self == .gpu ? s.power.gpu : nil }

    /// Nhãn nhỏ phía trên con số, ví dụ "CPU 2.5W".
    func barLabel(_ s: Snapshot) -> String {
        if self == .power { return s.battery?.plugged == false ? "On batt" : "Power in" }
        return watts(s).map { rawValue + " " + formatWatts($0).replacingOccurrences(of: " ", with: "") } ?? rawValue
    }
    func detail(_ s: Snapshot) -> String {
        if self == .power { return s.battery?.plugged == false ? "from battery" : "input" }
        return watts(s).map(formatWatts) ?? " "
    }

    func text(_ s: Snapshot) -> String? {
        switch self {
        case .cpu: return "\(Int(s.cpu.rounded()))%"
        case .gpu: return s.gpu.map { "\(Int($0.rounded()))%" }
        case .ram: return s.status.memoryTotal > 0 ? "\(Int((Double(s.status.memoryUsed) / Double(s.status.memoryTotal) * 100).rounded()))%" : nil
        case .heat: return s.temperature.map { "\(Int($0.rounded()))°" }
        case .power:
            // Cắm sạc thì hiện nguồn vào, dùng pin thì hiện mức cả máy đang rút.
            return (s.battery?.plugged == false ? s.power.system : s.power.input ?? s.battery?.systemWatts).map { "\(Int($0.rounded()))W" }
        case .battery: return s.battery.map { "\($0.percent)%" }
        }
    }
}

@MainActor
final class MenuBar: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var popover: NSPopover?
    private var drawn: [[String]] = []
    var openMain: () -> Void = {}

    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        update()
    }

    /// Chỉ vẽ lại khi con số hiển thị thật sự đổi.
    func update() {
        let s = Monitor.shared.snapshot
        let parts = Metric.allCases.filter(\.shown).compactMap { m in m.text(s).map { [m.barLabel(s), $0] } }
        guard parts != drawn || item.button?.image == nil else { return }
        drawn = parts
        item.button?.image = parts.isEmpty
            ? NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "Dọn Mac") : Self.draw(parts)
        item.button?.setAccessibilityLabel("Dọn Mac, " + parts.map { $0.joined(separator: " ") }.joined(separator: ", "))
    }

    private static func draw(_ parts: [[String]]) -> NSImage {
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.5, weight: .medium), .foregroundColor: NSColor.black]
        let big: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.black]
        // Bề rộng theo loại nhãn, không theo con số, để các biểu tượng khác không bị xê dịch.
        let widths = parts.map { p -> CGFloat in p[0].contains(" ") ? 44 : 30 }
        let image = NSImage(size: NSSize(width: widths.reduce(0, +), height: 22), flipped: false) { _ in
            var x: CGFloat = 0
            for (p, width) in zip(parts, widths) {
                defer { x += width }
                for (text, attrs, y) in [(p[0], small, 12.5), (p[1], big, 0.5)] as [(String, [NSAttributedString.Key: Any], CGFloat)] {
                    let w = (text as NSString).size(withAttributes: attrs).width
                    (text as NSString).draw(at: NSPoint(x: x + (width - w) / 2, y: y), withAttributes: attrs)
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func toggle() {
        if let p = popover, p.isShown { p.performClose(nil); return }
        guard let button = item.button else { return }
        let p = NSPopover()
        p.behavior = .transient
        p.delegate = self
        p.contentViewController = NSHostingController(rootView: MenuPanel(openMain: { [weak self] in
            self?.popover?.performClose(nil)
            self?.openMain()
        }, refresh: { [weak self] in self?.update() }))
        popover = p
        Monitor.shared.popoverShown = true
        Monitor.shared.sample(force: true)
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        p.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        Monitor.shared.popoverShown = false
        popover = nil   // bỏ hẳn giao diện để không tốn CPU khi đóng
    }
}

struct MenuPanel: View {
    @ObservedObject private var monitor = Monitor.shared
    let openMain: () -> Void
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(monitor.advice).font(.headline).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top) {
                ForEach(Metric.allCases) { m in
                    if let t = m.text(monitor.snapshot) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.rawValue).font(.caption).foregroundStyle(.secondary)
                            Text(t).font(.title3.weight(.semibold)).monospacedDigit().fixedSize()
                            Text(m.detail(monitor.snapshot)).font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let b = monitor.snapshot.battery { Text("Battery: \(b.state)").font(.callout).foregroundStyle(.secondary) }
            Sparkline(values: monitor.snapshot.history).frame(height: 36)
            Divider()
            Text("Top CPU use").font(.subheadline.weight(.semibold))
            ForEach(monitor.processes.prefix(5)) { ProcessRow(process: $0) }
            Divider()
            Settings(refresh: refresh)
            HStack {
                Button("Open Dọn Mac", action: openMain).buttonStyle(.borderedProminent)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }.padding(16).frame(width: 370)
    }
}

struct Settings: View {
    @ObservedObject private var monitor = Monitor.shared
    @State private var shown = Dictionary(uniqueKeysWithValues: Metric.allCases.map { ($0, $0.shown) })
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var note: String?
    let refresh: () -> Void
    private var installed: Bool {
        [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
            .contains { Bundle.main.bundlePath.hasPrefix($0.path + "/") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Show in the menu bar")
            HStack(spacing: 6) {
                ForEach(Metric.allCases) { m in
                    Toggle(m.rawValue, isOn: Binding(get: { shown[m] ?? true }, set: { shown[m] = $0; m.shown = $0; refresh() }))
                        .toggleStyle(.button).controlSize(.small).fixedSize()
                }
            }
            Toggle("Notify me when my Mac stays overloaded", isOn: Binding(get: { monitor.alerts }, set: { on in
                Task { note = await monitor.setAlerts(on) ? nil : "Allow notifications from Dọn Mac in System Settings." }
            }))
            Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    note = nil
                } catch { note = error.localizedDescription }
                atLogin = SMAppService.mainApp.status == .enabled
            })).disabled(!installed && !atLogin)
            if !installed { Text("Move the app to Applications to use this option.").font(.caption).foregroundStyle(.secondary) }
            if let note { Text(note).font(.caption).foregroundStyle(.orange) }
        }.font(.callout)
    }
}

struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            Path { p in
                guard values.count > 1 else { return }
                for (i, v) in values.enumerated() {
                    // Neo bên phải: điểm mới nhất luôn ở mép phải.
                    let x = g.size.width * (1 - CGFloat(values.count - 1 - i) / 59)
                    let y = g.size.height * (1 - CGFloat(min(100, max(0, v))) / 100)
                    if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
                }
            }.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        .background(alignment: .bottom) { Divider() }
        .accessibilityElement().accessibilityLabel("CPU over the last 3 minutes").help("CPU over the last 3 minutes, from 0 to 100%")
    }
}

struct ProcessRow: View {
    let process: ProcessUsage
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(process.name).lineLimit(1).truncationMode(.middle)
                if process.isSustained {
                    Text("Busy for \(plural(process.hotMinutes(), "minute"))" + (process.explanation.map { ". \($0)" } ?? "")).font(.caption).foregroundStyle(.orange)
                } else if let e = process.explanation {
                    Text(e).font(.caption).foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer()
            Text("\(Int(process.cpu.rounded()))%").monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
