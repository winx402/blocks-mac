import ColorSync
import CoreGraphics
import Foundation

/// Read only the display section. The profiler supplies a name for mirrored
/// displays missing from NSScreen.screens. Its optional fields are not an API.
enum AirPlayDisplays {
    struct Screen: Equatable, Sendable {
        let id: UUID
        let active: Bool
        let mirrored: Bool
        let extended: Bool
    }

    static func snapshot() async -> [AirPlayDisplay]? {
        await Task.detached(priority: .utility) {
            guard let before = topology() else { return nil }
            if before.isEmpty { return [] }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            process.arguments = ["SPDisplaysDataType", "-json", "-timeout", "4"]
            process.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            do { try process.run() } catch { return nil }
            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: watchdog)
            defer { watchdog.cancel() }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, topology() == before else { return nil }
            return decode(data, screens: before)
        }.value
    }

    static func present(_ id: UUID) -> Bool? {
        topology()?.values.contains { $0.id == id }
    }

    private static func topology() -> [UInt32: Screen]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success, Int(count) == ids.count else { return nil }
        var screens: [UInt32: Screen] = [:]
        let activeCount = ids.filter { CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 }.count
        for id in ids where CGDisplayIsBuiltin(id) == 0 {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
            let mirrored = CGDisplayIsInMirrorSet(id) != 0 || CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
            let active = CGDisplayIsAsleep(id) == 0 && (mirrored || CGDisplayIsActive(id) != 0)
            guard let identifier = UUID(uuidString: CFUUIDCreateString(nil, uuid) as String) else { return nil }
            screens[id] = Screen(id: identifier, active: active, mirrored: mirrored, extended: activeCount > 1)
        }
        return screens
    }

    static func decode(_ data: Data, screens: [UInt32: Screen]) -> [AirPlayDisplay]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let gpus = root["SPDisplaysDataType"] as? [[String: Any]] else { return nil }
        var result: [AirPlayDisplay] = []
        var seen = Set<UInt32>()
        for row in gpus.flatMap({ $0["spdisplays_ndrvs"] as? [[String: Any]] ?? [] }) {
            // Virtual displays can report a hexadecimal displayID and a decimal
            // CGSDID for the very same display. Never guess between live IDs.
            let id: UInt32
            if let direct = row["_spdisplays_CGSDID"] {
                guard let parsed = UInt32(String(describing: direct)) else { return nil }
                id = parsed
            } else if let raw = row["_spdisplays_displayID"] {
                let text = String(describing: raw)
                let candidates = Set([UInt32(text), UInt32(text, radix: 16)].compactMap { $0 })
                    .filter { screens[$0] != nil }
                guard candidates.count <= 1 else { return nil }
                guard let parsed = candidates.first else { continue }
                id = parsed
            } else { continue }
            guard let screen = screens[id] else { continue }
            guard seen.insert(id).inserted, let name = row["_name"] as? String, !name.isEmpty else { return nil }
            let transport = row["spdisplays_connection_type"] as? String
            let sidecar = transport == "spdisplays_sidecar" || row["_spdisplays_sidecar"] as? String == "spdisplays_yes"
            let marked = transport == "spdisplays_airplay" || row["_spdisplays_airplay"] as? String == "spdisplays_yes"
            // CG topology was sampled before and after the profiler run.
            // Only an explicitly identified virtual transport may omit online.
            let virtual = row["spdisplays_virtualdevice"] as? String == "spdisplays_yes"
            let missingOnline = row["spdisplays_online"] == nil && virtual && (marked || sidecar)
            let active = screen.active && (missingOnline || row["spdisplays_online"] as? String == "spdisplays_yes")
            let mode: AirPlayMode = screen.mirrored ? .mirror :
                (row["spdisplays_mirror"] as? String == "spdisplays_off" && screen.extended ? .extended : .unknown)
            result.append(.init(id: screen.id, name: name, mode: mode, markedAirPlay: marked && !sidecar, active: active, markedSidecar: sidecar))
        }
        return seen == Set(screens.keys) ? result : nil
    }
}
