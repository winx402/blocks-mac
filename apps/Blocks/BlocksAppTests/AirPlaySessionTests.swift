import SwiftUI
import XCTest
@testable import Blocks

@MainActor
final class AirPlaySessionTests: XCTestCase {
    let display = AirPlayDisplay(id: UUID(), name: "Studio", mode: .mirror, markedAirPlay: true, active: true)
    func observation(_ name: String = "Studio", id: String = "12:34:56:78:90:AB") -> DeviceObservation {
        DeviceObservation(kind: .airplay, name: name, host: "studio.local.", port: 7000, model: nil,
                          evidence: [.init(kind: "airplay.deviceid", value: id)], source: "bonjour:_airplay._tcp/local.",
                          observedAt: Date())
    }

    func fixture() throws -> (DeviceManagementModel, DeviceServiceEntry, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("devices.json")
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(observation(), nickname: "Desk")
        return (DeviceManagementModel(fileURL: url), entry, url)
    }

    func testConfirmedDisplaySurvivesRestartButSessionDoesNot() async throws {
        let (model, entry, url) = try fixture()
        model.airPlay.accept([display], now: .now)
        XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
        try model.airPlay.bind(display, to: entry)
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .connected)
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertNotEqual(reopened.deviceStatus(for: [entry]).kind, .connected)
        reopened.airPlay.accept([display], now: .now)
        let start = reopened.airPlay.sessions[entry.id]?.observedAt
        XCTAssertNotNil(start)
        reopened.airPlay.accept([.init(id: display.id, name: "Studio", mode: .extended, markedAirPlay: true, active: true)], now: .distantFuture)
        XCTAssertEqual(reopened.airPlay.sessions[entry.id]?.observedAt, start)
        XCTAssertEqual(reopened.airPlay.sessions[entry.id]?.mode, .extended)
        reopened.airPlay.accept([], now: .now)
        XCTAssertNotEqual(reopened.deviceStatus(for: [entry]).kind, .connected)
    }

    func testUncertainReadAndAmbiguousDisplaysCannotEstablishSession() async throws {
        let (model, entry, _) = try fixture()
        model.airPlay.accept([display, display], now: .now)
        XCTAssertThrowsError(try model.airPlay.bind(display, to: entry))
        model.airPlay.accept([display], now: .now)
        try model.airPlay.bind(display, to: entry)
        model.airPlay.accept(nil, now: .now)
        XCTAssertTrue(model.airPlay.sessions.isEmpty)
        model.airPlay.accept([.init(id: UUID(), name: display.name, mode: .mirror, markedAirPlay: true, active: true)], now: .now)
        XCTAssertTrue(model.airPlay.sessions.isEmpty)
    }

    func testDisplayDecodeRejectsIncompleteSnapshots() async throws {
        let raw = Data(#"{"SPDisplaysDataType":[{"spdisplays_ndrvs":[{"_name":"Studio","_spdisplays_displayID":"2","spdisplays_online":"spdisplays_yes","spdisplays_connection_type":"spdisplays_airplay"}]}]}"#.utf8)
        let screen = AirPlayDisplays.Screen(id: display.id, active: true, mirrored: true, extended: false)
        XCTAssertEqual(AirPlayDisplays.decode(raw, screens: [2: screen]), [display])
        XCTAssertNil(AirPlayDisplays.decode(raw, screens: [3: screen]))
        XCTAssertNil(AirPlayDisplays.decode(Data(), screens: [:]))
    }

    func testLocalDisplayReader() async throws {
        let screens = await AirPlayDisplays.snapshot()
        if let screens { XCTAssertTrue(screens.allSatisfy { !$0.name.isEmpty }) }
    }
}

