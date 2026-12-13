import AppKit
import ApplicationServices
import Foundation

enum AirPlayControlError: Error {
    case denied, ambiguous, unavailable, unsupported, timeout, cancelled
    var event: AirPlayEvent.Kind {
        switch self {
        case .denied: .permission
        case .ambiguous: .ambiguous
        case .unavailable: .unavailable
        case .unsupported: .unsupported
        case .timeout: .timeout
        case .cancelled: .cancelled
        }
    }
}

/// Only a fresh, unique, resolved Bonjour identity may authorize a toggle.
/// An open port and a matching label are not identity checks.
enum AirPlayReceiver {
    static func unique(_ target: DeviceObservation, in observations: [DeviceObservation]) -> Bool {
        let evidence = target.evidence.filter { $0.kind == "airplay.deviceid" }
        let name = AirPlayDisplay.normalized(target.name)
        guard evidence.count == 1, !evidence[0].value.isEmpty, !name.isEmpty, target.kind == .airplay,
              let host = target.host, let port = target.port else { return false }
        let matches = observations.filter {
            $0.kind == .airplay && (AirPlayDisplay.normalized($0.name) == name || $0.evidence.contains(evidence[0]))
        }
        return !matches.isEmpty && matches.allSatisfy {
            $0.name == target.name && $0.evidence.filter { $0.kind == "airplay.deviceid" } == evidence &&
            $0.host?.lowercased() == host.lowercased() && $0.port == port
        }
    }

    static func available(_ target: DeviceObservation) async -> Bool {
        guard let host = target.host, let port = target.port,
              let nearby = try? await DeviceDiscovery().airPlayReceivers(),
              unique(target, in: nearby), !Task.isCancelled else { return false }
        return await DeviceTCPCheck().run(host: host, port: port) == .reachable
    }
}

struct AirPlayControlRow: Equatable {
    let name: String
    let selected: Bool?

    static func shouldPress(_ rows: [Self], name: String, connect: Bool) throws -> Bool {
        let matches = rows.filter { AirPlayDisplay.normalized($0.name) == AirPlayDisplay.normalized(name) }
        guard !name.isEmpty, matches.count == 1, matches.first?.name == name else { throw AirPlayControlError.ambiguous }
        guard let selected = matches.first?.selected else { throw AirPlayControlError.unsupported }
        if selected == connect { return false }
        // Never switch away from another target on the user's behalf.
        if connect && rows.contains(where: { $0.name != name && $0.selected != false }) {
            throw AirPlayControlError.ambiguous
        }
        return true
    }
}

/// The Control Center accessibility tree is version-dependent. Use identifiers
/// only, never screen positions, localized substring matching or a second click.
enum AirPlayControl {
    private static func attribute<T>(_ node: AXUIElement, _ key: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success else { return nil }
        return result as? T
    }

    private static func identifier(_ element: AXUIElement) -> String {
        attribute(element, kAXIdentifierAttribute) ?? ""
    }

    private static func descendants(_ roots: [AXUIElement]) throws -> [AXUIElement] {
        var result = roots
        var index = 0
        while index < result.count {
            try Task.checkCancellation()
            guard result.count <= 320 else { throw AirPlayControlError.unsupported }
            let children: [AXUIElement] = attribute(result[index], kAXChildrenAttribute) ?? []
            result.append(contentsOf: children)
            index += 1
        }
        return result
    }

    private static func press(_ node: AXUIElement) throws {
        try Task.checkCancellation()
        guard attribute(node, kAXEnabledAttribute) as Bool? == true,
              AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else {
            throw AirPlayControlError.unsupported
        }
    }

    private static func rows(_ list: AXUIElement) throws -> [(AirPlayControlRow, AXUIElement)] {
        var result: [(AirPlayControlRow, AXUIElement)] = []
        for node in try descendants([list]) {
            let role: String = attribute(node, kAXRoleAttribute) ?? ""
            guard role == kAXCheckBoxRole || role == kAXDisclosureTriangleRole else { continue }
            guard role == kAXCheckBoxRole, identifier(node).hasPrefix("screen-mirroring-device-"),
                  let name: String = attribute(node, kAXDescriptionAttribute), !name.isEmpty else {
                throw AirPlayControlError.unsupported
            }
            let raw: NSNumber? = attribute(node, kAXValueAttribute)
            let checked = raw.flatMap { ($0 == 0 || $0 == 1) ? $0.boolValue : nil }
            result.append((.init(name: name, selected: checked), node))
        }
        return result
    }

    private static func list(in app: AXUIElement) async throws -> AXUIElement {
        var opened = false
        var expanded = false
        for _ in 0..<25 {
            try Task.checkCancellation()
            let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
            let elements = try descendants(windows)
            let lists = elements.filter { identifier($0) == "screen-mirroring-device-list" }
            if lists.count == 1 { return lists[0] }
            guard lists.isEmpty else { throw AirPlayControlError.ambiguous }
            let buttons = elements.filter { identifier($0) == "controlcenter-screen-mirroring" }
            if buttons.count == 1 && !expanded {
                try press(buttons[0])
                expanded = true
            } else if windows.isEmpty && !opened && !expanded {
                var menu: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXExtrasMenuBarAttribute as CFString, &menu) == .success,
                      let menu, CFGetTypeID(menu) == AXUIElementGetTypeID() else { throw AirPlayControlError.unsupported }
                let controls = try descendants([menu as! AXUIElement]).filter {
                    identifier($0) == "com.apple.menuextra.controlcenter"
                }
                guard controls.count == 1 else { throw AirPlayControlError.unsupported }
                try press(controls[0])
                opened = true
            }
            try await Task.sleep(for: .milliseconds(180))
        }
        throw AirPlayControlError.unsupported
    }

    static func request(name: String, connect: Bool, requiredNetwork: String?) async throws {
        guard AXIsProcessTrusted() else { throw AirPlayControlError.denied }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter")
        guard processes.count == 1 else { throw AirPlayControlError.unsupported }
        let app = AXUIElementCreateApplication(processes[0].processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.6)
        let list = try await list(in: app)
        for _ in 0..<12 {
            try Task.checkCancellation()
            let items = try rows(list)
            if items.contains(where: { $0.0.name == name }) {
                guard try AirPlayControlRow.shouldPress(items.map(\.0), name: name, connect: connect) else { return }
                try await Task.sleep(for: .milliseconds(250))
                let latest = try rows(list)
                guard try AirPlayControlRow.shouldPress(latest.map(\.0), name: name, connect: connect),
                      let item = latest.first(where: { $0.0.name == name }) else { return }
                if let requiredNetwork,
                   AirPlayNetwork.current() != requiredNetwork || !SocketObservation.canRestoreOutgoing() {
                    throw AirPlayControlError.cancelled
                }
                try press(item.1)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AirPlayControlError.unavailable
    }
}
