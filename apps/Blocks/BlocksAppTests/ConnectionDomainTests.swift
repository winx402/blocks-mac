import Foundation
import BlocksCore
import XCTest
@testable import Blocks

final class ConnectionDomainTests: XCTestCase {
    let camera = LinkDefinition(methodID: "example.camera.preview", providerID: "example.camera.viewer",
        displayName: "Preview", states: [
            .init(id: "example.camera.live", base: .active, requires: .targetSessionPresent, label: "Live"),
            .init(id: "example.camera.stopped", base: .inactive, requires: .targetAbsentFromCompleteSet, label: "Off")
        ])

    func testExtensionCannotForgeSessionOrUseStaleEvidence() {
        let context = LinkContext(binding: UUID(), revision: 1, network: 1, generation: 1)
        let now = Date()
        let fact = LinkFact(context: context, kind: .targetSessionPresent, at: now, validUntil: now.addingTimeInterval(5))
        XCTAssertTrue(camera.valid)
        let live = camera.classify("example.camera.live", fact: fact, current: context, now: now)
        XCTAssertEqual(live.base, .active)
        for code in ["example.camera.stopped", "other"] {
            XCTAssertEqual(camera.classify(code, fact: fact, current: context, now: now).base, .unknown)
        }
        var next = context
        next.network += 1
        XCTAssertEqual(camera.classify(live.detail!, fact: fact, current: next, now: now).base, .unknown)
        XCTAssertEqual(camera.classify(live.detail!, fact: fact, current: context, now: fact.validUntil).base, .unknown)
        let line = ConnectionLine(method: .provided(camera), phase: .connected, status: "Live")
        XCTAssertEqual(DeviceConnectionSnapshot(lines: [line], checks: [], observedAt: now).summary.kind, .connected)
    }

    func testPolicyAndAggregation() {
        XCTAssertEqual(SessionPresence.combined([]), .unknown)
        XCTAssertEqual(SessionPresence.combined([.inactive, .unknown]), .unknown)
        XCTAssertEqual(SessionPresence.combined([.active, .unknown]), .active)
        XCTAssertEqual(ConnectionPolicy.decide(.recover, supported: [.recover], session: .unknown), .refresh)
        XCTAssertEqual(ConnectionPolicy.decide(.connect, supported: [.connect], session: .active), .satisfied)
        XCTAssertEqual(ConnectionPolicy.decide(.disconnect, supported: [.disconnect], session: .active, conflict: true), .blocked)
        XCTAssertEqual(ConnectionPolicy.decide(.connect, supported: [.openClient], session: .inactive), .blocked)
    }
}

extension ConnectionDomainTests {
    @MainActor
    func testTwoSharesPersistIndependentlyAndStaleEditFails() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.json")
        var directory = try DeviceDirectory(fileURL: url)
        let service = DeviceObservation(kind: .airplay, name: "Test", host: "nas.local", port: 7000,
                                        model: nil, evidence: [], source: "fixture", observedAt: .now)
        let id = try directory.saveEntry(service, nickname: nil).deviceID
        try directory.setLinkOptions(.init(address: "nas.local/Photos"), method: .smb, profileID: id)
        let first = try XCTUnwrap(directory.profiles.first?.instances(.smb).first)
        try directory.changeInstance(.init(address: "nas.local/Backup"), method: .smb, owner: id, replacing: nil)
        XCTAssertThrowsError(try directory.changeInstance(.init(address: "NAS.local/Photos/"), method: .smb, owner: id, replacing: nil))
        var again = try DeviceDirectory(fileURL: url)
        XCTAssertEqual(again.profiles.first?.instances(.smb).count, 2)
        try again.changeInstance(nil, method: .smb, owner: id, replacing: first)
        XCTAssertThrowsError(try again.changeInstance(nil, method: .smb, owner: id, replacing: first))
        XCTAssertEqual(again.profiles.first?.linkOptions?["smb"]?.address, "nas.local/Backup")
        XCTAssertThrowsError(try directory.changeInstance(nil, method: .smb, owner: id, replacing: first))
    }

    func testLegacyProjectionAndUnreadableMounts() throws {
        var profile = DeviceProfile(id: UUID(), nickname: "Old", createdAt: .now,
                                    linkOptions: ["smb": .init(address: "nas.local/photos"), "ssh": .init()])
        profile.migrateLinks()
        let links = profile.configuredLinks
        profile.migrateLinks()
        XCTAssertEqual(links, profile.configuredLinks)
        XCTAssertEqual(links?.count, 1)
        let target = try XCTUnwrap(URL(string: "smb://nas.local/photos"))
        XCTAssertEqual(MountObserver(method: .smb, sources: nil).observe(target).presence, .unknown)
        XCTAssertEqual(MountObserver(method: .smb, sources: []).observe(target).presence, .inactive)
        XCTAssertEqual(MountObserver(method: .smb, sources: [], complete: false).observe(target).presence, .unknown)
        XCTAssertEqual(MountObserver(method: .smb, sources: [target], complete: false).observe(target).presence, .active)
        let sanitized = try XCTUnwrap(VolumeInventory.sanitized("//lab:secret@server.local/Photos", type: "smbfs"))
        XCTAssertEqual(sanitized.absoluteString, "smb://server.local/Photos")
        XCTAssertNil(VolumeInventory.sanitized("https://server/path?token=secret", type: "webdav"))
        let desktop = try XCTUnwrap(LinkDestination.url(method: .rdp, address: "desk.local:3389"))
        XCTAssertEqual(desktop.absoluteString, "rdp://full%20address=s:desk.local:3389")
        XCTAssertFalse(LinkDestination.matches(try XCTUnwrap(LinkDestination.url(method: .rdp, address: "other.local")), configured: desktop))
        XCTAssertEqual(MountObserver(method: .smb, sources: [target]).observe(target).presence, .active)
    }
}