extension AirPlaySessionTests {
    func testTimelineIsBoundedAndDiskContainsNoLiveSession() async throws {
        let (model, entry, url) = try fixture()
        let monitor = model.airPlay
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        monitor.networkChanged("test")
        monitor.willSleep()
        monitor.didWake()
        monitor.accept([], now: .now)
        let restored = try DeviceDirectory(fileURL: url)
        let events = try XCTUnwrap(restored.entries.first?.airPlay?.events)
        XCTAssertTrue(events.map(\.kind).starts(with: [.bound, .detected, .networkChanged, .sleep, .wake]))
        XCTAssertEqual(events.last?.kind, .endedUnknown)
        var history = AirPlayRecord()
        for i in 0..<100 { history.append(.init(.networkChanged, time: Date(timeIntervalSince1970: Double(i)))) }
        XCTAssertEqual(history.events.count, 60)
        XCTAssertEqual(history.events.first?.time.timeIntervalSince1970, 40)
    }

    func testHomeNetworkNeedsRouterIdentity() async throws {
        XCTAssertNil(AirPlayNetwork.fingerprint(router: "192.0.2.1", hardware: ""))
        XCTAssertNil(AirPlayNetwork.fingerprint(router: "192.0.2.1", hardware: "00:00:00:00:00:00"))
        let a = AirPlayNetwork.fingerprint(router: "192.0.2.1", hardware: "02:12:34:56:78:90")
        XCTAssertNotNil(a)
        XCTAssertNotEqual(a, AirPlayNetwork.fingerprint(router: "192.0.2.1", hardware: "02:12:34:56:78:91"))
    }
}

extension AirPlaySessionTests {
    func testNeverToggleASelectedOrAmbiguousTarget() async throws {
        let row = AirPlayControlRow(name: "Studio", selected: true)
        let other = AirPlayControlRow(name: "Room", selected: false)
        XCTAssertFalse(try AirPlayControlRow.shouldPress([row], name: row.name, connect: true))
        XCTAssertTrue(try AirPlayControlRow.shouldPress([row], name: row.name, connect: false))
        XCTAssertThrowsError(try AirPlayControlRow.shouldPress([row, row], name: row.name, connect: false))
        XCTAssertThrowsError(try AirPlayControlRow.shouldPress([row, other], name: other.name, connect: true))
        XCTAssertThrowsError(try AirPlayControlRow.shouldPress([.init(name: row.name, selected: nil)], name: row.name, connect: true))
        XCTAssertTrue(AirPlayReceiver.unique(observation(), in: [observation(), observation()]))
        XCTAssertFalse(AirPlayReceiver.unique(observation(), in: [observation(), observation(id: "22:34:56:78:90:AB")]))
    }

    func testNoConfirmationNeverRepeatsToggle() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        var requests = 0
        monitor.driver = .init(snapshot: { [] }, permitted: { true }, available: { _ in true },
                               request: { _, _, _ in requests += 1 }, pause: {})
        monitor.perform(.connect, for: entry)
        monitor.perform(.connect, for: entry)
        await monitor.action?.value
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(monitor.feedback[entry.id], .timeout)
        XCTAssertTrue(monitor.sessions.isEmpty)
    }

    func testConnectAndReconnectMustFollowObservedDisplay() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        var displays: [AirPlayDisplay] = []
        var calls = [Bool]()
        monitor.driver = .init(snapshot: { displays }, permitted: { true }, available: { _ in true },
                               request: { _, on, _ in calls.append(on); displays = on ? [self.display] : [] }, pause: {})
        monitor.perform(.connect, for: entry)
        await monitor.action?.value
        XCTAssertNotNil(monitor.sessions[entry.id])
        monitor.perform(.reconnect, for: model.entries[0])
        await monitor.action?.value
        XCTAssertEqual(monitor.feedback[entry.id], .restored)
        monitor.perform(.disconnect, for: model.entries[0])
        await monitor.action?.value
        XCTAssertEqual(calls, [true, false, true, false])
        XCTAssertEqual(model.entries.first?.airPlay?.events.last?.kind, .disconnected)
        XCTAssertTrue(monitor.sessions.isEmpty)
    }
}

