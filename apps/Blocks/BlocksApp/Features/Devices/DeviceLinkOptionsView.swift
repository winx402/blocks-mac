import AppKit
import SwiftUI

@MainActor
struct DeviceLinkOptionsView: View {
    @ObservedObject var model: DeviceManagementModel
    let profileID: UUID
    let method: LinkMethod
    var instance: ConfiguredLink? = nil
    let onExit: () -> Void

    @State private var suggestions: [String] = []
    @State private var browsing = false
    @State private var openingTask: Task<Void, Never>?
    @State private var address = ""
    @State private var shortcuts: [String:String] = [:]
    @State private var showActions = false
    @State private var notice: String?
    @State private var confirmRemoval = false
    @State private var confirmRun: String?

    private var profile: DeviceProfile? { model.profiles.first { $0.id == profileID } }
    private var saved: LinkOptions? { external ? instance?.options : profile?.linkOptions?[method.rawValue] }
    private var external: Bool { method.service == nil && method != .control }
    private var valid: Bool {
        if method == .agent { return !shortcut("connect").isEmpty }
        return method.scheme == nil || LinkDestination.url(method: method, address: address) != nil
    }
    private var dirty: Bool { saved != proposed }
    private var proposed: LinkOptions {
        .init(displayID: saved?.displayID, address: address.trimmingCharacters(in: .whitespacesAndNewlines),
              shortcuts: shortcuts.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty })
    }
    private func shortcut(_ key: String) -> String { proposed.shortcuts[key] ?? "" }
    private var active: Bool {
        if method.mountable { return instance.map { model.mountState($0, method: method) == .active } ?? false }
        return profile.map { model.connectionLines(for: $0).contains { $0.method == method && $0.phase == .connected } } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if external {
                Label(GraphText.get("about." + method.id), systemImage: method.presentation.0)
                    .font(.headline)
                if method == .sidecar && saved?.displayID == nil {
                    ForEach((model.airPlay.displays ?? []).filter { $0.markedSidecar && $0.active }) { display in
                        Button(GraphText.get("bind") + " · " + display.name) {
                            do { try model.bindSidecar(display, to: profileID); onExit() }
                            catch { notice = error.localizedDescription }
                        }
                    }
                }
                if let scheme = method.scheme {
                    let example = method.mountable ? scheme + "://server.local/share" : "server.local"
                    TextField(example, text: $address)
                        .textFieldStyle(.roundedBorder).accessibilityLabel(L10n.string("devices.address"))
                        .accessibilityIdentifier("devices.method.address")
                    if browsing {
                        ProgressView(L10n.string("devices.connections.searching")).controlSize(.small)
                    } else if !suggestions.isEmpty {
                        Menu(GraphText.get("nearbyServices")) {
                            ForEach(suggestions, id: \.self) { target in
                                Button(target) { address = target; notice = nil }
                            }
                        }.fixedSize()
                    }
                    if !address.isEmpty && !valid && !(method.mountable && suggestions.contains(address)) {
                        Text(GraphText.get("invalid")).font(.caption).foregroundStyle(.orange)
                    }
                }
                if saved != nil && method != .agent {
                    Button(GraphText.get(method.systemManaged ? "openSystem" : "client")) {
                        guard let instance, openingTask == nil else { return }
                        notice = nil
                        openingTask = Task {
                            defer { openingTask = nil }
                            let result = await model.requestOpen(instance, owner: profileID, using: ClientExecutor(method: method))
                            if !Task.isCancelled { notice = GraphText.get(result.rawValue) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!valid || dirty || active || openingTask != nil)
                    .accessibilityIdentifier("devices.method.open")
                    if openingTask != nil { ProgressView().controlSize(.small) }
                }
            }
            DisclosureGroup(GraphText.get("execution"), isExpanded: $showActions) {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent(GraphText.get("detect"), value: GraphText.get("probe." + method.id))
                    LabeledContent(GraphText.get("recovery"), value: GraphText.get(
                        method == .control ? "managed" : method == .airplay ? "outboundOnly" : "manual"))
                    if !method.systemManaged {
                        Divider()
                        Text(GraphText.get("shortcuts")).font(.headline)
                        Text(GraphText.get("manualHint")).font(.caption).foregroundStyle(.secondary)
                        ForEach(["detect","connect","disconnect","reconnect"], id: \.self) { key in
                            HStack {
                                Text(GraphText.get(key)).frame(width: 96,alignment: .leading)
                                TextField(GraphText.get("shortcutName"), text: Binding(
                                    get: { shortcuts[key] ?? "" }, set: { shortcuts[key] = $0; notice = nil }
                                )).textFieldStyle(.roundedBorder)
                                    .accessibilityIdentifier("devices.method.shortcut." + key)
                                Button { confirmRun = key } label: {
                                    Image(systemName: "play.fill")
                                }.disabled(dirty || shortcut(key).isEmpty)
                                    .accessibilityLabel(GraphText.get("run") + " " + shortcut(key))
                            }
                        }
                    }
                }.padding(.top, 10)
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                if external && saved != nil {
                    Button(GraphText.get("remove"),role: .destructive) { confirmRemoval = true }
                        .disabled(active)
                }
                Spacer()
                if (external && saved == nil) || (dirty && (saved != nil || !proposed.shortcuts.isEmpty)) {
                    Button(GraphText.get(external && saved == nil ? "addSingle" : "save")) { save(proposed) }
                        .buttonStyle(.borderedProminent).disabled(!valid || active && method.mountable)
                        .accessibilityIdentifier("devices.method.save")
                }
            }
        }
        .padding(15).blocksSurface(.section)
        .protectsSheetWork(proposed != (saved ?? LinkOptions()) || openingTask != nil)
        .task(id: model.networkEpoch) {
            suggestions = []
            guard saved == nil, method.bonjourType != nil, !model.sleeping else { return }
            browsing = true
            defer { browsing = false }
            do {
                let result = try await DeviceDiscovery().advertisedTargets(method)
                guard !Task.isCancelled else { return }
                suggestions = result.targets
                notice = result.issue
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
        }
        .onDisappear { openingTask?.cancel() }
        .onAppear {
            shortcuts = saved?.shortcuts ?? [:]
            address = saved?.address ?? ""
            showActions = method == .agent
        }
        .confirmationDialog(GraphText.get("removeConfirm"),isPresented: $confirmRemoval) {
            Button(GraphText.get("remove"), role: .destructive) { if !active { save(nil) } }
        }
        .confirmationDialog(GraphText.get("runConfirm"), isPresented: Binding(
            get: { confirmRun != nil }, set: { if !$0 { confirmRun = nil } }
        ), presenting: confirmRun) { key in
            Button(GraphText.get("run")) { run(key) }
        } message: { key in Text(verbatim: shortcut(key)) }
    }

    private func run(_ key: String) {
        guard !dirty, !shortcut(key).isEmpty,
              let current = profile, !model.sleeping, !model.occupancy.blocks(method),
              instance.map({ current.instances(method).contains($0) }) ?? (current.linkOptions?[method.id] == proposed)
        else { notice = GraphText.get("changed"); return }
        var url = URLComponents()
        url.scheme = "shortcuts"
        url.host = "run-shortcut"
        url.queryItems = [.init(name: "name",value: shortcut(key))]
        guard let url = url.url, NSWorkspace.shared.open(url) else {
            notice = GraphText.get("unavailable")
            return
        }
        notice = GraphText.get("requested")
    }

    private func save(_ options: LinkOptions?) {
        do {
            if external {
                try model.changeInstance(options, method: method, owner: profileID, replacing: instance)
            } else {
                try model.setLink(options, method: method, profileID: profileID)
            }
            if options == nil || external { onExit() }
            else { notice = GraphText.get("saved") }
            Task { await model.refreshInteractions() }
        } catch { notice = error.localizedDescription }
    }
}
