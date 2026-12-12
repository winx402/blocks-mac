import Darwin
import XCTest
@testable import Blocks
@testable import BlocksCore

final class BlocksRuntimeIdentityTests: XCTestCase {
    func testRuntimeIdentityUsesTheSelectedCompileTimeNamespace() {
#if BLOCKS_DIRECT_BETA && !BLOCKS_APP_STORE_BETA && !BLOCKS_LOCAL_DEVELOPMENT
        XCTAssertTrue(BlocksRuntimeIdentity.isOfficialDirectDistribution)
#else
        XCTAssertFalse(BlocksRuntimeIdentity.isOfficialDirectDistribution)
#endif
#if BLOCKS_LOCAL_DEVELOPMENT
        XCTAssertTrue(BlocksRuntimeIdentity.isLocalDevelopment)
        XCTAssertEqual(BlocksRuntimeIdentity.applicationBundleIdentifier, "app.blocks.dev")
        XCTAssertEqual(BlocksRuntimeIdentity.identifierPrefix, "app.blocks.dev")
        XCTAssertEqual(BlocksRuntimeIdentity.mainExecutableName, "Blocks")
        XCTAssertEqual(BlocksRuntimeIdentity.applicationSupportDirectoryName, "Blocks Dev")
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerLaunchAgentLabel,
            "app.blocks.dev.action-broker"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerMachServiceName,
            "app.blocks.dev.action-broker.xpc"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerLaunchAgentPlistName,
            "app.blocks.dev.action-broker.plist"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.nativePluginRunnerServiceName,
            "app.blocks.dev.plugin-runner"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperBundleIdentifier,
            "app.blocks.dev.selection-helper"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperURLScheme,
            "blocks-dev-selection-helper"
        )
        XCTAssertEqual(BlocksRuntimeIdentity.selectionHelperLoopbackPort, 49_318)
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperLegacyKeychainService,
            "app.blocks.dev.selection-helper.shared-key"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperKeychainService,
            "app.blocks.dev.selection-helper.shared-active-key.v4"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperBootstrapKeychainService,
            "app.blocks.dev.selection-helper.shared-bootstrap-key"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperSharedKeychainAccessGroupSuffix,
            ".app.blocks.dev.selection-helper.shared"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.clipboardRecorderApplicationGroupIdentifier,
            "group.app.blocks.dev"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.providerKeychainService,
            "app.blocks.dev.provider.dev"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.translationServiceCredentialKeychainService,
            "app.blocks.dev.translation-service-credential"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.nativePluginSecretKeychainService,
            "app.blocks.dev.translation-plugin-secret"
        )
#else
        XCTAssertFalse(BlocksRuntimeIdentity.isLocalDevelopment)
        XCTAssertEqual(BlocksRuntimeIdentity.applicationBundleIdentifier, "app.blocks.app")
        XCTAssertEqual(BlocksRuntimeIdentity.identifierPrefix, "app.blocks")
        XCTAssertEqual(BlocksRuntimeIdentity.mainExecutableName, "Blocks")
        XCTAssertEqual(BlocksRuntimeIdentity.applicationSupportDirectoryName, "Blocks")
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerLaunchAgentLabel,
            "app.blocks.action-broker"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerMachServiceName,
            "app.blocks.action-broker.xpc"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.actionBrokerLaunchAgentPlistName,
            "app.blocks.action-broker.plist"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.nativePluginRunnerServiceName,
            "app.blocks.plugin-runner"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperBundleIdentifier,
            "app.blocks.selection-helper"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperURLScheme,
            "blocks-selection-helper"
        )
        XCTAssertEqual(BlocksRuntimeIdentity.selectionHelperLoopbackPort, 49_317)
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperLegacyKeychainService,
            "app.blocks.selection-helper.shared-key"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperKeychainService,
            "app.blocks.selection-helper.shared-active-key.v4"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperBootstrapKeychainService,
            "app.blocks.selection-helper.shared-bootstrap-key"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.selectionHelperSharedKeychainAccessGroupSuffix,
            ".app.blocks.selection-helper.shared"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.clipboardRecorderApplicationGroupIdentifier,
            "group.app.blocks.app"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.providerKeychainService, "app.blocks.provider.dev")
        XCTAssertEqual(
            BlocksRuntimeIdentity.translationServiceCredentialKeychainService,
            "app.blocks.translation-service-credential"
        )
        XCTAssertEqual(
            BlocksRuntimeIdentity.nativePluginSecretKeychainService,
            "app.blocks.translation-plugin-secret"
        )