extension AirPlaySessionTests {
    func testWakeRestoresOnceOnlyOnSameNetworkAndPreservesMode() async throws {
        let (model, entry, url) = try fixture()
        let monitor = model.airPlay
        var visible = true
        var calls = 0
        monitor.driver = .init(snapshot: { visible ? [self.display] : [] }, permitted: { true }, available: { _ in true },
                               request: { _, on, network in
                                   XCTAssertTrue(on)
                                   XCTAssertEqual(network, "fixture")
                                   calls += 1
                                   visible = true
                               }, currentNetwork: { "fixture" }, present: { _ in visible }, receiverIdle: { true }, pause: {})
        monitor.networkChanged("fixture")
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        XCTAssertNil(model.entries[0].airPlay?.allowedNetwork)
        try monitor.setRestore(true, entry: model.entries[0])
        XCTAssertEqual(try DeviceDirectory(fileURL: url).entries.first?.airPlay?.allowedNetwork, "fixture")
        monitor.willSleep()
        visible = false
        monitor.didWake()
        monitor.accept([], now: .now)
        await monitor.action?.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(monitor.feedback[entry.id], .restored)
        monitor.accept([], now: .now)
        monitor.didWake()
        monitor.accept([], now: .now)
        XCTAssertNil(monitor.action)
        XCTAssertEqual(calls, 1)
    }

    func testNoRecoveryAfterManualDisconnectNetworkChangeOrMissingEvidence() async throws {
        for reason in ["manual", "network", "unknown", "stillVisible", "readFailed", "unavailable", "disabled"] {
            let (model, entry, _) = try fixture()
            let monitor = model.airPlay
            var online = true
            var network: String? = "fixture"
            var probes = 0
            monitor.driver = .init(snapshot: { [] }, permitted: { true }, available: { _ in probes += 1; return false },
                                   request: { _,_,_ in XCTFail("Unexpected toggle for " + reason) },
                                   currentNetwork: { network }, present: { _ in online }, receiverIdle: { true }, pause: {})
            monitor.networkChanged(network)
            monitor.accept([display], now: .now)
            try monitor.bind(display, to: entry)
            if reason != "disabled" { try monitor.setRestore(true, entry: model.entries[0]) }
            if reason == "manual" {
                monitor.perform(.disconnect, for: model.entries[0])
                monitor.cancelAction()
            }
            monitor.willSleep()
            if reason == "network" { network = "other" }
            if reason == "unknown" { network = nil }
            online = reason == "stillVisible"
            monitor.didWake()
            monitor.accept(reason == "readFailed" ? nil : [], now: .now)
            await monitor.action?.value
            XCTAssertEqual(probes, reason == "unavailable" ? 1 : 0, reason)
            XCTAssertNil(monitor.ticket)
        }
    }

    func testMovingEntryForgetsNetworkAndDisplayBinding() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        monitor.driver.currentNetwork = { "test" }
        monitor.driver.receiverIdle = { true }
        monitor.networkChanged("test")
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        try monitor.setRestore(true, entry: model.entries[0])
        try model.move(entryID: entry.id, from: entry.deviceID, to: .newProfile(nickname: "Other"), emptyPolicy: .archive)
        XCTAssertNil(model.entries.first?.airPlay)
        XCTAssertNotEqual(model.deviceStatus(for: model.entries).kind, .connected)
    }
}