extension ConnectionDomainTests {
    func testAccountRejectionIsScopedToRoute() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ssh.json")
        var directory = try DeviceDirectory(fileURL: url)
        let now = Date()
        let host = DeviceObservation(kind: .ssh, name: "Lab", host: "lab.local.", port: 22, model: nil,
            evidence: [.init(kind:"ssh.ssh-ed25519", value:"SHA256:example")], source:"manual",observedAt: now)
        let first = DeviceSSHLoginRecord(username: "a", method: .agent, privateKeyPath: nil, verifiedAt: now)
        let second = DeviceSSHLoginRecord(username: "b", method: .agent, privateKeyPath: nil, verifiedAt: now.addingTimeInterval(1))
        let service = try directory.saveEntry(host, nickname: nil, sshLogin: first)
        try directory.recordSSHLogin(second, for: service)
        let active = try XCTUnwrap(directory.entries.first)
        try directory.rejectAccount(.init(user: "a", hostID: nil, alias: nil), for: active)
        let stored = try XCTUnwrap(DeviceDirectory(fileURL: url).entries.first)
        XCTAssertEqual(stored.accounts?.map(\.invalid), [true,false])
        XCTAssertEqual(stored.validSSHLogin, second)
    }
}

extension ConnectionDomainTests {
    @MainActor
    func testCustomDeviceAndSuggestionsNeverClaimIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("custom.json")
        var db = try DeviceDirectory(fileURL: url)
        XCTAssertThrowsError(try db.addCustomDevice(name: "  ", methods: []))
        let owner = try db.addCustomDevice(name: " NAS ", methods: ["smb","ssh"])
        try db.toggleSuggestion(.ssh, for: owner)
        let old = try XCTUnwrap(DeviceDirectory(fileURL: url).profiles.first)
        XCTAssertEqual(old.ignoredSuggestions, ["ssh"])
        XCTAssertEqual(old.nickname, "NAS")
        XCTAssertEqual(old.methods(entries: []), [])
        XCTAssertEqual(Set(ConnectionSuggestions.suggested(old, entries: [])), [.smb, .ssh])
        let volume = URL(string: "smb://box.local/Photos")!
        XCTAssertEqual(ConnectionSuggestions.unclaimed([volume,volume], profiles: [old]), [volume])
        try db.changeInstance(.init(address: "box.local/Photos"), method: .smb, owner: owner, replacing: nil)
        XCTAssertTrue(ConnectionSuggestions.unclaimed([volume], profiles: db.profiles).isEmpty)
        XCTAssertEqual(db.profiles.first?.methods(entries: []), [.smb])
    }
}

extension ConnectionDomainTests {
    @MainActor
    func testExamplePackageAndRevocation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Plugins/DeviceArchive.blocksplugin")
        let checked = try BlocksNativePluginPackageValidator().validate(directory: package)
        let action = try XCTUnwrap(checked.manifest.platform?.actions.first)
        let runner = BlocksNativePluginJavaScriptRunner(networkBroker: { request in
            XCTFail("The device contribution must not initiate a network request")
            return .init(requestID: request.requestID, statusCode: 403, headers: [:], body: Data())
        })
        let result = runner.executePlatform(.init(
            manifest: checked.manifest, entrySource: checked.entrySource,
            invocation: .init(pluginID: checked.manifest.id, kind: .action, entryFunction: action.entryFunction),
            executionTimeLimitSeconds: 1))
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.result?.output["requestedRefresh"], .bool(true))
        let extensionInfo = try XCTUnwrap(LinkContribution(pluginID: checked.manifest.id, hash: checked.packageSHA256, action: action))
        let url = folder.appendingPathComponent("test.json")
        let model = DeviceManagementModel(fileURL: url)
        let owner = try model.addCustomDevice(name: "Archive", methods: [])
        model.providers = [extensionInfo]
        let method = LinkMethod.provided(extensionInfo.definition)
        try model.changeInstance(.init(address:"server.local/photos"), method: method, owner: owner, replacing: nil)
        let profile = try XCTUnwrap(model.profiles.first)
        XCTAssertEqual(profile.methods(entries: []), [method])
        model.applyMounts([URL(string: "smb://server.local/photos")!])
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .connected)
        XCTAssertEqual(model.connectionLines(for: profile).first?.status, "归档盘已挂载")
        XCTAssertEqual(model.deviceStatus(for: [], profileID: owner).kind, .connected)
        model.applyMounts([])
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .disconnected)
        model.applyMounts([URL(string: "smb://server.local/photos")!])
        model.providers = [try XCTUnwrap(LinkContribution(pluginID: checked.manifest.id, hash: "changed", action: action))]
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .unconfirmed)
        model.providers = []
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .unconfirmed)
        XCTAssertEqual(model.deviceStatus(for: [], profileID: owner).kind, .unknown)
        XCTAssertEqual(try DeviceDirectory(fileURL: url).profiles.first?.instances(method), profile.instances(method))
    }

    func testProbeCadence() {
        let list = ProbeCadence(scope: .directory)
        let detail = ProbeCadence(scope: .profile(UUID()))
        XCTAssertEqual(detail.interval, .seconds(30))
        XCTAssertFalse(list.due(round: 3, failures: 2))
        XCTAssertTrue(list.due(round: 5, failures: 6))
        XCTAssertTrue(detail.due(round: 10, failures: 6))
        XCTAssertTrue(detail.due(round: 0, failures: 6))
    }
}

