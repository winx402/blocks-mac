import AppKit
import CryptoKit
import OSLog

/// Universal Control's peer is distinct from a Bonjour device ID. Never join them
/// by name, IP, model, or by assuming that the only saved Mac is the peer.
struct ControlSnapshot: Equatable, Sendable {
    let peers: Set<String>
    let observedAt: Date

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

    func reset(at date: Date) {
        boundary = date
        last = nil
    }

    private static func started(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
    }

    func sample() -> (ControlSnapshot?, Set<SocketObservation>) {
        (read(), SocketObservation.incoming() ?? [])
    }

    func read() -> ControlSnapshot? {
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
            return value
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
    func linkedControl(_ profile: DeviceProfile) -> Bool {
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