extension AirPlaySessionTests {
    func testSessionHistoryKeepsOneIDAcrossModesAndStartsANewSessionAfterRemoval() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        let original = try XCTUnwrap(monitor.sessions[entry.id]?.id)
        monitor.accept([.init(id: display.id, name: display.name, mode: .extended, markedAirPlay: true, active: true)], now: .now)
        monitor.accept([], now: .now)
        let events = try XCTUnwrap(model.entries[0].airPlay?.events)
        XCTAssertEqual(events.suffix(3).map(\.sessionID), [original, original, original])
        monitor.accept([display], now: .now)
        XCTAssertNotEqual(monitor.sessions[entry.id]?.id, original)
    }

    func testNetworkChangeDuringWakeProbePreventsToggle() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        var online = true
        var network = "allowed"
        monitor.driver = .init(snapshot: { [] }, permitted: { true }, available: { _ in network = "other"; return true },
                               request: { _, _, _ in XCTFail("Changed networks before press") },
                               currentNetwork: { network }, present: { _ in online }, receiverIdle: { true }, pause: {})
        monitor.networkChanged(network)
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        try monitor.setRestore(true, entry: model.entries[0])
        monitor.willSleep()
        online = false
        monitor.didWake()
        monitor.accept([], now: .now)
        await monitor.action?.value
        XCTAssertEqual(monitor.feedback[entry.id], .cancelled)
        XCTAssertNil(monitor.ticket)
    }

    func testDeniedPermissionDoesNotBrowse() async throws {
        let (model, entry, _) = try fixture()
        model.airPlay.driver.permitted = { false }
        model.airPlay.driver.available = { _ in XCTFail("Unexpected probe"); return true }
        model.airPlay.perform(.connect, for: entry)
        await model.airPlay.action?.value
        XCTAssertEqual(model.entries[0].airPlay?.events.map(\.kind), [.connectRequested, .permission])
        XCTAssertNil(model.airPlay.pending)
    }
}

extension AirPlaySessionTests {
    func testObservationGapDoesNotCreateDisconnectOrNewSession() throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        let id = try XCTUnwrap(monitor.sessions[entry.id]?.id)
        monitor.accept(nil, now: .now)
        XCTAssertTrue(monitor.sessions.isEmpty)
        monitor.accept([display], now: .now)
        XCTAssertEqual(monitor.sessions[entry.id]?.id, id)
        XCTAssertEqual(model.entries.first?.airPlay?.events.last?.kind, .observationRestored)
        monitor.accept(nil, now: .now)
        monitor.accept([], now: .now)
        XCTAssertEqual(model.entries.first?.airPlay?.events.last?.kind, .endedUnknown)
    }

    func testSidecarNeedsExplicitTransportAndUniqueOwner() throws {
        let (model, entry, _) = try fixture()
        let other = try model.addCustomDevice(name: "Other", methods: ["sidecar"])
        let pad = AirPlayDisplay(id: UUID(), name: "Tablet", mode: .extended, markedAirPlay: false, active: true, markedSidecar: true)
        model.airPlay.accept([display], now: .now)
        XCTAssertThrowsError(try model.bindSidecar(display, to: entry.deviceID))
        model.airPlay.accept([pad], now: .now)
        try model.bindSidecar(pad, to: other)
        XCTAssertThrowsError(try model.bindSidecar(pad, to: entry.deviceID))
        let profile = try XCTUnwrap(model.profiles.first { $0.id == other })
        XCTAssertEqual(model.deviceStatus(for: [], profileID: other).kind, .connected)
        model.airPlay.accept([], now: .now)
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .disconnected)
    }
}

extension AirPlaySessionTests {
    func testVirtualReceiverUsesDecimalCGSDIDAndLiveTopologyWhenOnlineIsMissing() throws {
        let virtual = AirPlayDisplays.Screen(id: display.id, active: true, mirrored: false, extended: true)
        var row = ["_name": "Test receiver", "_spdisplays_CGSDID": "49", "_spdisplays_displayID": "31",
                   "spdisplays_connection_type": "spdisplays_airplay", "spdisplays_virtualdevice": "spdisplays_yes",
                   "spdisplays_mirror": "spdisplays_off"]
        func decode(_ screens: [UInt32: AirPlayDisplays.Screen]) throws -> [AirPlayDisplay]? {
            let data = try JSONSerialization.data(withJSONObject: ["SPDisplaysDataType": [["spdisplays_ndrvs": [row]]]])
            return AirPlayDisplays.decode(data, screens: screens)
        }
        let match = try XCTUnwrap(decode([49: virtual])?.first)
        XCTAssertTrue(match.active)
        XCTAssertTrue(match.markedAirPlay)
        XCTAssertEqual(match.mode, .extended)
        XCTAssertNil(try decode([31: virtual]))
        row["spdisplays_online"] = "spdisplays_no"
        XCTAssertEqual(try decode([49: virtual])?.first?.active, false)
        row["spdisplays_online"] = nil
        row["_spdisplays_CGSDID"] = nil
        XCTAssertEqual(try decode([49: virtual])?.first?.active, true)
        XCTAssertNil(try decode([49: virtual, 31: virtual]))
        row["spdisplays_connection_type"] = nil
        XCTAssertEqual(try decode([49: virtual])?.first?.active, false)
    }
}

