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

    func testSSHClassifiesCompleteLocalOpenSSHAuthenticationRefusals() {
        for (address, diagnostic) in [
            ("192.0.2.1", "operator@192.0.2.1: Permission denied (publickey,password).\r\n"),
            ("fe80::1%en0", "operator@fe80::1%en0: Permission denied (publickey-hostbound-v00@openssh.com).\n")
        ] {
            XCTAssertEqual(DeviceSSHLoginError.processFailure(
                status: 255, diagnostic: Data(diagnostic.utf8), address: address
            ), .authenticationFailed)
        }
    }

    func testSSHRetainsGenericFailureForOtherExitsAndDiagnostics() {
        let address = "192.0.2.1"
        let refusal = "operator@\(address): Permission denied (publickey)."
        for diagnostic in [
            "", "ssh: connect to host \(address) port 22: Connection refused\r\n",
            "Permission denied, please try again.\r\n", "sh: true: Permission denied\n",
            "operator@192.0.2.2: Permission denied (publickey).\r\n", refusal,
            "Received disconnect from \(address) port 22: 2: server message\r\n\(refusal)\r\n"
        ] {
            XCTAssertEqual(DeviceSSHLoginError.processFailure(
                status: 255, diagnostic: Data(diagnostic.utf8), address: address
            ), .failed)
        }
        XCTAssertEqual(DeviceSSHLoginError.processFailure(status: 255, diagnostic: nil, address: address), .failed)
        for status: Int32? in [1, 126, nil] {
            XCTAssertEqual(DeviceSSHLoginError.processFailure(
                status: status, diagnostic: Data("\(refusal)\r\n".utf8), address: address
            ), .failed)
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

extension DeviceDiscoveryTests {
    func testSSHConfigResolvesAliasesPatternsAndExplicitOverrides() throws {
        try withSSHConfigDirectory { directory in
            try writeSSHConfig("""
            Host studio lab
              HostName = %h.local
              User operator
              Port 2222
              IdentityFile "~/.ssh/my studio #1"
              IdentityFile "work keys/%n-%r-%p"
              IdentitiesOnly yes
              IdentityAgent ${STUDIO_AGENT}
              UseKeychain yes
            Host lab? !lab9
              User lab-user
            Host !studio *
              User fallback
              Port 2200
              IdentityFile defaults/key
            """, at: directory.appendingPathComponent("config"))
            let config = try DeviceSSHConfig(directory: directory)

            XCTAssertEqual(config.aliases, ["studio", "lab"])
            XCTAssertEqual(try config.resolve(" field@studio ", port: 9922, username: "owner"), DeviceSSHResolvedConfig(
                alias: "studio",
                host: "studio.local",
                port: 9922,
                username: "owner",
                identityFiles: [directory.appendingPathComponent("my studio #1").path,
                                directory.appendingPathComponent("work keys/studio-owner-9922").path],
                identitiesOnly: true,
                identityAgent: "${STUDIO_AGENT}",
                useKeychain: true
            ))
            XCTAssertEqual(try config.resolve("field@studio").username, "field")
            XCTAssertEqual(try config.resolve("studio").port, 2222)
            XCTAssertEqual(try config.resolve("lab1").username, "lab-user")
            XCTAssertEqual(try config.resolve("lab9").username, "fallback")
            XCTAssertEqual(try config.resolve("lab").identityFiles.count, 3)
            XCTAssertThrowsError(try config.resolve("bad@user@studio"))
            XCTAssertThrowsError(try config.resolve("studio", port: 65536))
            XCTAssertThrowsError(try config.resolve("studio", username: "-invalid"))
        }
    }

    func testSSHConfigIncludesAbsoluteAndRelativePathsInLexicalOrder() throws {
        try withSSHConfigDirectory { directory in
            let outside = directory.deletingLastPathComponent().appendingPathComponent("external config")
            let includes = directory.appendingPathComponent("conf.d")
            try FileManager.default.createDirectory(at: includes, withIntermediateDirectories: false)
            try writeSSHConfig("""
            Include conf.d/[0-9]*.conf "\(outside.path)"
            Host included
              HostName box.local
              IdentityFile ../shared/key
            Host conditional
              Include nested/config
              Port 2222
            """, at: directory.appendingPathComponent("config"))
            try writeSSHConfig("User first\nIdentityFile none\n", at: includes.appendingPathComponent("10.conf"))
            try writeSSHConfig("User second\nIdentityFile ~/.ssh/from-second\n", at: includes.appendingPathComponent("20.conf"))
            try writeSSHConfig("Include \"~/with spaces\"\n", at: outside)
            try writeSSHConfig("Host from-outside\n  HostName outside.local\n", at: directory.deletingLastPathComponent().appendingPathComponent("with spaces"))
            let nested = directory.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try writeSSHConfig("IdentityFile conditional/key\nHost unreachable\n  User invalid\n", at: nested.appendingPathComponent("config"))

            let config = try DeviceSSHConfig(directory: directory)
            XCTAssertEqual(config.aliases, ["from-outside", "included", "conditional"])
            XCTAssertEqual(config.hosts.map(\.alias), config.aliases)
            XCTAssertEqual(config.hosts.first?.host, "outside.local")
            let included = try config.resolve("included")
            XCTAssertEqual(included.username, "first")
            XCTAssertEqual(included.identityFiles, [
                "none",
                directory.appendingPathComponent("from-second").path,
                directory.path + "/../shared/key"
            ])
            XCTAssertEqual(try config.resolve("from-outside").host, "outside.local")
            XCTAssertEqual(try config.resolve("conditional").port, 2222)
            XCTAssertEqual(try config.resolve("conditional").identityFiles.last, directory.appendingPathComponent("conditional/key").path)
            XCTAssertEqual(try config.resolve("unreachable").identityFiles.count, 2)
        }
    }

    func testSSHConfigMatchesCredentialsWithoutRedirectingKnownAddress() throws {
        try withSSHConfigDirectory { directory in
            try writeSSHConfig("""
            Host storage backup
              HostName disk.local
              Port 2222
              User ops
            Host disk.local
              HostName another.local
              User wrong-device
            Host different-port
              HostName disk.local
              Port 22
            Host ipv6
              HostName fe80:0:0:0:0:0:0:1%%en0
            Host *.work
              User operator
            """, at: directory.appendingPathComponent("config"))
            let config = try DeviceSSHConfig(directory: directory)
            let matches = try config.matching(host: "DISK.local.", port: 2222)
            XCTAssertEqual(matches.compactMap(\.alias), ["storage", "backup"])
            XCTAssertEqual(matches.map(\.host), ["DISK.local.", "DISK.local."])
            XCTAssertEqual(matches.map(\.port), [2222, 2222])
            XCTAssertEqual(matches.map(\.username), ["ops", "ops"])
            XCTAssertEqual(try config.matching(host: "disk.local", port: 22).compactMap(\.alias), ["different-port"])
            XCTAssertTrue(try config.matching(host: "disk.local", port: 3333).isEmpty)
            XCTAssertEqual(try config.matching(host: "fe80::1%en0", port: 22).first?.host, "fe80::1%en0")
            XCTAssertTrue(try config.matching(host: "fe80::1%en1", port: 22).isEmpty)
            XCTAssertEqual(try config.matching(host: "laptop.work", port: 2200).first?.username, "operator")
        }
    }

    func testSSHConfigCatalogSearchPrioritizesAliasPrefixesAndSearchesAddresses() throws {
        try withSSHConfigDirectory { directory in
            try writeSSHConfig("""
            Host a-stage
              HostName workstation.local
            Host stage-team
              HostName other.local
              User operator
              Port 2222
            Host b-production
              HostName stage.local
            Host *.stage !excluded
              User unused
            """, at: directory.appendingPathComponent("config"))
            let config = try DeviceSSHConfig(directory: directory)

            XCTAssertEqual(config.hosts.map(\.alias), ["a-stage", "stage-team", "b-production"])
            XCTAssertEqual(DeviceSSHHost.filtered(config.hosts, query: " STAGE ").map(\.alias),
                           ["stage-team", "b-production", "a-stage"])
            XCTAssertEqual(DeviceSSHHost.filtered(config.hosts, query: "station").map(\.alias), ["a-stage"])
            XCTAssertEqual(DeviceSSHHost.filtered(config.hosts, query: "").map(\.alias),
                           ["a-stage", "b-production", "stage-team"])
            XCTAssertTrue(DeviceSSHHost.filtered(config.hosts, query: "missing").isEmpty)
            let team = try XCTUnwrap(config.hosts.first { $0.alias == "stage-team" })
            XCTAssertEqual(team.username, "operator")
            XCTAssertEqual(team.port, 2222)
        }
    }

    @MainActor
    func testSSHHostPickerPrioritizesSimilarNamesWithoutSelectingOrChangingTheOriginalHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSSHConfig("""
        Host bastion
          HostName gateway.local
        Host home-example
          HostName 192.0.2.101
          ProxyJump bastion
        Host *
          ProxyCommand false
        """, at: root.appendingPathComponent("config"))
        let interaction = DeviceSSHInteraction(directory: root, usesSandbox: false)
        await interaction.load()
        let saved = DeviceObservation(kind: .ssh, name: "home", host: "home.local.", port: 22, model: nil,
                                      evidence: [], source: "manual", observedAt: .now)
        let choices = DeviceSSHHost.filtered(interaction.hosts, query: "", currentHost: saved.host)
        XCTAssertEqual(choices.map(\.alias), ["home-example", "bastion"])
        let direct = try interaction.loginTarget(for: saved, selection: nil)
        XCTAssertEqual(direct.host, saved.host)
        XCTAssertFalse(direct.usesConfiguredRoute)
        let selected = try interaction.loginTarget(for: saved, selection: choices.first)
        XCTAssertEqual(selected.host, "192.0.2.101")
        XCTAssertTrue(selected.usesProxy)
        XCTAssertTrue(selected.usesConfiguredRoute)
        XCTAssertEqual(try interaction.manualTarget("user@home-example", selected: nil, port: nil).username, "user")
    }

    func testSSHConfigBlocksProxyRoutesAndNeverExecutesConfigurationCommands() throws {
        try withSSHConfigDirectory { directory in
            let marker = directory.appendingPathComponent("command-ran")
            let configFile = directory.appendingPathComponent("config")
            try writeSSHConfig("""
            Match exec "touch \(marker.path)" originalhost conditional
              ProxyJump bastion
            Match originalhost local
              IdentityAgent none
              LocalCommand touch \(marker.path)
              PermitLocalCommand yes
              RemoteForward 8000 localhost:8000
            Host jump
              HostName remote.local
              ProxyJump gateway
            Host proxy
              ProxyCommand touch \(marker.path)
            Host direct
              ProxyCommand none
            Host *
              User fallback
            """, at: configFile)
            let config = try DeviceSSHConfig(directory: directory)
            XCTAssertEqual(config.hosts.filter(\.usesProxy).map(\.alias), ["jump", "proxy"])
            XCTAssertEqual(try config.resolve("local").identityAgent, "none")
            XCTAssertEqual(try config.resolve("direct").username, "fallback")
            for host in ["jump", "proxy", "conditional"] {
                XCTAssertThrowsError(try config.resolve(host)) { error in
                    XCTAssertEqual(error as? DeviceSSHConfigError, .unsupportedRoute)
                }
            }
            XCTAssertThrowsError(try config.matching(host: "remote.local", port: 22)) { error in
                XCTAssertEqual(error as? DeviceSSHConfigError, .unsupportedRoute)
            }
            let selected = try config.resolveSelected("jump", port: 2200, username: "ops")
            XCTAssertEqual(selected.alias, "jump")
            XCTAssertEqual(selected.host, "remote.local")
            XCTAssertEqual(selected.port, 2200)
            XCTAssertEqual(selected.username, "ops")
            XCTAssertEqual(selected.configFile, configFile.standardizedFileURL)
            XCTAssertTrue(selected.usesConfiguredRoute)
            XCTAssertTrue(selected.usesProxy)
            XCTAssertTrue(try config.resolveSelected("proxy").usesConfiguredRoute)
            XCTAssertTrue(try config.resolveSelected("direct").usesConfiguredRoute)
            XCTAssertFalse(try config.resolveSelected("direct").usesProxy)
            XCTAssertThrowsError(try config.resolveSelected("conditional"))
            XCTAssertThrowsError(try config.resolveSelected("user@jump"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testSSHConfigDirectSelectionKeepsEndpointAndBorrowsOnlyUsableCredentials() throws {
        try withSSHConfigDirectory { directory in
            try writeSSHConfig("""
            Host via-jump
              HostName disk.local
              Port 2222
              User proxy-user
              ProxyJump bastion
            Host storage
              HostName disk.local
              Port 2222
              User direct-user
              IdentityFile work/%r-%p
            Host disk.local
              HostName another.local
              User wrong-device
              IdentityFile other-device
            Host proxied.local
              ProxyCommand false
              User proxy-user
            """, at: directory.appendingPathComponent("config"))
            let config = try DeviceSSHConfig(directory: directory)

            let direct = try config.direct(host: "DISK.local.", port: 2222, username: "ops")
            XCTAssertEqual(direct.host, "DISK.local.")
            XCTAssertEqual(direct.port, 2222)
            XCTAssertEqual(direct.username, "ops")
            XCTAssertEqual(direct.identityFiles, [directory.appendingPathComponent("work/ops-2222").path])
            XCTAssertFalse(direct.usesConfiguredRoute)
            XCTAssertFalse(direct.usesProxy)
            XCTAssertNil(direct.configFile)
            XCTAssertEqual(try config.direct(host: "disk.local", port: 2222).username, "direct-user")

            let otherPort = try config.direct(host: "disk.local", port: 22)
            XCTAssertEqual(otherPort.host, "disk.local")
            XCTAssertNil(otherPort.username)
            XCTAssertTrue(otherPort.identityFiles.isEmpty)
            let proxyBypass = try config.direct(host: "proxied.local", port: 22, username: "ops")
            XCTAssertFalse(proxyBypass.usesConfiguredRoute)
            XCTAssertNil(proxyBypass.configFile)
            XCTAssertEqual(proxyBypass.username, "ops")
            XCTAssertThrowsError(try config.direct(host: "user@disk.local", port: 22))
            XCTAssertThrowsError(try config.direct(host: "disk.local", port: 0))
        }
    }

    func testSSHConfigCatalogAddsOnlyPlainKnownHostsAndDeduplicatesByEndpoint() throws {
        try withSSHConfigDirectory { directory in
            try writeSSHConfig("""
            Host desktop backup
              HostName server.local
              Port 2222
            """, at: directory.appendingPathComponent("config"))
            try writeSSHConfig("""
            SERVER.local.,[server.local]:22 ssh-ed25519 key
            [server.local]:2222,[desktop]:2222 ssh-ed25519 key
            plain.local,[plain.local]:2200 ssh-ed25519 key
            [fe80:0:0:0:0:0:0:1%en0]:2222,[fe80::1%en0]:2222,fe80::1%en0 ssh-ed25519 key
            @cert-authority ca.local,*.ca.local ssh-ed25519 key
            @revoked revoked.local ssh-ed25519 key
            |1|abcd|abcd ssh-ed25519 key
            *.wildcard.local,!ignored.local,[bad.local]:0,[bad.local]:65536,invalid.local:22 ssh-ed25519 key
            # a comment
            missing-key.local
            """, at: directory.appendingPathComponent("known_hosts"))
            let config = try DeviceSSHConfig(directory: directory)

            XCTAssertEqual(config.hosts.filter { !$0.isKnownHost }.map(\.alias), ["desktop", "backup"])
            let known = config.hosts.filter(\.isKnownHost)
            XCTAssertEqual(known.map(\.host), ["SERVER.local.", "plain.local", "plain.local",
                                               "fe80:0:0:0:0:0:0:1%en0", "fe80::1%en0", "ca.local"])
            XCTAssertEqual(known.map(\.port), [22, 22, 2200, 2222, 22, 22])
            XCTAssertEqual(Set(config.hosts.map(\.id)).count, config.hosts.count)
            XCTAssertTrue(known.allSatisfy { $0.username == nil && !$0.usesProxy })
        }
    }

    func testSSHConfigKnownHostRouteRequiresExplicitCatalogSelectionAndKeepsItsAddress() throws {
        try withSSHConfigDirectory { directory in
            let configFile = directory.appendingPathComponent("config")
            try writeSSHConfig("""
            Host *.work
              User operator
              ProxyJump gateway
            Host *.redirect
              HostName different.local
              ProxyCommand false
            """, at: configFile)
            try writeSSHConfig("""
            [host.work]:2222,host.redirect ssh-ed25519 key
            """, at: directory.appendingPathComponent("known_hosts"))
            let config = try DeviceSSHConfig(directory: directory)
            let known = try XCTUnwrap(config.hosts.first)
            XCTAssertTrue(known.isKnownHost)
            XCTAssertTrue(known.usesProxy)
            XCTAssertThrowsError(try config.resolveSelected("host.work"))
            XCTAssertThrowsError(try config.resolve("host.work"))
            XCTAssertThrowsError(try config.matching(host: "host.work", port: 2222))
            XCTAssertFalse(try config.direct(host: "host.work", port: 2222).usesConfiguredRoute)

            let route = try config.resolveSelected(known)
            XCTAssertTrue(route.usesConfiguredRoute)
            XCTAssertTrue(route.usesProxy)
            XCTAssertEqual(route.configFile, configFile.standardizedFileURL)
            XCTAssertEqual(route.alias, "host.work")
            XCTAssertEqual(route.host, "host.work")
            XCTAssertEqual(route.port, 2222)
            XCTAssertEqual(route.username, "operator")
            XCTAssertEqual(try config.resolveSelected(known, port: 2244).port, 2244)

            let redirect = try XCTUnwrap(config.hosts.last)
            XCTAssertFalse(redirect.usesProxy)
            XCTAssertThrowsError(try config.resolveSelected(redirect))
            let unknown = DeviceSSHHost(alias: "invented.work", host: "invented.work", port: 22,
                                        username: nil, usesProxy: true, isKnownHost: true)
            XCTAssertThrowsError(try config.resolveSelected(unknown))
        }
    }

    func testSSHConfigHandlesMissingEmptyAndUnreadableFiles() throws {
        try withSSHConfigDirectory { directory in
            let empty = try DeviceSSHConfig(directory: directory)
            XCTAssertTrue(empty.aliases.isEmpty)
            XCTAssertTrue(try empty.matching(host: "server.local", port: 22).isEmpty)
            XCTAssertEqual(try empty.resolve("server.local"), try DeviceSSHConfig.empty.resolve("server.local"))

            let config = directory.appendingPathComponent("config")
            try writeSSHConfig("", at: config)
            XCTAssertTrue(try DeviceSSHConfig(directory: directory).aliases.isEmpty)

            let included = directory.appendingPathComponent("included")
            try FileManager.default.createDirectory(at: included, withIntermediateDirectories: false)
            try writeSSHConfig("""
            Host partial
              Include included working.conf
            Host survivor
              HostName survivor.local
            """, at: config)
            try writeSSHConfig("User operator\n", at: directory.appendingPathComponent("working.conf"))
            let partial = try DeviceSSHConfig(directory: directory)
            guard case .readFailed(let url)? = partial.includeError else {
                return XCTFail("Expected the included file to be unreadable")
            }
            XCTAssertEqual(url.path, included.path)
            XCTAssertEqual(partial.hosts.map(\.alias), ["partial", "survivor"])
            XCTAssertEqual(partial.hosts.first?.username, "operator")
            XCTAssertThrowsError(try partial.resolve("partial")) { error in
                XCTAssertEqual(error as? DeviceSSHConfigError, partial.includeError)
            }
            XCTAssertThrowsError(try partial.matching(host: "partial", port: 22))
            XCTAssertThrowsError(try partial.resolveSelected("survivor"))
            XCTAssertNil(try partial.direct(host: "partial", port: 22).username)
            XCTAssertEqual(try partial.resolve("survivor").host, "survivor.local")

            try writeSSHConfig("Include config working.conf\nHost survivor\n", at: config)
            try writeSSHConfig("Host other-alias\n", at: directory.appendingPathComponent("working.conf"))
            let cyclic = try DeviceSSHConfig(directory: directory)
            XCTAssertEqual(cyclic.includeError, .invalid)
            XCTAssertEqual(cyclic.hosts.map(\.alias), ["other-alias", "survivor"])

            try FileManager.default.removeItem(at: config)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
            XCTAssertThrowsError(try DeviceSSHConfig(directory: directory)) { error in
                guard case .readFailed(let url)? = error as? DeviceSSHConfigError else {
                    return XCTFail("Expected the main configuration to be unreadable")
                }
                XCTAssertEqual(url.path, config.path)
            }
        }
    }

    @MainActor
    func testFirstSSHVerificationCanUseDirectLoginWithoutFileAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent(".ssh", isDirectory: true)
        let suite = "app.blocks.tests.ssh." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let main = folder.appendingPathComponent("config")
        let included = root.appendingPathComponent("other.conf")
        try writeSSHConfig("Include \"\(included.path)\"\nHost readable\n", at: main)
        try writeSSHConfig("Host studio\n  HostName studio.local\n  User test\n", at: included)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: main.path)

        let first = DeviceSSHInteraction(directory: folder, defaults: defaults, usesSandbox: true)
        await first.load()
        XCTAssertNil(first.accessError)
        XCTAssertTrue(first.loaded)
        XCTAssertTrue(first.needsSSHFolder)
        XCTAssertTrue(first.canGrantAccess)
        let direct = DeviceSSHInteraction(directory: folder, defaults: defaults, usesSandbox: false)
        await direct.load()
        XCTAssertFalse(direct.canGrantAccess)
        XCTAssertTrue(direct.loaded)
        XCTAssertNil(direct.accessError)
        XCTAssertEqual(try direct.resolve("operator@home.local.", port: 22).username, "operator")
        XCTAssertTrue(first.acceptsSelection(folder))
        XCTAssertFalse(first.acceptsSelection(root))
        XCTAssertFalse(first.acceptsSelection(included))
        let target = try first.resolve("operator@home.local.", port: 22)
        XCTAssertEqual(target.username, "operator")
        XCTAssertEqual(target.port, 22)
        XCTAssertEqual(target.host, "home.local.")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: main.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: included.path)
        let second = DeviceSSHInteraction(directory: folder, defaults: defaults)
        await second.load()
        XCTAssertNil(second.accessError)
        XCTAssertEqual(second.requestedURL?.path, included.path)
        XCTAssertFalse(second.needsSSHFolder)
        XCTAssertEqual(second.config.hosts.map(\.alias), ["readable"])
        XCTAssertTrue(second.acceptsSelection(included))
        XCTAssertFalse(second.acceptsSelection(root))
        XCTAssertNoThrow(try second.resolve("home.local", port: 22))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: included.path)
        let restored = DeviceSSHInteraction(directory: folder, defaults: defaults)
        await restored.load()
        XCTAssertTrue(restored.loaded)
        XCTAssertNil(restored.accessError)
        XCTAssertNil(restored.requestedURL)
        XCTAssertEqual(try restored.resolve("studio", port: nil).username, "test")
        XCTAssertEqual(restored.config.aliases, ["studio", "readable"])
    }

    @MainActor
    func testMalformedSSHConfigIsNotARequestForAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "app.blocks.tests.ssh." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        try writeSSHConfig("Host\n", at: root.appendingPathComponent("config"))
        let interaction = DeviceSSHInteraction(directory: root, defaults: defaults)
        await interaction.load()
        XCTAssertEqual(interaction.accessError, .invalid)
        XCTAssertNil(interaction.requestedURL)
        interaction.skipConfiguration()
        XCTAssertNil(interaction.accessError)
        XCTAssertNil(interaction.requestedURL)
        XCTAssertEqual(try interaction.resolve("direct.local", port: 2200).port, 2200)
    }

    private func withSSHConfigDirectory(_ body: (URL) throws -> Void) throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = fixture.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try body(directory)
    }

    private func writeSSHConfig(_ contents: String, at url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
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
