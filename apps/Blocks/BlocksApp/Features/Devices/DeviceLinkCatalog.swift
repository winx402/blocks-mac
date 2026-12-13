import IOKit.ps
import AppKit
import SwiftUI

enum GraphText {
    static func get(_ key: String) -> String { L10n.string("devices.graph." + key) }
}

enum LinkMethod: CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case control, sidecar, phone, airplay, ssh, vnc, rdp, smb, sftp, webdav, agent
    case provided(LinkDefinition)
    static let allCases: [Self] = [.control, .sidecar, .phone, .airplay, .ssh, .vnc, .rdp, .smb, .sftp, .webdav, .agent]
    var rawValue: String {
        switch self {
        case .control: "control"
        case .sidecar: "sidecar"
        case .phone: "phone"
        case .airplay: "airplay"
        case .ssh: "ssh"
        case .vnc: "vnc"
        case .rdp: "rdp"
        case .smb: "smb"
        case .sftp: "sftp"
        case .webdav: "webdav"
        case .agent: "agent"
        case .provided(let definition): definition.methodID
        }
    }
    var id: String { rawValue }
    var name: String {
        switch self {
        case .provided(let definition): definition.displayName
        case .control: LinkCopy.text("control")
        case .sidecar, .phone, .vnc, .rdp, .agent: GraphText.get(rawValue)
        case .airplay: "AirPlay"
        case .ssh: "SSH"
        case .smb: "SMB"
        case .sftp: "SFTP"
        case .webdav: "WebDAV"
        }
    }
    var group: String {
        switch self {
        case .control, .sidecar, .phone: "collaboration"
        case .airplay: "media"
        case .ssh, .vnc, .rdp: "remote"
        case .smb, .sftp, .webdav: "files"
        case .agent, .provided: "management"
        }
    }
    var presentation: (String,String) {
        switch self {
        case .control: ("keyboard", "#8255D5")
        case .sidecar: ("ipad.landscape", "#5A63D7")
        case .phone: ("iphone", "#CF498F")
        case .airplay: ("airplayvideo", "#117BE8")
        case .ssh: ("terminal", "#078479")
        case .vnc: ("rectangle.on.rectangle", "#D4642B")
        case .rdp: ("desktopcomputer", "#2860B9")
        case .smb: ("folder", "#AC771C")
        case .sftp: ("arrow.up.arrow.down", "#399347")
        case .webdav: ("globe", "#14859F")
        case .provided: ("puzzlepiece.extension", "#0284C7")
        case .agent: ("cpu", "#AA4EAA")
        }
    }
    var color: Color { DeviceCardStyle.color(hex: presentation.1) }
    var service: DeviceServiceKind? {
        switch self {
        case .ssh: .ssh
        case .airplay: .airplay
        default: nil
        }
    }
    var scheme: String? {
        switch self {
        case .vnc, .sftp, .smb: rawValue
        case .webdav: "https"
        case .rdp: "rdp"
        default: nil
        }
    }
    var mountable: Bool { self == .smb || self == .webdav }
    var systemManaged: Bool { self == .control || self == .sidecar || self == .phone }
}

struct LinkOptions: Codable, Equatable, Sendable {
    var displayID: UUID? = nil
    var address = ""
    var shortcuts: [String: String] = [:]
}

struct ConnectionLine: Identifiable, Equatable {
    enum Phase { case connected, disconnected, unconfirmed }
    let method: LinkMethod
    let phase: Phase
    let status: String
    var direction: DeviceLinkActivity.Direction = .bidirectional
    var id: LinkMethod { method }
}

struct LocalDeviceIdentity: Codable, Equatable {
    var name: String
    var appearance: DeviceAppearance
    static func load(_ data: Data) -> Self {
        if let stored = try? JSONDecoder().decode(Self.self, from: data) { return stored }
        return defaultIdentity
    }

    static func displayed(_ data: Data) -> Self {
        let stored = load(data)
        let style = DeviceCardStyle.resolve(stored.appearance, product: HardwareCatalog.shared.product(HardwareCatalog.localModel),
                                           legacyDefault: stored.appearance.icon == defaultIdentity.appearance.icon)
        return Self(name: stored.name, appearance: style)
    }

    private static let defaultIdentity: Self = {
        let name = Host.current().localizedName ?? LinkCopy.text("local")
        let model = HardwareCatalog.localModel.lowercased()
        let portable = model.contains("book") || IOPSCopyPowerSourcesInfo().map {
            let info = $0.takeRetainedValue()
            let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as NSArray
            return list.contains { item in
                let description = IOPSGetPowerSourceDescription(info, item as CFTypeRef)?.takeUnretainedValue() as? [String:Any]
                return description?["Type"] as? String == "InternalBattery"
            }
        } == true
        let icon = portable ? "laptopcomputer" : model.contains("imac") ? "desktopcomputer" : "macmini"
        return .init(name: name, appearance: .init(icon: icon, colorHex: "#397FC3"))
    }()
}

extension DeviceProfile {
    func methods(entries: [DeviceServiceEntry]) -> [LinkMethod] {
        let builtins = LinkMethod.allCases.filter { method in
            if let kind = method.service { return entries.contains { $0.observation.kind == kind } }
            if method == .control { return controlPeer != nil }
            return linkOptions?[method.rawValue] != nil
        }
        return builtins + (configuredLinks ?? []).compactMap { $0.extensionMethod.map(LinkMethod.provided) }
    }
}

