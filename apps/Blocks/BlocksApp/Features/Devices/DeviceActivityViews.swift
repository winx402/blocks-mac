import SwiftUI

enum LinkCopy {
    static func text(_ key: String) -> String { L10n.string("devices.links." + key) }
}

struct CapabilityLabel: View {
    var body: some View {
        Label(LinkCopy.text("handoff"), systemImage: "arrow.right.doc.on.clipboard")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.primary.opacity(0.07), in: Capsule())
            .accessibilityLabel(LinkCopy.text("handoff.support"))
            .help(LinkCopy.text("handoff.support"))
    }
}

struct FeatureRow: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String
    var detail: String? = nil
    var active = false
    let action: () -> Void

    var body: some View {
        BlocksInteractiveRowButton(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white).frame(width: 30, height: 30)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text(value).font(.callout)
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, 13).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct ControlDetail: View {
    @ObservedObject var model: DeviceManagementModel
    let profile: DeviceProfile
    @State private var pendingPeer: String?
    @State private var error: String?
    @State private var checking = false

    var body: some View {
        let connected = model.linkedControl(profile)
        let candidate = model.singleUnassignedPeer
        VStack(alignment: .leading, spacing: 12) {
            Label(LinkCopy.text(connected ? "control.active" : "control"), systemImage: "keyboard")
                .font(.headline)
            if profile.controlPeer != nil {
                Text(LinkCopy.text(connected ? "control.subtitle" : model.controlSnapshot == nil ? "control.unknown" : "control.off"))
                    .foregroundStyle(.secondary)
                Button(LinkCopy.text("control.unlink")) {
                    do { try model.setControlPeer(nil, for: profile.id); error = nil }
                    catch { self.error = error.localizedDescription }
                }.accessibilityIdentifier("devices.control.unlink")
            } else if let candidate {
                Text(LinkCopy.text("control.question")).foregroundStyle(.secondary)
                Button(LinkCopy.text("control.bind")) { pendingPeer = candidate }
                    .disabled(checking)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("devices.control.bind")
            } else {
                Text(LinkCopy.text(model.controlSnapshot == nil ? "control.unknown" :
                    (model.controlSnapshot?.peers.count ?? 0) > 1 ? "control.multiple" : "control.start"))
                    .foregroundStyle(.secondary)
            }
            HStack {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                    Link(L10n.string("devices.airplay.displays"), destination: url)
                }
                Spacer()
                Button(LinkCopy.text("refresh")) { check(peer: nil) }.disabled(checking)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).blocksSurface(.section)
        .confirmationDialog(L10n.format("devices.links.control.confirm", model.displayName(for: profile)),
                            isPresented: Binding(get: { pendingPeer != nil }, set: { if !$0 { pendingPeer = nil } }),
                            presenting: pendingPeer) { peer in
            Button(LinkCopy.text("control.bind")) { check(peer: peer) }
        } message: { _ in Text(LinkCopy.text("control.confirmHint")) }
        Text(LinkCopy.text("control.policy")).font(.caption).foregroundStyle(.secondary)
    }

    private func check(peer: String?) {
        checking = true
        Task {
            defer { checking = false }
            await model.refreshInteractions()
            do {
                if let peer { try model.setControlPeer(peer, for: profile.id) }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct DeviceHistoryView: View {
    let entries: [DeviceServiceEntry]
    let controls: [ControlHistoryItem]

    private struct Record: Identifiable {
        let id: UUID
        let time: Date
        let icon: String
        let title: String
        let detail: String
    }

    private var records: [Record] {
        var rows = controls.map { item in
            Record(id: item.id, time: item.observedAt, icon: "keyboard",
                   title: LinkCopy.text(item.sharing ? "history.controlOn" : "history.controlOff"),
                   detail: LinkCopy.text("control"))
        }
        for entry in entries {
            for event in entry.airPlay?.events ?? [] {
                let mode = event.mode.map { L10n.string("devices.airplay." + $0.rawValue) }
                let detail = ["AirPlay", mode, entry.observation.name].compactMap { $0 }.joined(separator: " · ")
                rows.append(Record(id: event.id, time: event.time, icon: "airplayvideo",
                                   title: L10n.string("devices.airplay.event." + event.kind.rawValue), detail: detail))
            }
        }
        return rows.sorted { $0.time > $1.time }
    }

    var body: some View {
        let rows = records
        if rows.isEmpty {
            Text(LinkCopy.text("history.empty")).foregroundStyle(.secondary).padding()
        } else {
            LazyVStack(spacing: 0) {
                ForEach(rows) { item in
                    HStack(spacing: 12) {
                        Image(systemName: item.icon).foregroundStyle(.secondary).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(item.time, format: .dateTime.month().day().hour().minute().second())
                            .foregroundStyle(.secondary).font(.caption).monospacedDigit()
                    }.padding(12)
                    if item.id != rows.last?.id { Divider() }
                }
            }.blocksSurface(.section)
        }
    }
}