extension AirPlaySessionTests {
    private func modeRoute(_ mode: AirPlayMode, source: UUID, extra: [AirPlayModeRoute.Screen] = []) throws -> AirPlayModeRoute {
        let mirrored = mode == .mirror
        let main = AirPlayModeRoute.Screen(id: 2, uuid: source, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                           active: true, inMirrorSet: mirrored, mirrors: 0)
        let receiver = AirPlayModeRoute.Screen(id: 49, uuid: display.id,
                                               bounds: CGRect(x: mirrored ? 0 : -1280, y: 0, width: 1280, height: 720),
                                               active: true, inMirrorSet: mirrored, mirrors: mirrored ? 2 : 0)
        return try XCTUnwrap(AirPlayModeRoute(mainID: main.id, targetID: receiver.uuid, screens: [main, receiver] + extra))
    }

    private var extendedDisplay: AirPlayDisplay {
        .init(id: display.id, name: display.name, mode: .extended, markedAirPlay: true, active: true)
    }

    private func modeFixture() throws -> (DeviceManagementModel, URL) {
        let (model, entry, url) = try fixture()
        let monitor = model.airPlay
        let route = try modeRoute(.extended, source: UUID())
        let screen = extendedDisplay
        monitor.driver = .init(
            modeRoute: { _ in route },
            applyMode: { _, _ in XCTFail("Unexpected display change") },
            snapshot: { [screen] },
            permitted: { XCTFail("Mode switching must not consult AX"); return false },
            available: { _ in XCTFail("No network probe for a mode change"); return false },
            request: { _, _, _ in XCTFail("Never toggle a connection for a mode change") },
            pause: {}
        )
        monitor.accept([screen], now: .now)
        try monitor.bind(screen, to: entry)
        return (model, url)
    }

    func testDisplayRouteRejectsMainScreenAmbiguousTargetsAndUnrelatedMirrorGroups() throws {
        let route = try modeRoute(.extended, source: UUID())
        XCTAssertNil(AirPlayModeRoute(mainID: 2, targetID: route.main.uuid, screens: [route.main, route.target]))
        XCTAssertNil(AirPlayModeRoute(mainID: 2, targetID: display.id, screens: [route.main, route.target, route.target]))
        let other = AirPlayModeRoute.Screen(id: 7, uuid: UUID(), bounds: .zero, active: true, inMirrorSet: true, mirrors: 2)
        XCTAssertNil(AirPlayModeRoute(mainID: 2, targetID: display.id, screens: [route.main, route.target, other]))
        XCTAssertNil(AirPlayModeRoute(mainID: 49, targetID: other.uuid, screens: [route.main, route.target, other]))
    }

    func testExtensionOriginRespectsPreviousPositionAndOtherDisplays() throws {
        let source = UUID()
        let previous = try modeRoute(.extended, source: source)
        let mirrored = try modeRoute(.mirror, source: source)
        XCTAssertEqual(mirrored.extensionOrigin(previous: previous), CGPoint(x: -1280, y: 0))
        XCTAssertEqual(mirrored.extensionOrigin(previous: nil), CGPoint(x: 1920, y: 0))
        let other = AirPlayModeRoute.Screen(id: 7, uuid: UUID(), bounds: previous.target.bounds,
                                            active: true, inMirrorSet: false, mirrors: 0)
        let occupied = try modeRoute(.mirror, source: source, extra: [other])
        XCTAssertEqual(occupied.extensionOrigin(previous: previous), CGPoint(x: 1920, y: 0))
    }

