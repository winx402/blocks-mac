import SwiftUI

/// Browsing this list never authenticates or contacts any of the hosts.
struct DeviceSSHHostPicker: View {
    @ObservedObject var interaction: DeviceSSHInteraction
    @Binding var query: String
    @Binding var selection: DeviceSSHHost?
    var current: DeviceObservation? = nil
    var preferredID: String? = nil
    var onChange: () -> Void
    @FocusState private var focused: Bool
    @State private var highlightedID: String?

    private var isAdding: Bool { current == nil }

    var body: some View {
        let hosts = interaction.hosts
        let rows = DeviceSSHHost.filtered(hosts, query: query, currentHost: current?.host, preferredID: preferredID)
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.sm) {
            HStack {
                Text(L10n.string("devices.config.host"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    selection = nil
                    highlightedID = nil
                    onChange()
                    Task { await interaction.reload() }
                } label: {
                    Label(L10n.string("devices.hosts.reload"), systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .help(L10n.string("devices.hosts.reload"))
                .disabled(!interaction.loaded)
                .accessibilityIdentifier("devices.hosts.refresh")
            }
            HStack(spacing: BlocksVisualTokens.Spacing.xs) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(
                    L10n.string("devices.config.host"),
                    text: Binding(get: { query }, set: { value in
                        // AppKit may commit the same text again when focus moves to a row.
                        guard query != value else { return }
                        query = value
                        selection = nil
                        highlightedID = nil
                        onChange()
                    }),
                    prompt: Text(L10n.string(isAdding ? "devices.hosts.input" : "devices.hosts.search"))
                )
                .labelsHidden()
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityIdentifier(isAdding ? "devices.ssh.host" : "devices.hosts.search")
                .onKeyPress(.downArrow) { move(1, in: rows) }
                .onKeyPress(.upArrow) { move(-1, in: rows) }
                .onSubmit {
                    if let highlightedID, let host = rows.first(where: { $0.id == highlightedID }) {
                        choose(host)
                    } else if !isAdding, !query.isEmpty, let first = rows.first {
                        choose(first)
                    }
                }
                if !query.isEmpty {
                    Button {
                        query = ""
                        selection = nil
                        highlightedID = nil
                        onChange()
                        focused = true
                    } label: {
                        Label(L10n.string("devices.hosts.clear"), systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("devices.hosts.clear")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.accentColor : .secondary.opacity(0.25)))
            if let currentAddress = current?.address {
                row(
                    name: L10n.string("devices.hosts.direct"), detail: currentAddress, symbol: "desktopcomputer",
                    chosen: selection == nil && query.isEmpty, highlighted: false
                ) {
                    query = ""
                    selection = nil
                    highlightedID = nil
                    onChange()
                }
                .accessibilityIdentifier("devices.hosts.direct")
            }
            if !interaction.loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { host in
                                let shortcut = rows.prefix(9).firstIndex { $0.id == host.id }
                                row(
                                    name: host.alias, detail: host.subtitle,
                                    symbol: host.isKnownHost ? "clock" : "terminal",
                                    chosen: selection?.id == host.id, highlighted: highlightedID == host.id,
                                    shortcut: shortcut.map { $0 + 1 }
                                ) { choose(host) }
                                .id(host.id)
                                .accessibilityIdentifier("devices.hosts.item")
                            }
                        }
                    }
                    .frame(height: CGFloat(min(rows.count, isAdding ? 6 : 5)) * 36)
                    .onChange(of: highlightedID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: query) { _, _ in
                        if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
                .blocksSurface(.section)
                .accessibilityIdentifier("devices.hosts.list")
            } else if interaction.accessError == nil && interaction.requestedURL == nil {
                if query.isEmpty || !isAdding {
                    Text(L10n.string(query.isEmpty ? "devices.hosts.empty" : "devices.hosts.noMatch"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { if isAdding { focused = true } }
    }

    private func move(_ offset: Int, in hosts: [DeviceSSHHost]) -> KeyPress.Result {
        guard !hosts.isEmpty else { return .ignored }
        let index = hosts.firstIndex { $0.id == highlightedID } ?? (offset > 0 ? -1 : hosts.count)
        highlightedID = hosts[min(max(index + offset, 0), hosts.count - 1)].id
        return .handled
    }

    private func choose(_ host: DeviceSSHHost) {
        if isAdding { query = host.alias }
        selection = host
        highlightedID = nil
        onChange()
    }

    private func row(
        name: String, detail: String, symbol: String, chosen: Bool, highlighted: Bool,
        shortcut: Int? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: BlocksVisualTokens.Spacing.sm) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
                Text(name).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if !detail.isEmpty {
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if chosen {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                } else if let shortcut {
                    Text("⌘\(shortcut)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
            .background(Color.accentColor.opacity(chosen || highlighted ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut.map { KeyboardShortcut(KeyEquivalent(Character(String($0))), modifiers: .command) })
        .accessibilityLabel([name, detail].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help([name, detail].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

extension DeviceSSHHost {
    var subtitle: String {
        let address = host.contains(":") ? "[\(host)]" : host
        let endpoint = port == 22 ? address : "\(address):\(port)"
        let target = username.map { "\($0)@\(endpoint)" } ?? endpoint
        let route = usesProxy ? L10n.string("devices.hosts.proxy") : nil
        return [target == alias ? nil : target, route].compactMap { $0 }.joined(separator: " · ")
    }
}
