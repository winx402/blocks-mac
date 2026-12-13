import BlocksCore
import SwiftUI

/// v1 is a declarative contribution on a public, manually invoked plugin action.
/// A plugin receives no device list, addresses, secrets or ambient network access.
struct LinkContribution: Hashable, Sendable {
    let pluginID: String
    let actionID: String
    let packageHash: String
    let definition: LinkDefinition
    let source: String

    private struct Declaration: Decodable {
        let contractVersion: Int
        let source: String
        let states: [LinkVariant]
    }

    init?(pluginID: String, hash: String, action: BlocksPluginActionDeclaration) {
        guard action.id.hasPrefix("device."), let schema = action.outputSchema["device_link_v1"],
              let data = try? JSONEncoder().encode(schema),
              let declaration = try? JSONDecoder().decode(Declaration.self, from: data),
              declaration.contractVersion == 1,
              ["manual", "smb", "webdav"].contains(declaration.source) else { return nil }
        let namespace = pluginID + "." + action.id
        let definition = LinkDefinition(methodID: namespace + ".link", providerID: namespace + ".provider",
                                        displayName: action.displayName, states: declaration.states)
        guard definition.valid, Set(declaration.states.map(\.requires)).count == declaration.states.count,
              declaration.states.allSatisfy({ $0.label.count <= 64 && $0.requires != .unreadable }),
              declaration.source == "manual" ? declaration.states.isEmpty : declaration.states.count == 2 else { return nil }
        self.pluginID = pluginID
        self.actionID = action.id
        self.packageHash = hash
        self.definition = definition
        self.source = declaration.source
    }

    @MainActor static func load(_ manager: BlocksNativePluginManager) -> [Self] {
        manager.plugins.flatMap { plugin -> [Self] in
            guard plugin.isEnabled, !plugin.safetyDisabled, plugin.approvalStatus == .approved,
                  manager.validatedPluginIDs.contains(plugin.id),
                  let manifest = manager.manifest(pluginID: plugin.id) else { return [] }
            return (manifest.platform?.actions ?? []).compactMap { action in
                guard plugin.approvedPermissions.contains("action:" + action.id) else { return nil }
                return Self(pluginID: plugin.id, hash: plugin.packageHash, action: action)
            }
        }
    }
}

/// Keep lifecycle observation out of the catalog and the graph.
struct DeviceProviderBridge: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: DeviceManagementModel

    var body: some View {
        ProviderLifecycle(manager: app.translationPluginManager, runtime: app.pluginRuntimeCoordinator, model: model)
    }

    private struct ProviderLifecycle: View {
        @ObservedObject var manager: BlocksNativePluginManager
        @ObservedObject var runtime: BlocksPluginRuntimeCoordinator
        let model: DeviceManagementModel
        var body: some View {
            let list = runtime.safeModeEnabled || runtime.safeModeTransitionInProgress ? [] : LinkContribution.load(manager)
            Color.clear.frame(width: 0, height: 0)
                .onChange(of: list, initial: true) { _, current in model.providers = current }
                .onDisappear { model.providers = [] }
        }
    }
}

struct PluginConnectionEditor: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: DeviceManagementModel
    let profile: DeviceProfile
    let definition: LinkDefinition
    let onExit: () -> Void
    @State private var address = ""
    @State private var message: String?
    @State private var running = false
    @State private var confirming = false

    private var method: LinkMethod { .provided(definition) }
    private var saved: ConfiguredLink? { profile.instances(method).first }
    private var provider: LinkContribution? { model.providers.first { $0.definition == definition } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let provider {
                Text(verbatim: provider.pluginID).font(.caption).foregroundStyle(.secondary)
                if provider.source != "manual" {
                    TextField(L10n.string("devices.address"), text: $address)
                }
                if let saved, saved.packageHash == provider.packageHash {
                    Button(GraphText.get("runExtension")) { confirming = true }
                        .disabled(running || address != saved.options.address)
                }
                if saved == nil || saved?.packageHash != provider.packageHash || saved?.options.address != address {
                    Button(GraphText.get("bind")) {
                        do {
                            try model.changeInstance(.init(address: address), method: method,
                                                     owner: profile.id, replacing: saved)
                            onExit()
                        } catch { message = error.localizedDescription }
                    }
                }
            } else { Text(GraphText.get("missingProvider")) }
            if let saved {
                Button(GraphText.get("remove"), role: .destructive) {
                    do {
                        try model.changeInstance(nil, method: method, owner: profile.id, replacing: saved)
                        onExit()
                    } catch { message = error.localizedDescription }
                }.disabled(running)
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .protectsSheetWork(running || address != (saved?.options.address ?? ""))
        .onAppear { address = saved?.options.address ?? "" }
        .confirmationDialog(definition.displayName, isPresented: $confirming) {
            Button(GraphText.get("runExtension")) {
                guard let provider, let saved, saved.packageHash == provider.packageHash, !running else { return }
                running = true
                Task { @MainActor in
                    defer { running = false }
                    guard model.profiles.first(where: { $0.id == profile.id })?.instances(method).first == saved,
                          LinkContribution.load(app.translationPluginManager).contains(provider) else { return }
                    do {
                        _ = try await app.pluginRuntimeCoordinator.performPluginAction(
                            pluginID: provider.pluginID, actionID: provider.actionID, origin: .explicitUser
                        )
                        guard model.providers.contains(provider) else { return }
                        message = GraphText.get("executed")
                        await model.refreshInteractions()
                    } catch { message = GraphText.get("unavailable") }
                }
            }
        }
    }
}

extension DeviceManagementModel {
    func extensionLine(_ profile: DeviceProfile, definition: LinkDefinition, now: Date) -> ConnectionLine {
        let method = LinkMethod.provided(definition)
        guard let saved = profile.instances(method).first,
              let provider = providers.first(where: { $0.definition == definition && $0.packageHash == saved.packageHash }) else {
            return .init(method: method, phase: .unconfirmed, status: GraphText.get("missingProvider"))
        }
        guard provider.source != "manual" else {
            return .init(method: method, phase: .unconfirmed, status: GraphText.get("configured"))
        }
        let source: LinkMethod = provider.source == "smb" ? .smb : .webdav
        let unknown = ConnectionLine(method: method, phase: .unconfirmed, status: L10n.string("devices.status.unknown"))
        guard let at = sampledAt, let target = LinkDestination.url(method: source, address: saved.options.address) else {
            return unknown
        }
        let observation = MountObserver(method: source, sources: mountedLinks, complete: mountsComplete).observe(target)
        guard let variant = definition.states.first(where: { $0.requires == observation }) else { return unknown }
        let context = LinkContext(binding: saved.id, revision: saved.revision, network: networkEpoch, generation: sampleGeneration)
        let fact = LinkFact(context: context, kind: observation, at: at, validUntil: at.addingTimeInterval(20))
        let state = definition.classify(variant.id, fact: fact, current: context, now: now)
        guard state.base != .unknown else { return unknown }
        return .init(method: method, phase: state.base == .active ? .connected : .disconnected, status: variant.label)
    }
}
