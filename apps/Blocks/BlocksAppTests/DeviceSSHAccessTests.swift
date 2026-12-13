import BlocksCore
import CryptoKit
import XCTest
@testable import Blocks

@MainActor
final class DeviceSSHAccessTests: XCTestCase {
    private func fixture() throws -> (StorageEnvironment, DeviceDirectory) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return (StorageEnvironment(rootDirectory: dir), try DeviceDirectory(fileURL: dir.appendingPathComponent("devices.json")))
    }

    private func service(_ name: String) -> DeviceObservation {
        DeviceObservation(kind: .ssh, name: name, host: name + ".local", port: 22, model: nil,
                          evidence: [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + String(repeating: name, count: 43))],
                          source: "manual", observedAt: Date(timeIntervalSince1970: 1))
    }

    func testVerifiedAccessAndNoSecretMaterialInList() async throws {
        var (storage, directory) = try fixture()
        let entry = try directory.saveEntry(service("a"), nickname: "Studio")
        XCTAssertThrowsError(try DeviceSSHAccess(environment: storage).resolve("studio"))
        let login = DeviceSSHLoginRecord(username: "tester", method: .privateKey,
                                         privateKeyPath: "/private/example", verifiedAt: .now)
        try directory.recordSSHLogin(login, for: entry)
        let access = try DeviceSSHAccess(environment: storage)
        let selected = try access.resolve("Studio")
        XCTAssertEqual(selected.entry, entry.id)
        XCTAssertEqual(try access.resolve(entry.deviceID.uuidString).login.username, "tester")
        XCTAssertThrowsError(try access.resolve("Studio", account: "another"))
        let list = access.list(sessions: [])
        XCTAssertEqual(list.first?.ssh.first?.activeSessions, 0)
        XCTAssertTrue(list.first?.ssh.first?.canConnect == true)
        let output = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        XCTAssertFalse(output.contains("private"))
        XCTAssertFalse(output.contains("SHA256"))
        try directory.invalidateSSHLogin(for: directory.entries[0])
        XCTAssertThrowsError(try DeviceSSHAccess(environment: storage).resolve(entry.id.uuidString))
    }

    func testDuplicateNameRequiresExplicitIDAndPinMustMatch() async throws {
        var (storage, directory) = try fixture()
        let login = DeviceSSHLoginRecord(username: "user", method: .automatic, privateKeyPath: nil, verifiedAt: .now)
        let first = try directory.saveEntry(service("a"), nickname: "Office", sshLogin: login)
        _ = try directory.saveEntry(service("b"), nickname: "Office", sshLogin: login)
        let access = try DeviceSSHAccess(environment: storage)
        XCTAssertThrowsError(try access.resolve("Office"))
        XCTAssertEqual(try access.resolve(first.id.uuidString).device, first.deviceID)
        let data = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [1,2,3])
        let key = data.base64EncodedString()
        let pin = "ssh-ed25519:SHA256:" + Data(SHA256.hash(data: data)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertNotNil(DeviceSSHAccess.knownHost(algorithm: "ssh-ed25519", key: key, pins: [pin]))
        XCTAssertNil(DeviceSSHAccess.knownHost(algorithm: "ssh-ed25519", key: key, pins: [pin + "x"]))
        XCTAssertNil(DeviceSSHAccess.knownHost(algorithm: "ssh-rsa", key: key, pins: [pin]))
    }

    func testTerminalCommandDoesNotIncludeDeviceInput() async {
        let id = UUID()
        let command = DeviceTerminal.command(tool: URL(fileURLWithPath: "/tmp/Blocks' Dev/blocks"), entry: id)
        XCTAssertEqual(command, "'/tmp/Blocks'\\'' Dev/blocks' device ssh \(id.uuidString)")
    }
}

extension DeviceSSHAccessTests {
    func testPendingIdentityChangeBlocksBothDefaultAndExplicitRoute() async throws {
        var (storage, directory) = try fixture()
        let original = service("c")
        let login = DeviceSSHLoginRecord(username: "alice", method: .automatic, privateKeyPath: nil, verifiedAt: .now,
                                         alias: "office", usesProxy: true)
        let entry = try directory.saveEntry(original, nickname: "Office", sshLogin: login)
        let route = try DeviceSSHAccess(environment: storage).resolve("Office", account: "alice")
        XCTAssertEqual(route.login.alias, "office")
        let changed = DeviceObservation(kind: .ssh, name: original.name, host: original.host, port: original.port,
                                        model: nil, evidence: service("d").evidence, source: "manual", observedAt: .now)
        _ = try directory.recordSSHIdentityCheck(changed, for: entry.id)
        let access = try DeviceSSHAccess(environment: storage)
        XCTAssertEqual(access.list(sessions: []).first?.ssh.first?.needsIdentityReview, true)
        XCTAssertThrowsError(try access.resolve("Office"))
        XCTAssertThrowsError(try access.resolve(entry.id.uuidString, account: "alice"))
    }
}