    func testMirrorConsentIsOptInAndInvalidatedBySourceOrSessionChanges() throws {
        let (model, _) = try modeFixture()
        let monitor = model.airPlay
        let entry = model.entries[0]
        let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
        XCTAssertTrue(monitor.needsMirrorConfirmation(request))
        monitor.mirrorConsent = AirPlayMirrorConsent(request)
        XCTAssertFalse(monitor.needsMirrorConfirmation(request))
        let changed = try modeRoute(.extended, source: UUID())
        monitor.driver.modeRoute = { _ in changed }
        monitor.accept([extendedDisplay], now: .now)
        XCTAssertTrue(monitor.needsMirrorConfirmation(request))
        monitor.mirrorConsent = AirPlayMirrorConsent(request)
        monitor.accept([], now: .now)
        XCTAssertNil(monitor.mirrorConsent)
    }

    func testModeRoundTripRequiresNoAXAndKeepsSessionAndHistory() async throws {
        let (model, url) = try modeFixture()
        let monitor = model.airPlay
        let entry = model.entries[0]
        let original = try XCTUnwrap(monitor.sessions[entry.id])
        let normal = try XCTUnwrap(monitor.driver.modeRoute(display.id))
        let mirrored = try modeRoute(.mirror, source: normal.main.uuid)
        let extended = extendedDisplay
        let mirror = display
        var route = normal
        var applied: [AirPlayMode] = []
        monitor.driver.modeRoute = { _ in route }
        monitor.driver.snapshot = { [route.mode == .mirror ? mirror : extended] }
        monitor.driver.applyMode = { request, prior in
            XCTAssertEqual(request.sessionID, original.id)
            XCTAssertEqual(request.route, route)
            XCTAssertEqual(prior, request.destination == .mirror ? nil : normal)
            applied.append(request.destination)
            route = request.destination == .mirror ? mirrored : normal
        }
        for mode in [AirPlayMode.mirror, .extended] {
            let request = try XCTUnwrap(monitor.modeRequest(for: model.entries[0], destination: mode))
            if mode == .mirror {
                monitor.approveMirror(request, entry: model.entries[0], remember: true)
            } else {
                monitor.perform(.changeMode(request), for: model.entries[0])
            }
            monitor.perform(.changeMode(request), for: model.entries[0])
            XCTAssertNil(monitor.modeRequest(for: model.entries[0], destination: mode))
            await monitor.action?.value
            XCTAssertEqual(monitor.sessions[entry.id]?.id, original.id)
            XCTAssertEqual(monitor.sessions[entry.id]?.mode, mode)
            XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .connected)
            XCTAssertNil(monitor.feedback[entry.id])
            XCTAssertNil(monitor.pending)
            XCTAssertNil(monitor.modePending)
        }
        XCTAssertEqual(applied, [.mirror, .extended])
        let next = try XCTUnwrap(monitor.modeRequest(for: model.entries[0], destination: .mirror))
        XCTAssertFalse(monitor.needsMirrorConfirmation(next))
        let history = try XCTUnwrap(DeviceDirectory(fileURL: url).entries.first?.airPlay?.events)
        XCTAssertEqual(history.suffix(4).map(\.kind), [.modeRequested, .modeChanged, .modeRequested, .modeChanged])
        XCTAssertEqual(history.suffix(4).map(\.mode), [.mirror, .mirror, .extended, .extended])
        XCTAssertTrue(history.suffix(4).allSatisfy { $0.sessionID == original.id })
    }

    func testModeSwitchRequiresActualAirPlayAndRejectsStaleConfirmation() async throws {
        let (model, _) = try modeFixture()
        let monitor = model.airPlay
        let entry = model.entries[0]
        XCTAssertNil(monitor.modeRequest(for: entry, destination: .extended))
        XCTAssertNil(monitor.modeRequest(for: entry, destination: .unknown))
        let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
        monitor.accept([], now: .now)
        monitor.accept([extendedDisplay], now: .now)
        monitor.perform(.changeMode(request), for: model.entries[0])
        await monitor.action?.value
        XCTAssertEqual(monitor.feedback[entry.id], .modeTargetChanged)
        let ordinary = AirPlayDisplay(id: display.id, name: display.name, mode: .extended, markedAirPlay: false, active: true)
        monitor.accept([ordinary], now: .now)
        XCTAssertNil(monitor.modeRequest(for: model.entries[0], destination: .mirror))
    }

    func testModeSwitchRechecksMainDisplayAfterApproval() async throws {
        let (model, _) = try modeFixture()
        let monitor = model.airPlay
        let entry = model.entries[0]
        let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
        let differentSource = try modeRoute(.extended, source: UUID())
        monitor.driver.modeRoute = { _ in differentSource }
        monitor.perform(.changeMode(request), for: entry)
        await monitor.action?.value
        XCTAssertEqual(monitor.feedback[entry.id], .modeTargetChanged)
        XCTAssertEqual(monitor.sessions[entry.id]?.mode, .extended)
    }

    func testModeRequestRejectedOrUnconfirmedNeverRetriesOrFakesSuccess() async throws {
        for rejected in [false, true] {
            let (model, _) = try modeFixture()
            let monitor = model.airPlay
            var submitted = 0
            monitor.driver.applyMode = { _, _ in
                submitted += 1
                if rejected { throw AirPlayModeError.rejected }
            }
            let entry = model.entries[0]
            let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
            monitor.perform(.changeMode(request), for: entry)
            await monitor.action?.value
            XCTAssertEqual(submitted, 1)
            XCTAssertEqual(monitor.feedback[entry.id], rejected ? .modeRejected : .modeUnconfirmed)
            XCTAssertEqual(monitor.sessions[entry.id]?.mode, .extended)
            XCTAssertFalse(model.entries[0].airPlay!.events.contains { $0.kind == .modeChanged })
        }
    }
}

