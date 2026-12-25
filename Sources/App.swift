import SwiftUI
import ServiceManagement

@main
enum Entry {
    static func main() {
        // `DonMac --scan`: in kết quả quét ra terminal, không xoá gì.
        if CommandLine.arguments.contains("--scan") {
            let s = SystemStatus.read()
            print("RAM \(formatMemory(s.memoryUsed))/\(formatMemory(s.memoryTotal)), pressure \(s.pressure), swap \(formatMemory(s.swapUsed)), free \(formatBytes(s.diskFree))")
            for a in SystemStatus.readApps() { print("  \(formatMemory(a.bytes))\t\(a.name)") }
            for c in Cleaner(home: FileManager.default.homeDirectoryForCurrentUser).scan(running: runningApps()) {
                print("\n\(c.title)")
                for i in c.items { print("  \(i.recommended ? "[x]" : "[ ]") \(formatBytes(i.size))\t\(i.name)\(i.inUse ? " (in use)" : "")") }
            }
            return
        }
        // `DonMac --startup`: in mục khởi động, không đổi gì.
        if CommandLine.arguments.contains("--startup") {
            let m = StartupManager()
            do {
                for i in try m.loginItems() { print(i.enabled ? "on" : "off", i.name, i.path, separator: "\t") }
                for j in try m.jobs() { print(j.enabled ? "on" : "off", j.title, j.label, "\(j.kind)", j.missing ? "PROGRAM MISSING" : "", separator: "\t") }
            } catch { print("Error: \(error.localizedDescription)") }
            return
        }
        // `DonMac --open-at-login`: bật Dọn Mac mở khi đăng nhập.
        if CommandLine.arguments.contains("--open-at-login") {
            do { try SMAppService.mainApp.register() } catch { print("Error: \(error.localizedDescription)") }
            print("Open at login:", SMAppService.mainApp.status == .enabled ? "on" : "not on (\(SMAppService.mainApp.status.rawValue))")
            return
        }
        // `DonMac --startup-off TÊN`: giống gạt công tắc tắt trong tab Khởi động.
        if let i = CommandLine.arguments.firstIndex(of: "--startup-off"), i + 1 < CommandLine.arguments.count {
            let m = StartupManager()
            do {
                let found = StartupGroup.make(try m.loginItems(), try m.jobs()).filter { $0.title == CommandLine.arguments[i + 1] && $0.canToggle }
                guard found.count == 1 else { print("No single item with that name."); return }
                try m.set(found[0], enabled: false)
                print("Turned off at login:", found[0].title)
            } catch { print("Error: \(error.localizedDescription)") }
            return
        }
        DonMacApp.main()
    }
}

struct DonMacApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        Window("Dọn Mac", id: "main") {
            TabView {
                MonitorView().tabItem { Text("Monitor") }
                PowerView().tabItem { Text("Power") }
                ContentView().tabItem { Text("Clean Up") }
                StartupView().tabItem { Text("Startup") }
            }.modifier(CaptureOpenWindow(delegate: delegate))
        }
            .defaultSize(width: 680, height: 720)
    }
}

/// Cho phép thanh menu mở lại cửa sổ sau khi nó đã đóng.
struct CaptureOpenWindow: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let delegate: Delegate
    func body(content: Content) -> some View {
        content.onAppear { delegate.openWindow = { openWindow(id: "main") } }
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    var openWindow: () -> Void = {}
    private var menu: MenuBar?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        let bar = MenuBar()
        bar.openMain = { [weak self] in self?.showMain() }
        Monitor.shared.onUpdate = { [weak bar] in bar?.update() }
        menu = bar
        Monitor.shared.start()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            guard let w = n.object as? NSWindow, w.canBecomeMain else { return }
            // Đóng cửa sổ thì chỉ còn biểu tượng trên thanh menu.
            MainActor.assumeIsolated { _ = NSApp.setActivationPolicy(.accessory) }
        }
        if atLogin { DispatchQueue.main.async { NSApp.windows.filter(\.canBecomeMain).forEach { $0.close() } } }
    }

    func showMain() {
        NSApp.setActivationPolicy(.regular)
        openWindow()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMain() }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor
