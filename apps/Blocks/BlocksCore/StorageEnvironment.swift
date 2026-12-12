import Foundation

public enum BlocksRuntimeEnvironment {
    public static let unitTestingOverrideEnvironmentKey = "BLOCKS_UNIT_TESTING"
    fileprivate static let unitTestStorageSessionID = UUID().uuidString

    public static var isUnitTestHost: Bool {
        isUnitTestHost(
            environment: ProcessInfo.processInfo.environment,
            arguments: ProcessInfo.processInfo.arguments
        )
    }

    public static func isUnitTestHost(
        environment: [String: String],
        arguments: [String]
    ) -> Bool {
        if environment[unitTestingOverrideEnvironmentKey] == "1" {
            return true
        }
        let xctestEnvironmentKeys = [
            "XCTestConfigurationFilePath",
            "XCTestBundlePath",
            "XCInjectBundleInto",
        ]
        if xctestEnvironmentKeys.contains(where: { environment[$0]?.isEmpty == false }) {
            return true
        }
        return arguments.contains(where: { $0.localizedCaseInsensitiveContains("xctest") })
    }
}

public struct StorageEnvironment {
    public static let storageRootOverrideEnvironmentKey = "BLOCKS_STORAGE_ROOT"

    public let rootDirectory: URL
    public let databaseURL: URL
    public let blobDirectory: URL

    public init(rootDirectory: URL) {
        let standardizedRoot = rootDirectory.standardizedFileURL
        self.rootDirectory = standardizedRoot
        self.databaseURL = standardizedRoot.appendingPathComponent("Blocks.sqlite", isDirectory: false)
        self.blobDirectory = standardizedRoot.appendingPathComponent("Blobs", isDirectory: true)
    }

    public static func appSupport(fileManager: FileManager = .default) throws -> StorageEnvironment {
        if let overrideRoot = storageRootOverride {
            return StorageEnvironment(rootDirectory: overrideRoot)
        }
        let root = try applicationSupportRoot(fileManager: fileManager)
            .appendingPathComponent("Data", isDirectory: true)
        return StorageEnvironment(rootDirectory: root)
    }

    /// The enclosing directory for durable application data, including state outside `Data`.
    public static func applicationSupportRoot(fileManager: FileManager = .default) throws -> URL {
        if let overrideRoot = storageRootOverride {
            return overrideRoot
        }

        if BlocksRuntimeEnvironment.isUnitTestHost {
            return fileManager.temporaryDirectory
                .appendingPathComponent("BlocksTests", isDirectory: true)
                .appendingPathComponent(
                    "\(ProcessInfo.processInfo.processIdentifier)-\(BlocksRuntimeEnvironment.unitTestStorageSessionID)",
                    isDirectory: true
                )
        }

        if BlocksRuntimeIdentity.isOfficialDirectDistribution, fileManager === FileManager.default {
            return try directApplicationSupportRoot.get()
        }
        return try resolveRuntimeApplicationSupportRoot(fileManager: fileManager)
    }

    static var storageRootOverride: URL? {
        guard let path = ProcessInfo.processInfo.environment[storageRootOverrideEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    // Capture one result per process. Every repository and sibling store must
    // agree on the same root, including when the old container is unreadable.
    private static let directApplicationSupportRoot = Result {
        try resolveRuntimeApplicationSupportRoot(fileManager: .default)
    }

    private static func resolveRuntimeApplicationSupportRoot(fileManager: FileManager) throws -> URL {
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StorageEnvironmentError.applicationSupportDirectoryUnavailable
        }
        let standardRoot = appSupport
            .appendingPathComponent(
                BlocksRuntimeIdentity.applicationSupportDirectoryName,
                isDirectory: true
            )
        guard BlocksRuntimeIdentity.isOfficialDirectDistribution else { return standardRoot }
        let legacyRoot = BlocksRuntimeIdentity.legacyOfficialContainerLibrary(
            loginHomeDirectory: fileManager.homeDirectoryForCurrentUser
        )
        .appendingPathComponent("Application Support", isDirectory: true)
        .appendingPathComponent(BlocksRuntimeIdentity.applicationSupportDirectoryName, isDirectory: true)
        return try resolveDirectApplicationSupportRoot(
            standardRoot: standardRoot, legacyRoot: legacyRoot, fileManager: fileManager
        )
    }

    static func resolveDirectApplicationSupportRoot(
        standardRoot: URL,
        legacyRoot: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let commonFiles = [
            "Data/Blocks.sqlite",
            "State/agent-cli-operation-journal-v1.json",
            "State/agent-cli-installation-record-v1.json",
        ]
        let hasData = try containsApplicationData(at: legacyRoot, commonFiles: commonFiles, fileManager: fileManager)
        return hasData ? legacyRoot : standardRoot
    }

    private static func containsApplicationData(
        at directory: URL, commonFiles: [String], fileManager: FileManager = .default
    ) throws -> Bool {
        guard let attributes = try attributesIfPresent(at: directory, fileManager: fileManager) else { return false }
        let type = attributes[.type] as? FileAttributeType
        if type == .typeSymbolicLink { return true }
        guard type == .typeDirectory else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: directory])
        }
        for path in commonFiles {
            if try attributesIfPresent(at: directory.appendingPathComponent(path), fileManager: fileManager) != nil {
                return true
            }
        }

        // An empty directory can be left by a launch that never reached SQLite.
        // Stop at the first file to retain WAL and non-SQLite state without
        // collecting entire directories of attachments into memory.
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let entries = fileManager.enumerator(at: directory, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
            enumerationError = error
            return false
        }) else {
            throw enumerationError ?? CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: directory])
        }
        for case let entry as URL in entries {
            if entry.lastPathComponent == ".DS_Store" {
                entries.skipDescendants()
                continue
            }
            let values = try entry.resourceValues(forKeys: keys)
            if values.isDirectory != true || values.isSymbolicLink == true { return true }
        }
        if let enumerationError { throw enumerationError }
        return false
    }

    static func attributesIfPresent(at url: URL, fileManager: FileManager = .default) throws -> [FileAttributeKey: Any]? {
        do {
            return try fileManager.attributesOfItem(atPath: url.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    public func prepare(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: blobDirectory, withIntermediateDirectories: true)
    }
}

public enum StorageEnvironmentError: Error, LocalizedError {
    case applicationSupportDirectoryUnavailable

    public var errorDescription: String? {
        switch self {
        case .applicationSupportDirectoryUnavailable:
            return "Application Support directory is unavailable."
        }
    }
}