extension AirPlaySessionTests {
    func testDisappearingTargetAndCancellationBlockModeChange() async throws {
        for cancel in [true, false] {
            let (model, _) = try modeFixture()
            let monitor = model.airPlay
            let entry = model.entries[0]
            let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
            monitor.driver.snapshot = { [] }
            monitor.perform(.changeMode(request), for: entry)
            let action = monitor.action
            if cancel { monitor.cancelAction() }
            await action?.value
            XCTAssertNil(monitor.modePending)
            XCTAssertEqual(monitor.feedback[entry.id], cancel ? .cancelled : .modeTargetChanged)
            XCTAssertFalse(model.entries[0].airPlay!.events.contains { $0.kind == .modeRequested })
        }
    }

    func testAirPlayDetailsModeControlLayout() throws {
        let (model, _) = try modeFixture()
        let details = VStack(alignment: .leading, spacing: 12) {
            AirPlayDetails(model: model, monitor: model.airPlay, entry: model.entries[0])
        }.padding(16).frame(width: 500, alignment: .leading).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: details)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setContentSize(host.fittingSize)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, 500, accuracy: 1)
            XCTAssertGreaterThan(host.bounds.height, 120)
            XCTAssertLessThan(host.bounds.height, 400)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = "airplay-mode-\(appearance.rawValue).png"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

extension AirPlaySessionTests {
    func testChangeModeRequiresLiveSessionAndNoDisplayConflict() async throws {
        XCTAssertEqual(ConnectionPolicy.decide(.changeMode, supported: [.changeMode], session: .unknown), .refresh)
        XCTAssertEqual(ConnectionPolicy.decide(.changeMode, supported: [.changeMode], session: .inactive), .blocked)
        XCTAssertEqual(ConnectionPolicy.decide(.changeMode, supported: [.changeMode], session: .active, conflict: true), .blocked)
        let (model, _) = try modeFixture()
        let monitor = model.airPlay
        let entry = model.entries[0]
        let request = try XCTUnwrap(monitor.modeRequest(for: entry, destination: .mirror))
        let pad = AirPlayDisplay(id: UUID(), name: "Tablet", mode: .extended, markedAirPlay: false, active: true, markedSidecar: true)
        monitor.driver.snapshot = { [self.extendedDisplay, pad] }
        monitor.perform(.changeMode(request), for: entry)
        await monitor.action?.value
        XCTAssertEqual(monitor.feedback[entry.id], .modeTargetChanged)
        XCTAssertNil(monitor.modeRequest(for: model.entries[0], destination: .mirror))
    }
}

