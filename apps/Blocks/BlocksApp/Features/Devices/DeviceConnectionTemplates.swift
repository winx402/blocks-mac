import SwiftUI

/// Templates contain suggestions only. No endpoints, secrets or identity claims.
struct DeviceLinkTemplate: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var methods: [String]
}

struct CustomDeviceForm: View {
    @Binding var name: String
    @Binding var choices: Set<String>
    @AppStorage("devices.linkTemplates.v1") private var storage = Data()
    @State private var templateName = ""
    @State private var saving = false

    private var templates: [DeviceLinkTemplate] {
        (try? JSONDecoder().decode([DeviceLinkTemplate].self, from: storage)) ?? []
    }
    private func write(_ list: [DeviceLinkTemplate]) {
        if let data = try? JSONEncoder().encode(list) { storage = data }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField(GraphText.get("deviceName"), text: $name)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("devices.custom.name")
            HStack {
                Menu(GraphText.get("template")) {
                    Button("Mac") { choices = ["ssh","control","airplay","smb","vnc"] }
                    Button("NAS") { choices = ["smb","ssh","webdav","sftp"] }
                    Button("Windows") { choices = ["smb","rdp"] }
                    Button("iPad") { choices = ["control","sidecar"] }
                    Button("iPhone") { choices = ["phone"] }
                    ForEach(templates) { template in
                        Button(template.name) { choices = Set(template.methods) }
                    }
                    if !templates.isEmpty {
                        Divider()
                        Menu(GraphText.get("deleteTemplate")) {
                            ForEach(templates) { template in
                                Button(template.name, role: .destructive) { write(templates.filter { $0.id != template.id }) }
                            }
                        }
                    }
                }.fixedSize()
                Spacer()
                Button(GraphText.get("saveTemplate")) { saving.toggle() }.disabled(choices.isEmpty)
            }
            if saving {
                HStack {
                    TextField(GraphText.get("templateName"), text: $templateName)
                        .protectsSheetWork(!templateName.isEmpty)
                    Button(L10n.string("common.save")) {
                        let title = templateName.trimmingCharacters(in: .whitespacesAndNewlines)
                        write(templates + [.init(id: UUID(), name: title, methods: choices.sorted())])
                        templateName = ""
                        saving = false
                    }.disabled(templateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        templates.contains { $0.name == templateName.trimmingCharacters(in: .whitespacesAndNewlines) })
                }
            }
            Text(GraphText.get("recommend")).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 146), alignment: .leading)], spacing: 13) {
                ForEach(LinkMethod.allCases) { method in
                    Toggle(method.name, isOn: Binding(get: { choices.contains(method.id) }, set: { selected in
                        if selected { choices.insert(method.id) } else { choices.remove(method.id) }
                    })).toggleStyle(.checkbox)
                }
            }.padding(14).blocksSurface(.section)
            Text(GraphText.get("templateHint")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ConnectionSuggestions {
    static func suggested(_ profile: DeviceProfile, entries: [DeviceServiceEntry]) -> [LinkMethod] {
        var ids = Set(profile.suggestedMethods ?? [])
        let models = entries.compactMap { $0.observation.model?.lowercased() }
        if models.contains(where: { $0.hasPrefix("ipad") }) { ids.formUnion(["control", "sidecar"]) }
        if models.contains(where: { $0.hasPrefix("iphone") }) { ids.insert("phone") }
        if models.contains(where: { $0.hasPrefix("mac") || $0.hasPrefix("imac") }) { ids.insert("control") }
        if entries.contains(where: { $0.observation.kind == .ssh }) { ids.insert("sftp") }
        let existing = profile.methods(entries: entries)
        return LinkMethod.allCases.filter { ids.contains($0.id) && !existing.contains($0) }
    }

    /// A path is a proposal until the user binds it. Don't infer ownership from the host.
    static func unclaimed(_ sources: [URL], profiles: [DeviceProfile]) -> [URL] {
        var result: [URL] = []
        for url in sources {
            guard let method = LinkMethod.allCases.first(where: { $0.mountable && $0.scheme == url.scheme }),
                  let host = url.host, var address = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  !host.isEmpty, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { continue }
            address.path = url.path
            guard let clean = address.url,
                  LinkDestination.url(method: method, address: clean.absoluteString.removingPercentEncoding ?? "") != nil,
                  !result.contains(where: { LinkDestination.matches($0, configured: clean) }),
                  !profiles.contains(where: { profile in
                      profile.instances(method).contains { item in
                          guard let known = LinkDestination.url(method: method, address: item.options.address) else { return false }
                          return LinkDestination.matches(known, configured: clean)
                      }
                  }) else { continue }
            result.append(clean)
        }
        return result
    }
}

struct LinkSuggestionsView: View {
    @ObservedObject var model: DeviceManagementModel
    let profile: DeviceProfile
    let open: (LinkMethod) -> Void
    @State private var message: String?

    var body: some View {
        let entries = model.savedEntries(for: profile.id)
        let suggestions = ConnectionSuggestions.suggested(profile, entries: entries)
        let hidden = Set(profile.ignoredSuggestions ?? [])
        let mounts = ConnectionSuggestions.unclaimed(model.mountedLinks ?? [], profiles: model.profiles)
        if let message { Text(message).foregroundStyle(.secondary) }
        if !mounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(GraphText.get("detectedVolumes")).font(.headline)
                ForEach(mounts, id: \.self) { volume in
                    let raw = volume.absoluteString.removingPercentEncoding ?? volume.absoluteString
                    HStack {
                        Text(verbatim: raw).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(GraphText.get("bind")) {
                            do {
                                try model.bindVolume(volume, to: profile.id)
                                message = nil
                            } catch { message = error.localizedDescription }
                        }
                    }
                }
            }.padding(14).blocksSurface(.section)
        }
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(GraphText.get("recommend")).font(.headline)
                ForEach(suggestions) { method in
                    let ignored = hidden.contains(method.id)
                    HStack {
                        Label(method.name, systemImage: method.presentation.0)
                        Spacer()
                        if !ignored { Button(GraphText.get("configure")) { open(method) } }
                        Button(GraphText.get(ignored ? "restoreSuggestion" : "ignore")) {
                            do { try model.toggleSuggestion(method, for: profile.id) }
                            catch { message = error.localizedDescription }
                        }.buttonStyle(.link)
                    }
                }
            }.padding(14).blocksSurface(.section)
        }
    }
}
