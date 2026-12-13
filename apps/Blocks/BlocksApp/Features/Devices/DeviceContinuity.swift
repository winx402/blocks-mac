import AppKit
import CryptoKit
import OSLog

/// Universal Control's peer is distinct from a Bonjour device ID. Never join them
/// by name, IP, model, or by assuming that the only saved Mac is the peer.
struct ControlSnapshot: Equatable, Sendable {
    let peers: Set<String>
    let observedAt: Date
    var confirmedLocalHost: String? = nil

    static func parse(_ message: String, at date: Date) -> Self? {
        let prefix = "Connected Devices IDS: ["
        guard message.hasPrefix(prefix), message.hasSuffix("]") else { return nil }
        let list = message.dropFirst(prefix.count).dropLast()
        if list.isEmpty { return .init(peers: [], observedAt: date) }
        var peers = Set<String>()
        for token in list.split(separator: ",", omittingEmptySubsequences: false) {
            let id = token.trimmingCharacters(in: .whitespaces)
            guard id.utf8.count == 8, id.utf8.allSatisfy({ $0.isASCIIHexDigitForPeer }),
                  id != "00000000" else { return nil }
            let digest = SHA256.hash(data: Data(("universal-control/" + id.uppercased()).utf8))
            guard peers.insert(Data(digest).base64EncodedString()).inserted else { return nil }
        }
        return .init(peers: peers, observedAt: date)
    }
}

private extension UInt8 {
    var isASCIIHexDigitForPeer: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}

/// macOS has no guaranteed schema for these state changes. Query only the live
/// user's Universal Control process, never persist messages or partial deltas.
actor ControlObserver {
    private var last: (pid: pid_t, read: Date, value: ControlSnapshot?)?
    private var boundary = Date.distantPast
    private var resolution: (peer: String, endpoint: ControlEndpoint, time: Date, host: String?)?

    private func resolved(_ name: String?, peer: String, endpoint: ControlEndpoint, at time: Date) {
        guard resolution?.time == time, resolution?.peer == peer, resolution?.endpoint == endpoint else { return }
        resolution?.host = name
    }

    func reset(at date: Date) {
        boundary = date
        resolution = nil
        last = nil
    }

    private static func started(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
    }

    func sample(known: Set<String> = []) -> (ControlSnapshot?, Set<SocketObservation>) {
        (read(known: known), SocketObservation.incoming() ?? [])
    }

    func read(known: Set<String> = []) -> ControlSnapshot? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.universalcontrol")
            .first(where: { $0.executableURL?.path == "/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl" }),
              let launched = app.launchDate ?? Self.started(app.processIdentifier), !app.isTerminated else {
            last = nil
            return nil
        }
        let now = Date()
        let pid = app.processIdentifier
        guard let sockets = SocketObservation.established(pid: pid) else { last = nil; return nil }
        guard !sockets.isEmpty else {
            resolution = nil
            last = nil
            return .init(peers: [], observedAt: now)
        }
        let fresh = last.flatMap { item -> (Date, ControlSnapshot?)? in
            let age = now.timeIntervalSince(item.read)
            return item.pid == pid && age >= 0 && age < 35 ? (item.read, item.value) : nil
        }
        // Overlap adjacent samples so a late write isn't missed.
        let after = max(launched, boundary, fresh?.0.addingTimeInterval(-30) ?? now.addingTimeInterval(-3600))
        var value = fresh?.1
        do {
            let store = try OSLogStore.local()
            let predicate = NSPredicate(format: "process == %@ AND subsystem == %@ AND category == %@",
                                        "UniversalControl", "com.apple.universalcontrol", "EVNT")
            let entries = try store.getEntries(at: store.position(date: after), matching: predicate)
            for case let event as OSLogEntryLog in entries where event.processIdentifier == pid && event.date >= after {
                guard event.composedMessage.hasPrefix("Connected Devices IDS:") else { continue }
                value = ControlSnapshot.parse(event.composedMessage, at: event.date)
            }
            guard !app.isTerminated else { last = nil; return nil }
            last = (pid, now, value)
            guard let value, !value.peers.isEmpty else { return value }
            guard let live = SocketObservation.established(pid: pid), !live.isEmpty else { return nil }
            guard value.peers.count == 1, let peer = value.peers.first, !known.contains(peer),
                  let endpoint = live.first?.controlEndpoint, live.allSatisfy({ $0.controlEndpoint == endpoint })
            else { resolution = nil; return value }
            if resolution?.peer != peer || resolution?.endpoint != endpoint ||
                now.timeIntervalSince(resolution?.time ?? .distantPast) >= 30 {
                // Reverse lookups can take seconds. Publish the live session now,
                // then consume the result only on a matching future sample.
                resolution = (peer, endpoint, now, nil)
                Task.detached(priority: .utility) { [weak self] in
                    let name = endpoint.localHost()
                    await self?.resolved(name, peer: peer, endpoint: endpoint, at: now)
                }
            }
            var resolved = value
            resolved.confirmedLocalHost = resolution?.host
            return resolved
        } catch {
            last = nil
            return nil
        }
    }
}

