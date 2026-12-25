import SwiftUI

@MainActor
final class StartupModel: ObservableObject {
    @Published var items: [LoginItem] = []
    @Published var jobs: [LaunchJob] = []
    @Published var memory: [String: Int64] = [:]
    @Published var loading = false
    @Published var itemsError: CommandError?
    @Published var error: String?
    @Published var changed = false

    func load() async {
        guard !loading else { return }
        loading = true
        let r = await Task.detached { () -> (Result<[LoginItem], Error>, Result<[LaunchJob], Error>, [String: Int64]) in
            let m = StartupManager()
            return (Result { try m.loginItems() }, Result { try m.jobs() }, SystemStatus.memoryByApp())
        }.value
        switch r.0 {
        case .success(let v): items = v; itemsError = nil
        case .failure(let e): itemsError = e as? CommandError ?? CommandError(message: e.localizedDescription)
        }
        switch r.1 {
        case .success(let v): jobs = v
        case .failure(let e): error = e.localizedDescription
        }
        memory = r.2
        loading = false
    }

    func perform(_ work: @escaping @Sendable () throws -> Void) async {
        let r = await Task.detached { Result { try work() } }.value
        if case .failure(let e) = r { error = e.localizedDescription } else { changed = true }
        await load()
    }
}

struct StartupView: View {
    @StateObject private var model = StartupModel()

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section("Runs at login") {
                    Text("Turning an item off doesn’t uninstall it. Apps may turn themselves back on when they update.").font(.callout).foregroundStyle(.secondary)
                    if let e = model.itemsError {
                        Text(e.needsAutomation ? "Dọn Mac needs permission to control System Events to read this list." : "Couldn’t read the list: \(e.message)")
                        if e.needsAutomation {
                            Button("Open Automation Settings") { open("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") }
                        }
                    } else if groups.isEmpty {
                        Text(model.loading ? "Loading…" : "No apps.").foregroundStyle(.secondary)
                    }
                    ForEach(groups.filter(\.canToggle)) { row($0) }
                }
                let system = groups.filter { !$0.canToggle }
                if !system.isEmpty {
                    Section("System services") {
                        Text("These run as administrator, so they’re view only. To turn one off, use System Settings or uninstall the app.").font(.callout).foregroundStyle(.secondary)
                        ForEach(system) { row($0) }
                    }
                }
            }
            .disabled(model.loading)
            Divider()
            HStack {
                if model.loading { ProgressView().controlSize(.small) }
                Text(model.changed ? "Saved. Changes take effect the next time you log in." : "Some apps appear only in System Settings.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("System Settings…") { open("x-apple.systempreferences:com.apple.LoginItems-Settings.extension") }
                Button("Reload") { Task { await model.load() } }.disabled(model.loading)
            }.padding(16)
        }
        .task { await model.load() }
        .alert("Couldn’t make the change", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }

    private var groups: [StartupGroup] { StartupGroup.make(model.items, model.jobs) }

    private func row(_ g: StartupGroup) -> some View {
        HStack {
            Image(nsImage: NSWorkspace.shared.icon(forFile: appPath(g.path) ?? g.path)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(g.title)
                Text(g.detail).font(.caption).foregroundStyle(.secondary)
                if let w = g.warning { Text(w).font(.caption).foregroundStyle(.orange) }
            }.help(([g.item?.path] + g.jobs.map(\.id)).compactMap { $0 }.joined(separator: "\n"))
            Spacer()
            if let app = appPath(g.path), let bytes = model.memory[app] {
                Text(formatMemory(bytes)).monospacedDigit().foregroundStyle(.secondary).help("Memory used")
            }
            if g.canToggle {
                Toggle(g.title, isOn: Binding(get: { g.enabled }, set: { on in
                    Task { await model.perform { try StartupManager().set(g, enabled: on) } }
                })).toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
        }
    }

    private func open(_ url: String) { NSWorkspace.shared.open(URL(string: url)!) }
}
