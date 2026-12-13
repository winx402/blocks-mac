import XCTest
@testable import Blocks

@MainActor
final class DeviceInteractionTests: XCTestCase {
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

    func testOnlyCompleteControlSetsAreAccepted() async throws {
        let now = Date()
        let peer = try XCTUnwrap(ControlSnapshot.parse("Connected Devices IDS: [1234ABCD]", at: now)?.peers.first)
        XCTAssertFalse(peer.contains("1234ABCD"))
        XCTAssertEqual(ControlSnapshot.parse("Connected Devices IDS: [1234abcd]", at: now)?.peers, [peer])
        XCTAssertEqual(ControlSnapshot.parse("Connected Devices IDS: []", at: now)?.peers, [])
        XCTAssertEqual(ControlSnapshot.parse("Connected Devices IDS: [1234abcd, ABCD0000]", at: now)?.peers.count, 2)
        for value in ["Connected", "Remote Connected Devices: [1234ABCD]", "Connected Devices IDS: [<private>]",
                      "Connected Devices IDS: [1234abcd, ]", "Connected Devices IDS: [1234abcd, 1234abcd]"] {
            XCTAssertNil(ControlSnapshot.parse(value, at: now))
        }
    }

    func testCapabilityDoesNotCountAsSession() async throws {
        let (model, entry, url) = try fixture()
        try model.setHandoff(true, for: entry.deviceID)
        XCTAssertTrue(try DeviceDirectory(fileURL: url).profiles[0].hasHandoff)
        XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
        XCTAssertThrowsError(try model.setControlPeer("stale", for: entry.deviceID))
    }
}

extension DeviceInteractionTests {
    func testUnassignedPeerDoesNotClaimTheOnlySavedDevice() async throws {
        let (model, entry, url) = try fixture()
        let active = try XCTUnwrap(ControlSnapshot.parse("Connected Devices IDS: [f001CAFE]", at: .now))
        let peer = try XCTUnwrap(active.peers.first)
        model.applyInteractions(active, sockets: [])
        XCTAssertEqual(model.singleUnassignedPeer, peer)
        XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
        try model.setControlPeer(peer, for: entry.deviceID)
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .connected)
        XCTAssertEqual(model.connectionStatus(for: entry).session, .disconnected)
        XCTAssertTrue(model.profiles[0].hasHandoff)
        XCTAssertEqual(model.activities(for: model.profiles[0]), [.control])
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertNotEqual(reopened.deviceStatus(for: [entry]).kind, .connected)
        reopened.applyInteractions(active, sockets: [])
        XCTAssertEqual(reopened.activities(for: reopened.profiles[0]), [.control])
        reopened.applyInteractions(nil, sockets: [])
        XCTAssertTrue(reopened.activities(for: reopened.profiles[0]).isEmpty)
        XCTAssertTrue(reopened.profiles[0].hasHandoff)
        try reopened.setControlPeer(nil, for: entry.deviceID)
        XCTAssertNil(reopened.profiles[0].controlPeer)
    }

    func testMultipleOrChangedPeersRequireNewEvidence() async throws {
        let (model, entry, _) = try fixture()
        let original = try XCTUnwrap(ControlSnapshot.parse("Connected Devices IDS: [0123ABCD]", at: .now))
        let peer = try XCTUnwrap(original.peers.first)
        model.applyInteractions(.init(peers: [peer, "other"], observedAt: .now), sockets: [])
        XCTAssertNil(model.singleUnassignedPeer)
        XCTAssertThrowsError(try model.setControlPeer(peer, for: entry.deviceID))
        model.applyInteractions(original, sockets: [])
        try model.setControlPeer(peer, for: entry.deviceID)
        model.applyInteractions(.init(peers: ["other"], observedAt: .now), sockets: [])
        XCTAssertFalse(model.linkedControl(model.profiles[0]))
        XCTAssertThrowsError(try model.setControlPeer("other", for: entry.deviceID))
    }

    func testIncomingRequiresUserAndSameActiveTransportAndNeverArmsWake() async throws {
        let (model, entry, _) = try fixture()
        let token = SocketObservation(pid: 1, descriptor: 12, remotePort: 50101, generation: 3)
        model.applyInteractions(nil, sockets: [token])
        XCTAssertTrue(model.activities(for: model.profiles[0]).isEmpty)
        try model.confirmIncoming(token, for: entry, content: .window)
        XCTAssertEqual(model.activities(for: model.profiles[0]), [.receiving(entry.id, .window)])
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .connected)
        XCTAssertTrue(model.airPlay.sessions.isEmpty)
        XCTAssertThrowsError(try model.airPlay.setRestore(true, entry: model.entries[0]))
        model.applyInteractions(nil, sockets: [])
        XCTAssertEqual(model.connectionStatus(for: entry).session, .disconnected)
        XCTAssertThrowsError(try model.confirmIncoming(token, for: entry, content: .screen))
    }

    func testConcurrentDeskAndScreenSharingRemainIndependent() async throws {
        let (model, entry, _) = try fixture()
        let active = try XCTUnwrap(ControlSnapshot.parse("Connected Devices IDS: [abcd1111]", at: .now))
        model.applyInteractions(active, sockets: [])
        try model.setControlPeer(active.peers.first, for: entry.deviceID)
        let display = AirPlayDisplay(id: UUID(), name: "Studio", mode: .extended, markedAirPlay: true, active: true)
        model.airPlay.accept([display], now: .now)
        try model.airPlay.bind(display, to: entry)
        XCTAssertEqual(model.activities(for: model.profiles[0]), [.sending(entry.id, .extended), .control])
        model.airPlay.accept([], now: .now)
        XCTAssertEqual(model.activities(for: model.profiles[0]), [.control])
        model.applyInteractions(.init(peers: [], observedAt: .now), sockets: [])
        XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
    }
}