struct ControlHistoryItem: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let observedAt: Date
    let sharing: Bool
}

extension DeviceProfile {
    mutating func noteControl(_ sharing: Bool, at date: Date) {
        var history = controlHistory ?? []
        guard history.last?.sharing != sharing, sharing || !history.isEmpty else { return }
        history.append(.init(id: UUID(), observedAt: date, sharing: sharing))
        controlHistory = Array(history.suffix(60))
    }


    var hasHandoff: Bool { handoffSupported ?? (controlPeer != nil) }
}

extension DeviceManagementModel {
    /// mDNS can identify an active link, but cannot authorize a device or
    /// replace a saved binding. Never persist a guess from a name or address.
    var inferredControlOwner: UUID? {
        guard singleUnassignedPeer != nil, let host = controlSnapshot?.confirmedLocalHost else { return nil }
        let matching = entries.filter {
            guard let address = $0.observation.host else { return false }
            return address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == host
        }
        let owners = Set(matching.map(\.deviceID))
        guard owners.count == 1, let id = owners.first,
              let profile = profiles.first(where: { $0.id == id }),
              profile.controlPeer == nil, profile.controlAutoLinkDisabled != true,
              matching.contains(where: { $0.observation.source.hasPrefix("bonjour:") }),
              !pendingReviews.contains(where: { !Set($0.candidateEntryIDs).isDisjoint(with: matching.map(\.id)) })
        else { return nil }
        return id
    }

    var hasUnidentifiedControl: Bool {
        guard let snapshot = controlSnapshot, inferredControlOwner == nil else { return false }
        return !snapshot.peers.subtracting(profiles.compactMap(\.controlPeer)).isEmpty
    }

    func linkedControl(_ profile: DeviceProfile) -> Bool {
        if inferredControlOwner == profile.id { return true }
        guard let peer = profile.controlPeer, controlSnapshot?.peers.contains(peer) == true else { return false }
        return profiles.filter { $0.controlPeer == peer }.map(\.id) == [profile.id]
    }

    /// Once a peer is linked we never offer to steal it for another profile.
    var singleUnassignedPeer: String? {
        guard let peers = controlSnapshot?.peers, peers.count == 1, let peer = peers.first,
              !profiles.contains(where: { $0.controlPeer == peer }) else { return nil }
        return peer
    }
}

/// Resolve only the single, already established link-local peer. No network
/// sweep. Require a matching forward record on the same interface.
struct ControlEndpoint: Hashable, Sendable {
    let bytes: Data
    let scope: UInt32

    init?(_ info: in_sockinfo) {
        guard info.insi_vflag & 2 != 0 else { return nil }
        var raw = info.insi_faddr.ina_6
        var data = withUnsafeBytes(of: &raw) { Data($0) }
        guard data[0] == 0xfe, data[1] & 0xc0 == 0x80 else { return nil }
        let embedded = UInt32(data[2]) << 8 | UInt32(data[3])
        data[2] = 0
        data[3] = 0
        bytes = data
        scope = embedded != 0 ? embedded : UInt32(info.insi_v6.in6_ifindex)
        guard scope != 0 else { return nil }
    }

    func localHost() -> String? {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_scope_id = scope
        _ = withUnsafeMutableBytes(of: &address.sin6_addr) { bytes.copyBytes(to: $0) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in6>.size), &host, socklen_t(NI_MAXHOST), nil, 0, NI_NAMEREQD)
            }
        }
        guard result == 0 else { return nil }
        let name = String(cString: host).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard name.hasSuffix(".local"), name.count > 6 else { return nil }
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name + ".", nil, &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        var item = list
        while let current = item?.pointee {
            defer { item = current.ai_next }
            guard current.ai_addrlen == MemoryLayout<sockaddr_in6>.size, let raw = current.ai_addr else { continue }
            var remote = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            if remote.sin6_scope_id == scope && withUnsafeBytes(of: &remote.sin6_addr, { Data($0) }) == bytes {
                return name
            }
        }
        return nil
    }
}