private struct FakeClient: ConnectionExecutor {
    let method: LinkMethod
    var actions: Set<LinkAction> { [.openClient] }
    var perform: @MainActor @Sendable () async -> Bool

    @MainActor func open(address: String) async -> Bool { await perform() }
}

extension ConnectionDomainTests {
    @MainActor
    func testClientLaunchCannotEstablishSessionOrOutliveTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = DeviceManagementModel(fileURL: root.appendingPathComponent("db.json"))
        let owner = try model.addCustomDevice(name: "Desk", methods: ["rdp"])
        try model.changeInstance(.init(address: "desk.local"), method: .rdp, owner: owner, replacing: nil)
        let profile = try XCTUnwrap(model.profiles.first)
        let target = try XCTUnwrap(profile.instances(.rdp).first)
        let success = FakeClient(method: .rdp) { true }
        let receipt = await model.requestOpen(target, owner: owner, using: success)
        XCTAssertEqual(receipt, .requested)
        XCTAssertEqual(model.connectionLines(for: profile).first?.phase, .unconfirmed)
        XCTAssertEqual(model.deviceStatus(for: [], profileID: owner).kind, .unknown)
        let changed = FakeClient(method: .rdp) {
            let duplicate = await model.requestOpen(target, owner: owner, using: success)
            XCTAssertEqual(duplicate, .changed)
            model.invalidateEnvironment()
            return true
        }
        let result = await model.requestOpen(target, owner: owner, using: changed)
        XCTAssertEqual(result, .changed)
        XCTAssertTrue(model.opening.isEmpty)
        try model.changeInstance(nil, method: .rdp, owner: owner, replacing: target)
        let stale = await model.requestOpen(target, owner: owner, using: success)
        XCTAssertEqual(stale, .changed)
    }

    func testOccupancyAndModeExclusion() {
        let occupied = LinkOccupancy(airPlay: true, sidecar: false, phone: false)
        XCTAssertTrue(occupied.blocks(.phone))
        XCTAssertFalse(occupied.blocks(.smb))
        let pad = AirPlayDisplay(id: UUID(), name: "Pad", mode: .extended, markedAirPlay: false, active: true, markedSidecar: true)
        let target = DeviceServiceEntry(id: UUID(), deviceID: UUID(),
            observation: .init(kind: .airplay, name: "Pad", host: "pad.local", port: 7000, model: nil,
                               evidence: [], source: "fixture", observedAt: .now))
        XCTAssertNil(AirPlayDisplay.candidate(for: target, among: [target], displays: [pad]))
    }
}

extension ConnectionDomainTests {
    func testAdvertisedServiceIsOnlyAValidatedSuggestion() {
        let mounted = URL(string: "smb://nas.local/Backup")!
        XCTAssertTrue(LinkDestination.matches(mounted, configured: URL(string: "smb://NAS.local.:445/Backup/")!))
        XCTAssertFalse(LinkDestination.matches(mounted, configured: URL(string: "smb://NAS.local:1445/Backup")!))
        XCTAssertEqual(LinkMethod.smb.advertisedAddress("NAS.local.", port: 445), "nas.local:445/")
        XCTAssertEqual(LinkMethod.vnc.advertisedAddress("studio.local.", port: 5901), "studio.local:5901")
        XCTAssertEqual(LinkMethod.sftp.bonjourType, "_sftp-ssh._tcp")
        XCTAssertEqual(LinkMethod.webdav.bonjourType, "_webdavs._tcp")
        XCTAssertNil(LinkMethod.smb.advertisedAddress("user@host", port: 445))
        XCTAssertNil(LinkMethod.rdp.advertisedAddress("desk.local", port: 3389))
        XCTAssertNil(LinkMethod.sftp.advertisedAddress("host.local", port: 0))
    }
}
