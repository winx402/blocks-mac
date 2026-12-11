import Foundation
import Network
import XCTest
@testable import Blocks

final class DeviceDiscoveryTests: XCTestCase {
    func testSilentBonjourDeadlineDoesNotDeclareLocalNetworkDevicesAbsent() {
        let result = DeviceDiscovery.browseResult(observations: [], issues: [], completedKinds: [.airplay, .ssh])
        XCTAssertFalse(result.isComplete)
        XCTAssertTrue(result.completedKinds.isEmpty)
        XCTAssertEqual(result.issues.count, 1)
        let denied = DeviceDiscovery.browseResult(observations: [], issues: ["permission denied"], completedKinds: [])
        XCTAssertEqual(denied.issues, ["permission denied"])
    }

    func testSSHAcceptsHostNamesAndIPLiterals() throws {
        XCTAssertEqual(try DeviceDiscovery.sshHost(" server.local. "), "server.local.")
        XCTAssertEqual(try DeviceDiscovery.sshHost("localhost"), "localhost")
        XCTAssertEqual(try DeviceDiscovery.sshHost("127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(try DeviceDiscovery.sshHost("[fe80::1%en0]"), "fe80::1%en0")
        XCTAssertEqual(try DeviceDiscovery.sshHost("münchen.example"), "xn--mnchen-3ya.example")
    }

    func testSSHRejectsAnythingOtherThanOneAddress() {
        for input in [
            "", "-f", "10.0.0.0/24", "::1/128", "a.local,b.local", "a.local b.local",
            "ssh://server", "user@server", "server:2222", "127.0.0.1\n127.0.0.2",
            "server%2F24", "::1\0ignored", "[127.0.0.1]", "server..local", "münchen.example/24",
            "a\u{200E}.local"
        ] {
            XCTAssertThrowsError(try DeviceDiscovery.sshHost(input), input) { error in
                XCTAssertEqual(error as? DeviceSSHProbeError, .invalidHost)
            }
        }
    }

    func testSSHUsesTheOpenSSHSHA256FingerprintAndDeduplicatesOutput() {
        let publicKey = "AAAAC3NzaC1lZDI1NTE5AAAAIEjPpENM1mnauefcqOYySZRBHcj/0YqudO8tT5nRgrJ6"
        let output = """
        # 127.0.0.1:2222 SSH-2.0
        [127.0.0.1]:2222 ssh-ed25519 \(publicKey)
        [127.0.0.1]:2222 ssh-ed25519 \(publicKey)
        [127.0.0.1]:2222 ssh-rsa \(publicKey)
        [127.0.0.1]:2222 ssh-ed25519 invalid
        """
        XCTAssertEqual(DeviceDiscovery.sshFingerprints(output), [
            DeviceIdentityEvidence(
                kind: "ssh.ssh-ed25519",
                value: "SHA256:e6Lg5huBBlPpjQ7/kKp7yBEAyuPhlu5gdpA4+ROJ56w"
            )
        ])
    }

    func testSSHRejectsOutOfRangePortsBeforeConnecting() async {
        for port in [0, -1, 65536] {
            do {
                _ = try await DeviceDiscovery().probeSSH(host: "127.0.0.1", port: port)
                XCTFail("Unexpected result for invalid port \(port)")
            } catch {
                XCTAssertEqual(error as? DeviceSSHProbeError, .invalidPort)
            }
        }
    }

    func testSSHDialsIPv4OnlyHostByNameOnNonDefaultPortAndTimesOut() async throws {
        let server = try StalledSSHListener()
        defer { server.cancel() }
        await fulfillment(of: [server.ready], timeout: 2)
        let port = try XCTUnwrap(server.port)
        XCTAssertNotEqual(port, 22)

        let started = ContinuousClock.now
        do {
            _ = try await DeviceDiscovery(sshTimeout: 1.5).probeSSH(host: "localhost", port: port)
            XCTFail("The listener does not send a host key")
        } catch {
            XCTAssertEqual(error as? DeviceSSHProbeError, .timeout)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2.5))
        await fulfillment(of: [server.connected], timeout: 1)
    }

    func testCancellingSSHAfterConnectingReturnsCancellation() async throws {
        let server = try StalledSSHListener()
        defer { server.cancel() }
        await fulfillment(of: [server.ready], timeout: 2)
        let port = try XCTUnwrap(server.port)
        let probe = Task {
            try await DeviceDiscovery(sshTimeout: 5).probeSSH(host: "127.0.0.1", port: port)
        }
        await fulfillment(of: [server.connected], timeout: 2)
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = ContinuousClock.now
        probe.cancel()

        do {
            _ = try await probe.value
            XCTFail("Cancelled probe unexpectedly succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1))
    }

    func testCancellationStopsBothBonjourBrowsers() async {
        let scan = Task { try await DeviceDiscovery(browseDuration: 4).scan() }
        scan.cancel()
        do {
            _ = try await scan.value
            XCTFail("Cancelled discovery unexpectedly returned results")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}

private final class StalledSSHListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blocks.devices.ssh-listener-test")
    private let listener: NWListener
    private var connections: [NWConnection] = []

    let ready = XCTestExpectation(description: "IPv4 loopback listener is ready")
    let connected = XCTestExpectation(description: "SSH key scanner opened a connection")
    var port: Int? { listener.port.map { Int($0.rawValue) } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.ready.fulfill() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            let first = self.connections.count == 1
            // Produce an SSH diagnostic before stalling. The probe must still be able to
            // deliver its deadline or cancellation while that short diagnostic is buffered.
            connection.send(content: Data("SSH-2.0-OpenSSH_9.9\r\n".utf8), completion: .contentProcessed { error in
                if error == nil && first { self.connected.fulfill() }
            })
        }
        listener.start(queue: queue)
    }

    func cancel() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}