extension DeviceManagementModel {
    func connectionLines(for profile: DeviceProfile, now: Date = .now) -> [ConnectionLine] {
        snapshot(profile, entries: savedEntries(for: profile.id), now: now).lines
    }

    func snapshot(_ profile: DeviceProfile, entries: [DeviceServiceEntry], now: Date) -> DeviceConnectionSnapshot {
        let active = activities(for: profile)
        let services = entries.map { connectionStatus(for: $0, now: now) }
        var methods = profile.methods(entries: entries)
        if active.contains(.control), !methods.contains(.control) { methods.append(.control) }
        let lines: [ConnectionLine] = methods.map { method in
            if case .provided(let definition) = method {
                return extensionLine(profile, definition: definition, now: now)
            }
            let targets = entries.filter { $0.observation.kind == method.service }
            let live = active.filter { item in
                if item == .control { return method == .control }
                return targets.contains { $0.id == item.entryID }
            }
            if let first = live.first {
                let status: String
                switch first {
                case .control: status = LinkCopy.text("control.sharing")
                case .sending(_, let mode): status = mode == .unknown ? LinkCopy.text("send.unknown") : L10n.string("devices.airplay." + mode.rawValue)
                case .receiving: status = GraphText.get("receiving")
                case .ssh: status = L10n.string("devices.status.connected")
                }
                return ConnectionLine(method: method, phase: .connected, status: status,
                                      direction: live.count == 1 ? first.direction : .bidirectional)
            }
            if method == .control {
                let bound = profile.controlPeer != nil
                let known = bound && controlSnapshot != nil
                let key = known ? "control.off" : bound ? "control.unknownShort" : "control.unbound"
                return .init(method: method, phase: known ? .disconnected : .unconfirmed, status: LinkCopy.text(key))
            }
            if method == .sidecar, let bound = profile.instances(.sidecar).first?.options.displayID,
               let displays = airPlay.displays {
                let matches = displays.filter { $0.id == bound }
                if matches.count == 1, let display = matches.first, display.markedSidecar, display.active {
                    return .init(method: method, phase: .connected, status: L10n.string("devices.status.connected"), direction: .sending)
                }
                if matches.isEmpty {
                    return .init(method: method, phase: .disconnected, status: L10n.string("devices.status.disconnected"))
                }
            }
            if method.mountable {
                let states = profile.instances(method).map { mountState($0, method: method) }
                switch SessionPresence.combined(states) {
                case .active:
                    let count = states.filter { $0 == .active }.count
                    let suffix = states.count > 1 ? " \(count)/\(states.count)" : ""
                    return .init(method: method, phase: .connected, status: GraphText.get("mounted") + suffix)
                case .inactive:
                    return .init(method: method, phase: .disconnected, status: GraphText.get("unmounted"))
                case .unknown:
                    return .init(method: method, phase: .unconfirmed, status: L10n.string("devices.status.unknown"))
                }
            }
            guard method.service != nil else {
                return .init(method: method, phase: .unconfirmed, status: GraphText.get("configured"))
            }
            let checks = zip(entries, services).compactMap { $0.0.observation.kind == method.service ? $0.1 : nil }
            if targets.contains(where: { entry in pendingReviews.contains { $0.hasSSHIdentityConflict && $0.candidateEntryIDs.contains(entry.id) } }) {
                return .init(method: method, phase: .unconfirmed, status: L10n.string("devices.identity.review"))
            }
            if checks.contains(where: { $0.session == .connecting }) || targets.contains(where: { airPlay.pending == $0.id }) {
                return .init(method: method, phase: .unconfirmed, status: L10n.string("devices.status.connecting"))
            }
            if checks.contains(where: { $0.availability == .available }) {
                return .init(method: method, phase: .unconfirmed, status: L10n.string("devices.status.available"))
            }
            if checks.contains(where: { $0.verification == .failed }) {
                return .init(method: method, phase: .unconfirmed, status: L10n.string("devices.status.authenticationFailed"))
            }
            let summary = DeviceStatusResolver.resolve(checks)
            let uncertain = summary.kind == .unknown || (method == .airplay &&
                (incomingCandidate != nil || airPlay.displays == nil || targets.contains { airPlay.candidate(for: $0) != nil }))
            let inactiveDisplay = method == .airplay && airPlay.displays != nil && incomingCandidate == nil &&
                targets.allSatisfy { target in
                    guard let bound = target.airPlay?.displayID, let displays = airPlay.displays else { return false }
                    return !displays.contains { $0.id == bound || AirPlayDisplay.normalized($0.name) == AirPlayDisplay.normalized(target.observation.name) }
                }
            if inactiveDisplay {
                return .init(method: method, phase: .disconnected, status: L10n.string("devices.status.disconnected"))
            }
            let key = uncertain ? "devices.status.unknown" : summary.kind == .reachable ? "devices.status.reachable" : "devices.status.unreachable"
            return .init(method: method, phase: .unconfirmed, status: L10n.string(key))
        }
        return DeviceConnectionSnapshot(lines: lines, checks: services, observedAt: linkedControl(profile) ? controlSnapshot?.observedAt : sampledAt)
    }
}
