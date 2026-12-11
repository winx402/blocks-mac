import Foundation

public enum DeviceDirectoryRepositoryError: Error {
    case invalidRecord
    case changedSinceLoad
}

public final class DeviceDirectoryRepository {
    public struct Profile {
        public let id: UUID
        public let payload: Data

        public init(id: UUID, payload: Data) {
            self.id = id
            self.payload = payload
        }
    }

    public struct Entry {
        public let id: UUID
        public let profileID: UUID
        public let payload: Data

        public init(id: UUID, profileID: UUID, payload: Data) {
            self.id = id
            self.profileID = profileID
            self.payload = payload
        }
    }

    public struct Records {
        public let profiles: [Profile]
        public let entries: [Entry]
        public let sshReviews: [Data]
        public let lifecycleEvents: [Data]

        public init(profiles: [Profile], entries: [Entry], sshReviews: [Data], lifecycleEvents: [Data]) {
            self.profiles = profiles
            self.entries = entries
            self.sshReviews = sshReviews
            self.lifecycleEvents = lifecycleEvents
        }

        fileprivate var isEmpty: Bool {
            profiles.isEmpty && entries.isEmpty && sshReviews.isEmpty && lifecycleEvents.isEmpty
        }
    }

    private let database: AppDatabase
    private var connection: SQLiteConnection { database.connection }

    public init(database: AppDatabase) {
        self.database = database
    }

    /// The revision row is created in the same transaction as the import.
    /// Once present, the directory can be empty without consulting the legacy file again.
    public func loadOrImport(_ readLegacy: () throws -> Records) throws -> (revision: Int, records: Records) {
        try connection.transaction {
            let records = try readRecords()
            if let revision = try currentRevision() { return (revision, records) }
            guard records.isEmpty else { throw DeviceDirectoryRepositoryError.invalidRecord }

            let imported = try readLegacy()
            try writeRecords(imported, replaceDirectory: true, replaceReviews: true)
            try connection.execute("INSERT INTO device_directory_state (id, revision) VALUES (1, 0)")
            return (0, imported)
        }
    }

    /// Active records may be replaced; the supplied lifecycle records are appended in order.
    public func commit(
        _ records: Records, replaceDirectory: Bool, replaceReviews: Bool, at revision: Int
    ) throws -> Int {
        try connection.transaction {
            guard try currentRevision() == revision else { throw DeviceDirectoryRepositoryError.changedSinceLoad }
            try writeRecords(records, replaceDirectory: replaceDirectory, replaceReviews: replaceReviews)
            try connection.execute("UPDATE device_directory_state SET revision = revision + 1 WHERE id = 1")
            return revision + 1
        }
    }

    private func currentRevision() throws -> Int? {
        try connection.firstInt("SELECT revision FROM device_directory_state WHERE id = 1")
    }

    private func readRecords() throws -> Records {
        let profiles = try readRows("SELECT id, payload FROM device_profiles ORDER BY position") { statement -> Profile? in
            guard let rawID = statement.columnString(0), let id = UUID(uuidString: rawID),
                  let payload = statement.columnData(1) else { return nil }
            return Profile(id: id, payload: payload)
        }
        let entries = try readRows(
            "SELECT id, profile_id, payload FROM device_service_entries ORDER BY position"
        ) { statement -> Entry? in
            guard let rawID = statement.columnString(0), let id = UUID(uuidString: rawID),
                  let rawProfileID = statement.columnString(1), let profileID = UUID(uuidString: rawProfileID),
                  let payload = statement.columnData(2) else { return nil }
            return Entry(id: id, profileID: profileID, payload: payload)
        }
        let reviews = try readRows("SELECT payload FROM device_ssh_reviews ORDER BY position") { $0.columnData(0) }
        let events = try readRows("SELECT payload FROM device_lifecycle_events ORDER BY sequence") { $0.columnData(0) }
        return Records(profiles: profiles, entries: entries, sshReviews: reviews, lifecycleEvents: events)
    }

    private func readRows<T>(
        _ sql: String, decode: (SQLiteStatement) -> T?
    ) throws -> [T] {
        try connection.withStatement(sql) { statement in
            var rows: [T] = []
            while try statement.step() {
                guard let row = decode(statement) else { throw DeviceDirectoryRepositoryError.invalidRecord }
                rows.append(row)
            }
            return rows
        }
    }

    private func writeRecords(_ records: Records, replaceDirectory: Bool, replaceReviews: Bool) throws {
        if replaceDirectory {
            try connection.execute("DELETE FROM device_service_entries; DELETE FROM device_profiles;")
            for (position, profile) in records.profiles.enumerated() {
                try insert("INSERT INTO device_profiles (id, position, payload) VALUES (?, ?, ?)", [
                    .string(profile.id.uuidString), .int(position), .data(profile.payload),
                ])
            }
            for (position, entry) in records.entries.enumerated() {
                try insert("INSERT INTO device_service_entries (id, profile_id, position, payload) VALUES (?, ?, ?, ?)", [
                    .string(entry.id.uuidString), .string(entry.profileID.uuidString), .int(position), .data(entry.payload),
                ])
            }
        }
        if replaceReviews {
            try connection.execute("DELETE FROM device_ssh_reviews")
            for (position, payload) in records.sshReviews.enumerated() {
                try insert("INSERT INTO device_ssh_reviews (position, payload) VALUES (?, ?)", [
                    .int(position), .data(payload),
                ])
            }
        }
        for payload in records.lifecycleEvents {
            try insert("INSERT INTO device_lifecycle_events (payload) VALUES (?)", [.data(payload)])
        }
    }

    private func insert(_ sql: String, _ bindings: [SQLiteBinding]) throws {
        try connection.withStatement(sql, bindings: bindings) { _ = try $0.step() }
    }
}