extension DeviceInteractionTests {
    func testRecoveryIsScopedToOutgoingDesktop() async throws {
        let id = UUID()
        XCTAssertEqual(DeviceLinkActivity.control.recovery, .managedBySystem)
        XCTAssertEqual(DeviceLinkActivity.receiving(id, .screen).recovery, .managedBySender)
        XCTAssertEqual(DeviceLinkActivity.receiving(id, .window).direction, .receiving)
        XCTAssertEqual(DeviceLinkActivity.sending(id, .unknown).recovery, .manual)
        XCTAssertEqual(DeviceLinkActivity.sending(id, .mirror).recovery, .wakeCandidate(id))
        XCTAssertEqual(DeviceLinkActivity.sending(id, .extended).direction, .sending)
        XCTAssertEqual(DeviceLinkActivity.ssh(id).recovery, .manual)
    }

    func testIncomingActivityPreventsOutgoingRecovery() async throws {
        let (model, entry, _) = try fixture()
        let monitor = model.airPlay
        let display = AirPlayDisplay(id: UUID(), name: "Studio", mode: .mirror, markedAirPlay: true, active: true)
        monitor.driver.currentNetwork = { "wifi" }
        monitor.driver.present = { _ in true }
        monitor.driver.receiverIdle = { false }
        monitor.networkChanged("wifi")
        monitor.accept([display], now: .now)
        try monitor.bind(display, to: entry)
        try monitor.setRestore(true, entry: model.entries[0])
        monitor.willSleep()
        XCTAssertNil(monitor.ticket)
    }
}

extension DeviceInteractionTests {
    func testHistoryDoesNotLogRechecksOrMissingPermissionsAsDisconnects() async throws {
        let (model, entry, file) = try fixture()
        let snapshot = try XCTUnwrap(ControlSnapshot.parse("Connected Devices IDS: [0000abcd]", at: .now))
        model.applyInteractions(snapshot, sockets: [])
        try model.setControlPeer(snapshot.peers.first, for: entry.deviceID)
        model.applyInteractions(snapshot, sockets: [])
        model.applyInteractions(nil, sockets: [])
        model.applyInteractions(snapshot, sockets: [])
        model.applyInteractions(.init(peers: [], observedAt: .now), sockets: [])
        let profile = try DeviceDirectory(fileURL: file).profiles[0]
        XCTAssertEqual(profile.controlHistory?.map(\.sharing), [true, false])
        XCTAssertTrue(profile.hasHandoff)
        XCTAssertNotEqual(model.deviceStatus(for: [entry]).kind, .connected)
    }
}

extension DeviceInteractionTests {
    func testLiveControlHostMatchIsTemporaryAndNeverOverridesUnlink() async throws {
        let (model, entry, _) = try fixture()
        let live = ControlSnapshot(peers: ["peer"], observedAt: .now, confirmedLocalHost: "studio.local")
        model.applyInteractions(live, sockets: [])
        XCTAssertEqual(model.inferredControlOwner, entry.deviceID)
        XCTAssertNil(model.profiles[0].controlPeer)
        XCTAssertEqual(model.activities(for: model.profiles[0]), [.control])
        XCTAssertFalse(model.hasUnidentifiedControl)
        model.applyInteractions(.init(peers: ["peer", "other"], observedAt: .now, confirmedLocalHost: "studio.local"), sockets: [])
        XCTAssertNil(model.inferredControlOwner)
        XCTAssertTrue(model.hasUnidentifiedControl)
        model.applyInteractions(live, sockets: [])
        try model.setControlPeer(nil, for: entry.deviceID)
        XCTAssertNil(model.inferredControlOwner)
        XCTAssertFalse(model.linkedControl(model.profiles[0]))
        try model.setControlPeer("peer", for: entry.deviceID)
        XCTAssertTrue(model.linkedControl(model.profiles[0]))
        model.applyInteractions(nil, sockets: [])
        XCTAssertFalse(model.linkedControl(model.profiles[0]))
    }
}