final class Model: ObservableObject {
    @Published var categories: [CleanCategory] = []
    @Published var selected: Set<String> = []
    @Published var busy: String?
    @Published var message: String?
    @Published var problems: [String] = []

    let cleaner = Cleaner(home: FileManager.default.homeDirectoryForCurrentUser)
    var chosen: [CleanItem] { categories.flatMap(\.items).filter { selected.contains($0.id) && !$0.inUse } }
    var chosenSize: Int64 { chosen.reduce(0) { $0 + $1.size } }

    func scan() async {
        guard busy == nil else { return }
        busy = "Scanning…"
        await loadCategories()
        busy = nil
    }

    private func loadCategories() async {
        let cleaner = Cleaner(home: cleaner.home), running = runningApps()
        categories = await Task.detached { cleaner.scan(running: running) }.value
        selected = Set(categories.flatMap(\.items).filter(\.recommended).map(\.id))
    }

    func clean(permanently: Bool) async {
        guard busy == nil else { return }
        let items = chosen, cleaner = Cleaner(home: cleaner.home), running = runningApps()
        busy = "Cleaning…"
        let r = await Task.detached {
            cleaner.clean(items, running: running) { url in
                if permanently { try FileManager.default.removeItem(at: url) }
                else { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            }
        }.value
        message = permanently
            ? "Deleted \(formatBytes(r.processed))."
            : "Moved \(formatBytes(r.processed)) to the Trash. Empty the Trash to free up the space."
        problems = r.failures + r.skipped
        await loadCategories()
        Monitor.shared.sample(force: true)
        busy = nil
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            List {
                ForEach(model.categories) { CategorySection(category: $0, selected: $model.selected) }
                if model.categories.isEmpty && model.busy == nil {
                    Text("Nothing to clean up.").foregroundStyle(.secondary)
                }
            }
            .disabled(model.busy != nil)
            Divider()
            footer.padding(16)
        }
        .frame(minWidth: 560, minHeight: 520)
        .task { await model.scan() }
        .confirmationDialog("Clean up \(plural(model.chosen.count, "item")), \(formatBytes(model.chosenSize))?", isPresented: $confirming) {
            Button("Move to Trash") { Task { await model.clean(permanently: false) } }
            Button("Delete Permanently", role: .destructive) { Task { await model.clean(permanently: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Items in the Trash still take up space, but you can put them back. Deleting permanently can’t be undone.")
        }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            if let busy = model.busy {
                ProgressView().controlSize(.small)
                Text(busy)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.message ?? "Selected: \(formatBytes(model.chosenSize))").fixedSize(horizontal: false, vertical: true)
                    if !model.problems.isEmpty {
                        DisclosureGroup("\(plural(model.problems.count, "item")) couldn’t be cleaned up") {
                            ScrollView { Text(model.problems.joined(separator: "\n")).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                                .frame(maxHeight: 90)
                        }.font(.callout)
                    }
                }
            }
            Spacer()
            Button("Deselect All") { model.selected = [] }.disabled(model.busy != nil || model.chosen.isEmpty)
            Button("Scan Again") { model.message = nil; model.problems = []; Task { await model.scan() } }
                .keyboardShortcut("r").disabled(model.busy != nil)
            Button("Clean Up \(formatBytes(model.chosenSize))…") { confirming = true }
                .buttonStyle(.borderedProminent).disabled(model.busy != nil || model.chosen.isEmpty)
        }
    }
}

struct MonitorView: View {
    @ObservedObject private var monitor = Monitor.shared
    @State private var quitting: AppMemory?