#endif
    }

    func testRuntimeConsumersUseTheCentralNamespace() {
        XCTAssertEqual(
            BlocksActionBrokerXPC.appBundleIdentifier,
            BlocksRuntimeIdentity.applicationBundleIdentifier
        )
        XCTAssertEqual(
            BlocksActionBrokerXPC.launchAgentLabel,
            BlocksRuntimeIdentity.actionBrokerLaunchAgentLabel
        )
        XCTAssertEqual(
            BlocksActionBrokerXPC.machServiceName,
            BlocksRuntimeIdentity.actionBrokerMachServiceName
        )
        XCTAssertEqual(
            BlocksActionBrokerXPC.launchAgentPlistName,
            BlocksRuntimeIdentity.actionBrokerLaunchAgentPlistName
        )
        XCTAssertEqual(
            BlocksNativePluginXPC.hostAppBundleIdentifier,
            BlocksRuntimeIdentity.applicationBundleIdentifier
        )
        XCTAssertEqual(
            BlocksNativePluginXPC.serviceName,
            BlocksRuntimeIdentity.nativePluginRunnerServiceName
        )
        XCTAssertEqual(
            BlocksSelectionCaptureProtocol.appBundleIdentifier,
            BlocksRuntimeIdentity.applicationBundleIdentifier
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.bundleIdentifier,
            BlocksRuntimeIdentity.selectionHelperBundleIdentifier
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.urlScheme,
            BlocksRuntimeIdentity.selectionHelperURLScheme
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.loopbackPort,
            BlocksRuntimeIdentity.selectionHelperLoopbackPort
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.legacyKeychainService,
            BlocksRuntimeIdentity.selectionHelperLegacyKeychainService
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.keychainService,
            BlocksRuntimeIdentity.selectionHelperKeychainService
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.bootstrapKeychainService,
            BlocksRuntimeIdentity.selectionHelperBootstrapKeychainService
        )
        XCTAssertEqual(
            BlocksSelectionHelperProtocol.sharedKeychainAccessGroupSuffix,
            BlocksRuntimeIdentity.selectionHelperSharedKeychainAccessGroupSuffix
        )
        XCTAssertEqual(
            ClipboardRecorderStore.applicationGroupIdentifier,
            BlocksRuntimeIdentity.clipboardRecorderApplicationGroupIdentifier
        )
        XCTAssertEqual(
            ProviderKeychainService.defaultService,
            BlocksRuntimeIdentity.providerKeychainService
        )
    }

    func testFreshDirectInstallationUsesStandardRootWithNoLegacyData() throws {
        try withApplicationSupportRoots { standard, legacy in
            XCTAssertEqual(try StorageEnvironment.resolveDirectApplicationSupportRoot(standardRoot: standard, legacyRoot: legacy), standard)
            let emptyLegacyData = StorageEnvironment(rootDirectory: legacy.appendingPathComponent("Data"))
            try emptyLegacyData.prepare()
            try Data().write(to: legacy.appendingPathComponent(".DS_Store"))

            XCTAssertEqual(try StorageEnvironment.resolveDirectApplicationSupportRoot(standardRoot: standard, legacyRoot: legacy), standard)
            XCTAssertFalse(FileManager.default.fileExists(atPath: standard.path))
        }
    }

    func testDirectUpgradeKeepsSQLiteWALAndBlobFilesAtTheirOriginalPaths() throws {
        try withApplicationSupportRoots { standard, legacy in
            let standardData = StorageEnvironment(rootDirectory: standard.appendingPathComponent("Data"))
            let legacyData = StorageEnvironment(rootDirectory: legacy.appendingPathComponent("Data"))
            try standardData.prepare()
            try legacyData.prepare()
            let blob = legacyData.blobDirectory.appendingPathComponent("fixture-blob")
            try Data([1, 2, 3]).write(to: blob)

            let writer = try SQLiteConnection(url: legacyData.databaseURL)
            defer { writer.close() }
            try writer.execute("CREATE TABLE continuity_fixture (value INTEGER)")
            try writer.execute("INSERT INTO continuity_fixture VALUES (42)")
            let wal = legacyData.databaseURL.path + "-wal"
            XCTAssertTrue(FileManager.default.fileExists(atPath: wal))

            let selected = try StorageEnvironment.resolveDirectApplicationSupportRoot(standardRoot: standard, legacyRoot: legacy)
            let selectedData = StorageEnvironment(rootDirectory: selected.appendingPathComponent("Data"))
            XCTAssertEqual(selectedData.databaseURL, legacyData.databaseURL)
            let reader = try SQLiteConnection(url: selectedData.databaseURL, readOnly: true)
            defer { reader.close() }
            XCTAssertEqual(try reader.firstInt("SELECT value FROM continuity_fixture"), 42)
            XCTAssertEqual(try Data(contentsOf: selectedData.blobDirectory.appendingPathComponent("fixture-blob")), Data([1, 2, 3]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: standardData.databaseURL.path))
        }
    }

    func testDirectUpgradeRetainsLegacyApplicationSupportFilesOutsideData() throws {
        try withApplicationSupportRoots { standard, legacy in
            let siblingState = legacy.appendingPathComponent("State", isDirectory: true)
            try FileManager.default.createDirectory(at: siblingState, withIntermediateDirectories: true)
            try Data([1]).write(to: siblingState.appendingPathComponent("agent-cli-operation-journal-v1.json"))

            XCTAssertEqual(try StorageEnvironment.resolveDirectApplicationSupportRoot(standardRoot: standard, legacyRoot: legacy), legacy)
        }
    }

    func testDirectUpgradeFailsWhenLegacyRootCannotBeRead() throws {
        try XCTSkipIf(getuid() == 0, "The fixture needs a non-root user to test directory permissions.")
        try withApplicationSupportRoots { standard, legacy in
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: legacy, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o100])
            defer { try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: legacy.path) }

            XCTAssertThrowsError(try StorageEnvironment.resolveDirectApplicationSupportRoot(
                standardRoot: standard, legacyRoot: legacy
            )) { error in
                XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
                XCTAssertEqual((error as NSError).code, NSFileReadNoPermissionError)
            }
            XCTAssertFalse(fileManager.fileExists(atPath: standard.path))
        }
    }

    func testDirectFeedbackKeepsStandaloneCLIStateUntilLegacyAppStateExists() throws {
        try withApplicationSupportRoots { standard, legacy in
            let standardFeedback = standard.appendingPathComponent("Feedback", isDirectory: true)
            let legacyFeedback = legacy.appendingPathComponent("Feedback", isDirectory: true)
            try FileManager.default.createDirectory(at: standardFeedback, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legacyFeedback, withIntermediateDirectories: true)
            try Data([1]).write(to: standardFeedback.appendingPathComponent("state.json"))
            try Data().write(to: legacyFeedback.appendingPathComponent("state.lock"))

            XCTAssertEqual(try FeedbackStore.resolveDirectDirectory(standard: standardFeedback, legacy: legacyFeedback), standardFeedback)

            try Data([2]).write(to: legacyFeedback.appendingPathComponent("state.json"))
            XCTAssertEqual(try FeedbackStore.resolveDirectDirectory(standard: standardFeedback, legacy: legacyFeedback), legacyFeedback)
            XCTAssertEqual(try Data(contentsOf: standardFeedback.appendingPathComponent("state.json")), Data([1]))
            XCTAssertEqual(try Data(contentsOf: legacyFeedback.appendingPathComponent("state.json")), Data([2]))
        }
    }

    func testOfficialAssociationLooksForThePublishedEndpointBeforeTheDirectEndpoint() {
        let home = URL(fileURLWithPath: "/Users/fixture", isDirectory: true)
        let legacy = "/Users/fixture/Library/Containers/app.blocks.app/Data/Library/BlocksAssociation"
        XCTAssertEqual(
            SelectionHelperLocalAssociationTransport.officialAssociationDirectoryPaths(loginHomeDirectory: home, allowOutsideContainer: true),
            [legacy, "/Users/fixture/Library/BlocksAssociation"]
        )
        XCTAssertEqual(
            SelectionHelperLocalAssociationTransport.officialAssociationDirectoryPaths(loginHomeDirectory: home, allowOutsideContainer: false),
            [legacy]
        )
    }

    private func withApplicationSupportRoots(_ run: (URL, URL) throws -> Void) throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: home) }
        let standard = home.appendingPathComponent("Library/Application Support/Blocks", isDirectory: true)
        let legacy = BlocksRuntimeIdentity.legacyOfficialContainerLibrary(loginHomeDirectory: home)
            .appendingPathComponent("Application Support/Blocks", isDirectory: true)
        try run(standard, legacy)
    }
}