extension AirPlaySessionTests {
    func testUnassignedDisplayModeChangeDoesNotCreateOrClaimADevice() async throws {
        let (model, entry, url) = try fixture()
        let monitor = model.airPlay
        let source = UUID()
        let normal = try modeRoute(.extended, source: source)
        let mirrored = try modeRoute(.mirror, source: source)
        let extended = extendedDisplay
        let mirror = display
        var route = normal
        var writes = 0
        monitor.driver = .init(
            modeRoute: { _ in route }, applyMode: { request, _ in
                XCTAssertNil(request.owner)
                writes += 1
                route = request.destination == .mirror ? mirrored : normal
            },
            snapshot: { [route.mode == .mirror ? mirror : extended] },
            permitted: { XCTFail("No AX required"); return false }, pause: {}
        )
        monitor.accept([extended], now: .now)
        let id = try XCTUnwrap(monitor.standaloneSession?.id)
        for destination in [AirPlayMode.mirror, .extended] {
            let request = try XCTUnwrap(monitor.modeRequest(for: nil, destination: destination))
            XCTAssertEqual(request.name, display.name)
            monitor.perform(.changeMode(request), for: nil)
            await monitor.action?.value
            XCTAssertEqual(monitor.standaloneSession?.id, id)
            XCTAssertEqual(monitor.standaloneSession?.mode, destination)
            XCTAssertNil(monitor.feedback[id])
            XCTAssertNil(monitor.sessions[entry.id])
            XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
        }
        XCTAssertEqual(writes, 2)
        let stored = try DeviceDirectory(fileURL: url)
        XCTAssertEqual(stored.entries, [entry])
        XCTAssertEqual(stored.profiles.count, 1)
        try monitor.bind(extended, to: entry)
        XCTAssertNil(monitor.standaloneSession)
        XCTAssertNil(monitor.modeRequest(for: nil, destination: .mirror))
        XCTAssertNotNil(monitor.modeRequest(for: model.entries[0], destination: .mirror))
    }

    func testUnassignedDisplayRejectsAmbiguousSourcesAndStaleConfirmation() async throws {
        let (model, _, _) = try fixture()
        let monitor = model.airPlay
        let normal = try modeRoute(.extended, source: UUID())
        monitor.driver = .init(modeRoute: { _ in normal }, applyMode: { _, _ in XCTFail("Unexpected write") })
        let replacement = AirPlayDisplay(id: UUID(), name: display.name, mode: .extended, markedAirPlay: true, active: true)
        monitor.accept([extendedDisplay, replacement], now: .now)
        XCTAssertNil(monitor.standaloneSession)
        monitor.accept([extendedDisplay], now: .now)
        let request = try XCTUnwrap(monitor.modeRequest(for: nil, destination: .mirror))
        monitor.accept([], now: .now)
        monitor.accept([extendedDisplay], now: .now)
        monitor.perform(.changeMode(request), for: nil)
        XCTAssertNil(monitor.pending)
        XCTAssertNotEqual(request.sessionID, monitor.standaloneSession?.id)
    }

    func testLiveDisplayPickerWithNoProfiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = DeviceManagementModel(fileURL: folder.appendingPathComponent("test.json"))
        let route = try modeRoute(.extended, source: UUID())
        model.airPlay.driver.modeRoute = { _ in route }
        model.airPlay.accept([extendedDisplay], now: .now)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNotNil(model.airPlay.modeRequest(for: nil, destination: .mirror))
        let host = NSHostingView(rootView: CurrentAirPlayDisplay(monitor: model.airPlay)
            .padding(12).frame(width: 480).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 108),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThan(host.bounds.height, 150)
        XCTAssertGreaterThan(host.bounds.height, 50)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "airplay-current.png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