    var body: some View {
        VStack(spacing: 0) {
            StatusHeader(snapshot: monitor.snapshot, advice: monitor.advice).padding(20)
            Divider()
            List {
                Section("Top CPU use (100% is one full core)") {
                    ForEach(monitor.processes.prefix(6)) { ProcessRow(process: $0) }
                    if monitor.processes.isEmpty { Text("Measuring…").foregroundStyle(.secondary) }
                }
                Section("Top memory use") {
                    // Chờ danh sách CPU có trước, nếu không List sẽ tự cuộn khi các dòng phía trên chèn vào.
                    ForEach(monitor.processes.isEmpty ? [] : monitor.apps) { app in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.id)).resizable().frame(width: 20, height: 20)
                                .accessibilityHidden(true)
                            Text(app.name)
                            Spacer()
                            Text(formatMemory(app.bytes)).monospacedDigit().foregroundStyle(.secondary)
                            Button("Quit…") { quitting = app }
                                .disabled(!canQuit(app))
                                .accessibilityLabel("Quit \(app.name)")
                        }
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 520)
        .alert("Quit \(quitting?.name ?? "")?", isPresented: Binding(get: { quitting != nil }, set: { if !$0 { quitting = nil } }), presenting: quitting) { app in
            Button("Quit") {
                app.running?.terminate()
                Task { try? await Task.sleep(for: .seconds(1)); monitor.sample(force: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The app will ask you about any unsaved changes.")
        }
    }

    private func canQuit(_ app: AppMemory) -> Bool {
        guard let r = app.running else { return false }
        // Thoát loginwindow, Finder… có thể làm đăng xuất hoặc hỏng phiên làm việc.
        return !app.id.hasPrefix("/System/Library/CoreServices/") && r != .current
    }

}

struct StatusHeader: View {
    let snapshot: Snapshot
    let advice: String
    private var status: SystemStatus { snapshot.status }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(advice)
                .font(.title3.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CPU").font(.callout).foregroundStyle(.secondary)
                    Text("\(Int(snapshot.cpu.rounded()))%").font(.title2.weight(.semibold)).monospacedDigit()
                    Sparkline(values: snapshot.history).frame(height: 26)
                }.frame(maxWidth: .infinity, alignment: .leading)
                small("GPU", snapshot.gpu.map { "\(Int($0.rounded()))%" } ?? "Unavailable", "Graphics")
                small("Chip temperature", snapshot.temperature.map { "\(Int($0.rounded())) °C" } ?? "Unavailable", "Load \(String(format: "%.1f", snapshot.load))")
            }
            HStack(alignment: .top, spacing: 24) {
                meter("Memory used", formatMemory(status.memoryUsed), "of \(formatMemory(status.memoryTotal))",
                      ratio(status.memoryUsed, status.memoryTotal), status.pressure >= 4 ? .red : status.pressure >= 2 ? .orange : .accentColor)
                meter("Disk space free", formatBytes(status.diskFree), "of \(formatBytes(status.diskTotal))",
                      ratio(status.diskTotal - status.diskFree, status.diskTotal), ratio(status.diskFree, status.diskTotal) < 0.1 ? .orange : .accentColor)
                small("Swap", formatMemory(status.swapUsed), status.uptimeDays == 0 ? "Up less than a day" : "Up for \(plural(status.uptimeDays, "day"))")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func small(_ title: String, _ value: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(sub).font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func ratio(_ a: Int64, _ b: Int64) -> Double { b > 0 ? min(1, max(0, Double(a) / Double(b))) : 0 }
    private func meter(_ title: String, _ value: String, _ sub: String, _ fill: Double, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            ProgressView(value: fill).tint(color).accessibilityLabel(title)
            Text(sub).font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CategorySection: View {
    let category: CleanCategory
    @Binding var selected: Set<String>
    private var usable: [String] { category.items.filter { !$0.inUse }.map(\.id) }

    var body: some View {
        Section {
            Text(category.detail).font(.callout).foregroundStyle(.secondary)
            ForEach(category.items) { item in
                HStack {
                    Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { on in
                        if on { selected.insert(item.id) } else { selected.remove(item.id) }
                    })) { Text(item.name).lineLimit(1).truncationMode(.middle) }
                        .disabled(item.inUse)
                    Spacer()
                    if item.inUse { Text("In use").font(.callout).foregroundStyle(.secondary) }
                    Text(formatBytes(item.size)).monospacedDigit().foregroundStyle(.secondary)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.paths[0]]) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(item.name) in Finder")
                }
            }
        } header: {
            HStack {
                Text("\(category.title), \(formatBytes(category.items.reduce(0) { $0 + $1.size }))")
                Spacer()
                let all = !usable.isEmpty && usable.allSatisfy(selected.contains)
                Button(all ? "Deselect" : "Select All") {
                    if all { selected.subtract(usable) } else { selected.formUnion(usable) }
                }.buttonStyle(.link).disabled(usable.isEmpty)
            }
        }
    }
}
