import SwiftUI

struct ConfiguredLinkEditor: View {
    @ObservedObject var model: DeviceManagementModel
    let profile: DeviceProfile
    let method: LinkMethod
    let onExit: () -> Void
    @State private var selected: UUID?
    @State private var adding = false

    var body: some View {
        let list = profile.instances(method)
        let item = adding ? nil : list.first { $0.id == selected } ?? list.first
        if method.scheme != nil && !list.isEmpty {
            HStack {
                Picker(method.name, selection: Binding(get: { item?.id }, set: { selected = $0; adding = $0 == nil })) {
                    ForEach(list) { link in
                        Text(verbatim: link.options.address).tag(Optional(link.id))
                    }
                    Divider()
                    Text(GraphText.get("newTarget")).tag(UUID?.none)
                }.labelsHidden().accessibilityIdentifier("devices.method.instances")
                if let item, method.mountable {
                    switch model.mountState(item, method: method) {
                    case .active: Text(GraphText.get("mounted"))
                    case .inactive: Text(GraphText.get("unmounted"))
                    case .unknown: Text(L10n.string("devices.status.unknown"))
                    }
                }
                Button { adding = true } label: { Image(systemName: "plus") }
                    .disabled(adding).help(GraphText.get("newTarget"))
                    .accessibilityLabel(GraphText.get("newTarget"))
            }
        }
        DeviceLinkOptionsView(model: model, profileID: profile.id, method: method, instance: item, onExit: onExit)
            .id(item?.id)
    }
}
