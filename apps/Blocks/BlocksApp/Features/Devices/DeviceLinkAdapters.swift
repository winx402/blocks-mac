import AppKit
import Foundation

enum LinkDestination {
    static func url(method: LinkMethod, address: String) -> URL? {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let scheme = method.scheme,
              !raw.contains("\\"), !raw.contains("@"), !raw.contains("%"),
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: raw.contains("://") ? raw : scheme + "://" + raw),
              parts.scheme?.lowercased() == scheme, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              let host = parts.host, !host.isEmpty,
              host.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:[]")).contains($0) }),
              !host.hasPrefix("-"), parts.port.map({ (1...65535).contains($0) }) ?? true,
              !parts.path.split(separator: "/").contains("..") else { return nil }
        if method == .rdp {
            guard parts.path.isEmpty else { return nil }
            // Microsoft's legacy rdp:// grammar places a typed attribute where
            // Foundation expects an RFC host:port. Preserve the validated bytes.
            let raw = "rdp://full%20address=s:" + host + (parts.port.map { ":\($0)" } ?? "")
            let bytes = Array(raw.utf8)
            return CFURLCreateWithBytes(nil, bytes, bytes.count, CFStringBuiltInEncodings.UTF8.rawValue, nil) as URL?
        }
        if method == .vnc && !parts.path.isEmpty { return nil }
        if method.mountable && parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty { return nil }
        return parts.url
    }

    static func matches(_ volume: URL, configured: URL) -> Bool {
        if configured.scheme == "rdp" {
            return volume.absoluteString.caseInsensitiveCompare(configured.absoluteString) == .orderedSame
        }
        func port(_ value: URLComponents) -> Int? {
            value.port ?? ["smb": 445, "https": 443, "sftp": 22, "vnc": 5900][value.scheme?.lowercased() ?? ""]
        }
        func normalized(_ host: String) -> String {
            let lower = host.lowercased()
            return lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        }
        guard let a = URLComponents(url: volume, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: configured, resolvingAgainstBaseURL: false),
              let host = a.host, let other = b.host, normalized(host) == normalized(other),
              a.scheme?.lowercased() == b.scheme?.lowercased(), port(a) == port(b) else { return false }
        return a.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
            b.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func mountedSources() async -> VolumeInventory? {
        await Task.detached(priority: .utility) { VolumeInventory.read() }.value
    }

    @MainActor static func open(_ method: LinkMethod, address: String) async -> Bool {
        let workspace = NSWorkspace.shared
        if method == .phone {
            guard let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.ScreenContinuity") else { return false }
            return (try? await workspace.openApplication(at: app, configuration: .init())) != nil
        }
        if method.systemManaged {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") else { return false }
            return workspace.open(url)
        }
        guard let url = url(method: method, address: address) else { return false }
        if method.mountable {
            guard let finder = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return false }
            return (try? await workspace.open([url], withApplicationAt: finder, configuration: .init())) != nil
        }
        return workspace.open(url)
    }
}

extension DeviceManagementModel {
    func mountState(_ instance: ConfiguredLink, method: LinkMethod) -> SessionPresence {
        guard method.mountable, let target = LinkDestination.url(method: method, address: instance.options.address) else {
            return .unknown
        }
        return MountObserver(method: method, sources: mountedLinks, complete: mountsComplete).observe(target).presence
    }
}

struct VolumeInventory: Sendable {
    let sources: [URL]
    let complete: Bool

    // Use the kernel mount snapshot. Reading metadata at a remote mount point
    // can require Files and Folders permission, or block on a suspended server.
    static func sanitized(_ raw: String, type: String) -> URL? {
        let full = type == "smbfs" && raw.hasPrefix("//") ? "smb:" + raw : raw
        guard var parts = URLComponents(string: full),
              parts.scheme == (type == "smbfs" ? "smb" : "https"),
              let host = parts.host, !host.isEmpty, !parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil else { return nil }
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    static func read() -> Self? {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return nil }
        defer { free(buffer) }
        var sources: [URL] = []
        var complete = true
        for index in 0..<Int(count) {
            var entry = buffer[index]
            let type = withUnsafeBytes(of: &entry.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard type == "smbfs" || type == "webdav" else { continue }
            let raw = withUnsafeBytes(of: &entry.f_mntfromname) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let raw, let target = sanitized(raw, type: type) else { complete = false; continue }
            sources.append(target)
        }
        return Self(sources: sources, complete: complete)
    }
}
