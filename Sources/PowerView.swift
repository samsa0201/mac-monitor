import SwiftUI

struct PowerView: View {
    @ObservedObject private var monitor = Monitor.shared
    @State private var health: BatteryHealth?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Text(advice).font(.title3.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                let p = monitor.snapshot.power, b = monitor.snapshot.battery
                HStack(alignment: .top, spacing: 24) {
                    figure("Power in", b?.plugged == false ? "None" : p.input.map(formatWatts) ?? "Unknown", inputDetail(p, b))
                    figure("CPU", p.cpu.map(formatWatts) ?? "Unavailable", "\(Int(monitor.snapshot.cpu.rounded()))% busy")
                        .help("Measured on the CPU’s main supply line, averaged over about 9 seconds.")
                    figure("GPU", p.gpu.map(formatWatts) ?? "Unavailable", monitor.snapshot.gpu.map { "\(Int($0.rounded()))% busy" } ?? " ")
                        .help("From the chip’s own energy counter, averaged over about 9 seconds.")
                }
                HStack(alignment: .top, spacing: 24) {
                    figure("Whole Mac", (p.system ?? b?.systemWatts).map(formatWatts) ?? "Unknown", "All components")
                    if let b {
                        figure("Battery", "\(b.percent)%", b.state, bar: Double(b.percent) / 100, low: b.percent <= 20 && !b.plugged)
                        figure("Battery health", health?.maximum ?? "…", (health.map { $0.condition + ", " } ?? "") + plural(b.cycles, "charge cycle"))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            Divider()
            List {
                Section("Top power use") {
                    Text("CPU power for your own apps only. The display, graphics and macOS services aren’t included.").font(.callout).foregroundStyle(.secondary)
                    if monitor.energy.isEmpty { Text("Measuring…").foregroundStyle(.secondary) }
                    ForEach(monitor.energy.prefix(6)) { a in row(a.path, a.name, nil, formatWattsSmall(a.watts)) }
                }
                Section("Preventing sleep") {
                    if monitor.blockers.isEmpty { Text("No apps.").foregroundStyle(.secondary) }
                    ForEach(monitor.blockers) { b in row(b.path, b.name, b.detail, nil) }
                }
            }
            Divider()
            HStack {
                Text("Charge limit and Low Power Mode are in System Settings.").foregroundStyle(.secondary)
                Spacer()
                Button("Battery Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!) }
            }.padding(16)
        }
        .task { if health == nil { health = await Task.detached { BatteryHealth.read() }.value } }
    }

    private var advice: String {
        guard let b = monitor.snapshot.battery else { return "See how much power your apps use." }
        if !b.plugged, b.percent <= 20 { return "Battery is low. Quit power-hungry apps or plug in." }
        if !b.plugged, let x = monitor.blockers.first(where: { Date().timeIntervalSince($0.since) > 3600 }) { return "\(x.name) is preventing sleep, which can drain the battery while you’re away." }
        if b.plugged, b.full { return "Fully charged and plugged in. If you stay plugged in all day, an 80% charge limit is easier on the battery." }
        return b.plugged ? "Running on the charger." : "Running on battery."
    }

    private func inputDetail(_ p: PowerFlow, _ b: BatteryInfo?) -> String {
        if b?.plugged == false { return "Running on battery" }
        var parts: [String] = []
        if let v = p.volts, let a = p.amps, v > 1 { parts.append(String(format: "%.1f V, %.2f A", v, a)) }
        if let w = b?.adapterWatts { parts.append("\(w) W charger") }
        return parts.joined(separator: "\n")
    }

    private func formatWattsSmall(_ w: Double) -> String { w < 0.1 ? "under 0.1 W" : formatWatts(w) }

    private func figure(_ title: String, _ value: String, _ sub: String, bar: Double? = nil, low: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            if let bar { ProgressView(value: min(1, max(0, bar))).tint(low ? .orange : .accentColor).accessibilityLabel(title) }
            Text(sub).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ path: String, _ name: String, _ detail: String?, _ value: String?) -> some View {
        HStack {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if let value { Text(value).monospacedDigit().foregroundStyle(.secondary) }
        }
    }
}
