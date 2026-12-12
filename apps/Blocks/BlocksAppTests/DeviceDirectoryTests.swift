import Foundation
import XCTest
@testable import Blocks
@testable import BlocksCore

final class DeviceDirectoryTests: XCTestCase {
    private let localAirPlay = "bonjour:_airplay._tcp/local."
    private let localSSH = "bonjour:_ssh._tcp/local."

    func testAirPlayRenameAndAddressChangeRefreshTheExistingEntry() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = airPlay("home / Mi TV", host: "receiver.local", id: "AA:BB:CC:DD:EE:01", model: "Mac mini")
            let entryID = try directory.save(original, nickname: "客厅接收端")
            let device = try XCTUnwrap(directory.profiles.first)
            let updated = airPlay(
                "新投屏名称", host: "receiver-new.local", id: "aa:bb:cc:dd:ee:01",
                model: "Mac mini", time: 2
            )

            XCTAssertEqual(try directory.ingest([updated]), [.matched(entryID: entryID)])
            XCTAssertEqual(directory.entries, [
                DeviceServiceEntry(id: entryID, deviceID: device.id, observation: updated, addedSource: original.source)
            ])
            XCTAssertEqual(directory.profiles, [device])
            XCTAssertEqual(try directory.ingest([original]), [.matched(entryID: entryID)])
            XCTAssertEqual(directory.entries.first?.observation, updated)
        }
    }

    func testSameNameAndDifferentProtocolsStaySeparateUntilUserAssociatesThem() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let first = airPlay("Mi TV", host: "a.local", id: nil, instance: "receiver-a")
            let second = airPlay("Mi TV", host: "b.local", id: nil, instance: "receiver-b")
            let remoteShell = ssh(host: "a.local", fingerprints: ["new"], source: localSSH)

            XCTAssertEqual(
                try directory.ingest([first, second, remoteShell]),
                [.nearby(first), .nearby(second), .nearby(remoteShell)]
            )
            let firstID = try directory.save(first, nickname: nil)
            let deviceID = try XCTUnwrap(directory.entries.first?.deviceID)
            let shellID = try directory.associate(remoteShell, with: deviceID)
            XCTAssertEqual(directory.match(second), .nearby(second))
            let secondID = try directory.save(second, nickname: "第二台")
            XCTAssertEqual(directory.entries.map(\.id), [firstID, shellID, secondID])
            XCTAssertEqual(directory.entries[1].deviceID, deviceID)
            XCTAssertNotEqual(directory.entries[2].deviceID, deviceID)
        }
    }

    func testTwoDifferentAirPlayInstancesCanShareTheSameNameAndAddress() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let first = airPlay("Mi TV", host: "receiver.local", id: nil, instance: "interface-1")
            let second = airPlay("Mi TV", host: "receiver.local", id: nil, instance: "interface-2")
            XCTAssertEqual(try directory.ingest([first, second]), [.nearby(first), .nearby(second)])
        }
    }

    func testSameStableAirPlayObservationOnTwoInterfacesCoalesces() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let first = airPlay("TV", host: "receiver.local", id: "aa:bb:cc:dd:ee:01", instance: "interface-1")
            let repeated = airPlay(
                "TV", host: "receiver.local", id: "aa:bb:cc:dd:ee:01", instance: "interface-2", time: 2
            )
            XCTAssertEqual(try directory.ingest([first, repeated]), [.nearby(repeated)])
        }
    }

    func testAirPlayStableIdentityIsScopedToItsDiscoverySource() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let saved = airPlay("Display", host: "receiver.local", id: "aa:bb:cc:dd:ee:01")
            try directory.save(saved, nickname: nil)
            let otherScope = airPlay(
                "Display", host: "receiver.local", id: "aa:bb:cc:dd:ee:01",
                source: "bonjour:_airplay._tcp/studio.example."
            )

            XCTAssertEqual(directory.match(otherScope), .nearby(otherScope))
        }
    }

    func testRepeatedObservationsCoalesceAndWeakObservationsRequireConfirmation() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let unresolved = airPlay("TV", host: nil, id: nil, instance: "receiver-a")
            let resolved = airPlay("TV", host: "receiver.local", id: nil, instance: "receiver-a", time: 2)

            XCTAssertEqual(try directory.ingest([unresolved, resolved, resolved]), [.nearby(resolved)])
            let entryID = try directory.save(resolved, nickname: "书房电视")
            let refreshed = airPlay("TV", host: "receiver.local", id: nil, instance: "receiver-a", time: 3)
            XCTAssertEqual(try directory.ingest([refreshed]), [
                .needsConfirmation(observation: refreshed, candidateEntryIDs: [entryID], reason: .insufficientEvidence)
            ])
            XCTAssertEqual(directory.entries.first?.observation, resolved)

            try directory.confirm(refreshed, replacing: entryID)
            XCTAssertEqual(directory.entries.first?.observation, refreshed)
        }
    }

    func testSameNameWithoutAnAddressOrInstanceDoesNotCollapseTwoObservations() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let first = airPlay("TV", host: nil, id: nil)
            let second = airPlay("TV", host: nil, id: nil, time: 2)
            XCTAssertEqual(try directory.ingest([first, second]), [.nearby(first), .nearby(second)])
        }
    }

    func testDuplicateStableIdentityAtDifferentAddressesDoesNotUpdateTheSavedEntry() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = airPlay("TV", host: "original.local", id: "aa:bb:cc:dd:ee:01", instance: "receiver")
            let entryID = try directory.save(original, nickname: nil)
            let first = airPlay("TV", host: "a.local", id: "aa:bb:cc:dd:ee:01", instance: "receiver", time: 2)
            let second = airPlay("TV", host: "b.local", id: "aa:bb:cc:dd:ee:01", instance: "receiver", time: 3)

            XCTAssertEqual(try directory.ingest([first, second]), [
                .needsConfirmation(observation: first, candidateEntryIDs: [entryID], reason: .conflictingEvidence),
                .needsConfirmation(observation: second, candidateEntryIDs: [entryID], reason: .conflictingEvidence)
            ])
            XCTAssertEqual(directory.entries.first?.observation, original)
            let newEntryID = try directory.save(second, nickname: "另一台")
            XCTAssertEqual(directory.match(second), .needsConfirmation(
                observation: second, candidateEntryIDs: [entryID, newEntryID], reason: .conflictingEvidence
            ))
        }
    }

    func testSSHBonjourWithoutFingerprintCannotOverwriteOrSaveAnEntry() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "NAS.local.", fingerprints: ["first"])
            let entryID = try directory.save(original, nickname: "NAS")
            let weak = ssh(host: "nas.local", fingerprints: [], source: localSSH, time: 2)

            XCTAssertEqual(try directory.ingest([weak]), [
                .needsConfirmation(observation: weak, candidateEntryIDs: [entryID], reason: .insufficientEvidence)
            ])
            XCTAssertThrowsError(try directory.save(weak, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .sshFingerprintRequired)
            }
            XCTAssertThrowsError(try directory.confirm(weak, replacing: entryID)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .sshFingerprintRequired)
            }
            XCTAssertEqual(directory.entries.first?.observation, original)
            XCTAssertTrue(directory.pendingSSHReviews.isEmpty)
        }
    }

    func testSSHHostKeyMatchesAcrossSourcesAndMissingAlgorithmsArePreserved() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "first.local", fingerprints: ["old", "secondAlgorithm"])
            let entryID = try directory.save(original, nickname: nil)
            let fresh = ssh(host: "new.local", fingerprints: ["old"], source: localSSH, time: 2)

            XCTAssertEqual(try directory.ingest([fresh]), [.matched(entryID: entryID)])
            XCTAssertEqual(directory.entries.first?.observation.host, fresh.host)
            XCTAssertEqual(directory.entries.first?.observation.evidence, original.evidence)
            XCTAssertEqual(directory.entries.first?.observation.source, localSSH)
            XCTAssertEqual(try DeviceDirectory(fileURL: file).entries.first?.addedSource, "manual")
        }
    }

    func testSSHManualCheckAndFingerprintReplacementKeepBonjourDisplayAndLocator() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = DeviceObservation(
                kind: .ssh, name: "Home NAS", host: "nas.local.", port: 2222, model: nil,
                evidence: [DeviceIdentityEvidence(kind: "ssh.ssh-ed25519", value: "SHA256:old")],
                source: localSSH, observedAt: Date(timeIntervalSinceReferenceDate: 1),
                discoveryInstance: "bonjour-instance"
            )
            let entryID = try directory.save(original, nickname: nil)
            let manualCheck = ssh(host: "nas.local", fingerprints: ["old"], port: 2222, time: 2)

            XCTAssertEqual(try directory.ingest([manualCheck]), [.matched(entryID: entryID)])
            let checked = try XCTUnwrap(directory.entries.first?.observation)
            XCTAssertEqual(checked.name, original.name)
            XCTAssertEqual(checked.source, original.source)
            XCTAssertEqual(checked.discoveryInstance, original.discoveryInstance)
            XCTAssertEqual(checked.host, manualCheck.host)
            XCTAssertEqual(checked.observedAt, manualCheck.observedAt)

            let changed = ssh(host: "nas.local", fingerprints: ["new"], port: 2222, time: 3)
            try directory.confirm(changed, replacing: entryID)
            let reopened = try DeviceDirectory(fileURL: file)
            let confirmed = try XCTUnwrap(reopened.entries.first?.observation)
            XCTAssertEqual(confirmed.name, original.name)
            XCTAssertEqual(confirmed.source, original.source)
            XCTAssertEqual(confirmed.discoveryInstance, original.discoveryInstance)
            XCTAssertEqual(confirmed.evidence, changed.evidence)
            XCTAssertEqual(confirmed.observedAt, changed.observedAt)
        }
    }

    func testSSHChangedFingerprintsRetainTheOriginalUntilExplicitConfirmation() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "nas.local", fingerprints: ["same", "old"], port: 2222)
            let entryID = try directory.save(original, nickname: "NAS")
            let originalEntry = try XCTUnwrap(directory.entries.first)
            let changed = ssh(host: "nas.local", fingerprints: ["same", "changed"], port: 2222, time: 2)
            let stale = ssh(host: "nas.local", fingerprints: ["past"], port: 2222, time: 0)

            XCTAssertEqual(try directory.ingest([changed]), [
                .needsConfirmation(observation: changed, candidateEntryIDs: [entryID], reason: .conflictingEvidence)
            ])
            let beforeConfirmation = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(beforeConfirmation.entries, [originalEntry])
            XCTAssertEqual(beforeConfirmation.pendingSSHReviews, [changed])
            XCTAssertThrowsError(try directory.confirm(stale, replacing: entryID)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .staleConfirmation)
            }
            try directory.confirm(changed, replacing: entryID)

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.entries, [
                DeviceServiceEntry(id: entryID, deviceID: originalEntry.deviceID, observation: changed, addedSource: original.source)
            ])
            XCTAssertEqual(reopened.profiles.first?.nickname, "NAS")
            XCTAssertTrue(reopened.pendingSSHReviews.isEmpty)
            XCTAssertEqual(reopened.match(changed), .matched(entryID: entryID))
            XCTAssertEqual(reopened.match(original), .needsConfirmation(
                observation: original, candidateEntryIDs: [entryID], reason: .conflictingEvidence
            ))
        }
    }

    func testPersistedSSHConflictSurvivesBrowseAndClearsOnceTheOriginalKeyIsRechecked() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let saved = ssh(host: "nas.local", fingerprints: ["first"])
            let entryID = try directory.save(saved, nickname: "NAS")
            let firstConflict = ssh(host: "nas.local", fingerprints: ["changed"], time: 3)
            let latestConflict = ssh(host: "nas.local", fingerprints: ["different"], time: 4)
            _ = try directory.ingest([firstConflict])
            _ = try directory.ingest([latestConflict])
            _ = try directory.ingest([firstConflict])

            var reopened = try DeviceDirectory(fileURL: file)
            let found = ssh(host: "nas.local", fingerprints: [], source: localSSH, time: 5)
            _ = try reopened.ingest([found])
            XCTAssertEqual(reopened.pendingSSHReviewMatches, [
                .needsConfirmation(
                    observation: latestConflict, candidateEntryIDs: [entryID], reason: .conflictingEvidence
                )
            ])
            XCTAssertEqual(reopened.entries.first?.observation, saved)

            let outdated = ssh(host: "nas.local", fingerprints: ["first"], time: 2)
            _ = try reopened.ingest([outdated])
            XCTAssertEqual(reopened.pendingSSHReviews, [latestConflict])
            let current = ssh(host: "nas.local", fingerprints: ["first"], time: 6)
            _ = try reopened.ingest([current])
            XCTAssertTrue(try DeviceDirectory(fileURL: file).pendingSSHReviews.isEmpty)
            XCTAssertEqual(reopened.entries.first?.observation, current)
        }
    }

    func testSSHKeyAlreadySavedAtAnotherAddressCannotTakeOverAnEntry() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let first = ssh(host: "a.local", fingerprints: ["first"])
            let second = ssh(host: "b.local", fingerprints: ["second"])
            let firstID = try directory.save(first, nickname: nil)
            let secondID = try directory.save(second, nickname: nil)
            let swapped = ssh(host: "a.local", fingerprints: ["second"], time: 2)
            let moved = ssh(host: "c.local", fingerprints: ["first"], time: 2)

            XCTAssertEqual(try directory.ingest([swapped, moved]), [
                .needsConfirmation(
                    observation: swapped, candidateEntryIDs: [firstID, secondID], reason: .conflictingEvidence
                ),
                .needsConfirmation(observation: moved, candidateEntryIDs: [firstID], reason: .conflictingEvidence)
            ])
            XCTAssertEqual(directory.entries.map(\.observation), [first, second])
        }
    }

    func testPersistedProfilesKeepNicknameAndBothServiceAssignments() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let display = airPlay("TV", host: "a.local", id: nil, instance: "receiver")
            let remoteShell = ssh(host: "a.local", fingerprints: ["shell"])
            try directory.save(display, nickname: nil)
            let deviceID = try XCTUnwrap(directory.profiles.first?.id)
            try directory.associate(remoteShell, with: deviceID)
            try directory.rename(deviceID, nickname: "  客厅设备  ")

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles, directory.profiles)
            XCTAssertEqual(reopened.entries, directory.entries)
            XCTAssertEqual(reopened.profiles.first?.nickname, "客厅设备")
            XCTAssertEqual(Set(reopened.entries.map(\.deviceID)), [deviceID])
        }
    }

    func testSaveConnectionsCreatesAndExtendsOneProfileAcrossReopen() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let display = airPlay("Studio", host: "studio.local", id: "01")
            let remoteShell = ssh(host: "studio.local", fingerprints: ["shell"], source: localSSH)
            let created = try directory.saveConnections([display, remoteShell], to: nil, nickname: "  工作室  ")
            let profile = try XCTUnwrap(directory.profiles.first)
            XCTAssertEqual(profile.id, created.deviceID)
            XCTAssertEqual(profile.nickname, "工作室")
            XCTAssertEqual(profile.fallbackName, "Studio")
            XCTAssertEqual(created.entries.map(\.observation), [display, remoteShell])
            XCTAssertEqual(created.entries.map(\.addedSource), [display.source, remoteShell.source])
            XCTAssertEqual(directory.lifecycleEvents.map(\.kind), [.created])
            XCTAssertEqual(directory.lifecycleEvents.first?.entryIDs, created.entries.map(\.id))

            var reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles, [profile])
            XCTAssertEqual(reopened.entries, created.entries)
            let secondDisplay = airPlay("Studio Display", host: "display.local", id: "02")
            let secondShell = ssh(host: "admin.local", fingerprints: ["admin"])
            let added = try reopened.saveConnections(
                [secondDisplay, secondShell], to: profile.id, nickname: "忽略这个名字"
            )
            XCTAssertEqual(added.deviceID, profile.id)

            let persisted = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(persisted.profiles, [profile])
            XCTAssertEqual(persisted.entries, created.entries + added.entries)
            XCTAssertEqual(Set(persisted.entries.map(\.deviceID)), [profile.id])
            XCTAssertEqual(persisted.lifecycleEvents.map(\.kind), [.created, .associated])
            XCTAssertEqual(persisted.lifecycleEvents.last?.entryIDs, added.entries.map(\.id))
            XCTAssertEqual(persisted.lifecycleEvents.last?.targetProfileID, profile.id)
        }
    }

    func testVerifiedSSHLoginBelongsToOnlyOneConnectionInABatch() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let display = airPlay("Studio", host: "studio.local", id: "01")
            let remoteShell = ssh(host: "studio.local", fingerprints: ["shell"])
            let secondShell = ssh(host: "other.local", fingerprints: ["other"])
            let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
            XCTAssertThrowsError(try directory.saveConnections(
                [display, remoteShell, secondShell], to: nil, nickname: nil, sshLogin: login
            ))
            XCTAssertTrue(directory.profiles.isEmpty)
            XCTAssertTrue(directory.entries.isEmpty)

            let saved = try directory.saveConnections(
                [display, remoteShell], to: nil, nickname: nil, sshLogin: login
            )
            XCTAssertEqual(saved.entries.map(\.sshLogin), [nil, login])
            XCTAssertEqual(try DeviceDirectory(fileURL: file).entries, saved.entries)
        }
    }

    func testSSHLoginDoesNotFollowAnEndpointChangeOrFingerprintReplacement() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "studio.local", fingerprints: ["original"])
            let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
            let saved = try directory.saveEntry(original, nickname: nil, sshLogin: login)
            let moved = ssh(host: "other.local", fingerprints: ["original"], time: 2)
            _ = try directory.ingest([moved])

            let movedEntry = try XCTUnwrap(directory.entries.first)
            XCTAssertEqual(movedEntry.observation, moved)
            XCTAssertEqual(movedEntry.sshLogin, login)
            XCTAssertNil(movedEntry.validSSHLogin)
            XCTAssertThrowsError(try directory.recordSSHLogin(login, for: saved)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .staleConfirmation)
            }
            XCTAssertThrowsError(try directory.recordSSHLogin(login, for: movedEntry)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .staleConfirmation)
            }

            let fresh = DeviceSSHLoginRecord(
                username: login.username, method: login.method, privateKeyPath: nil,
                verifiedAt: login.verifiedAt.addingTimeInterval(1)
            )
            try directory.recordSSHLogin(fresh, for: movedEntry)
            let replacement = ssh(host: "other.local", fingerprints: ["replacement"], time: 3)
            XCTAssertThrowsError(try directory.confirm(replacement, replacing: saved.id, sshLogin: fresh)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .staleConfirmation)
            }
            // A confirmation without current authentication can update identity in legacy callers.
            _ = try directory.confirm(replacement, replacing: saved.id)
            let reloaded = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reloaded.entries.first?.observation, replacement)
            XCTAssertEqual(reloaded.entries.first?.sshLogin, fresh)
            XCTAssertNil(reloaded.entries.first?.validSSHLogin)
        }
    }

    func testSaveConnectionsRejectsRepeatsAndConflictsWithoutSavingEarlierSelections() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let existing = try directory.saveEntry(ssh(host: "nas.local", fingerprints: ["nas"]), nickname: nil)
            let display = airPlay("Studio", host: "studio.local", id: "01")
            let remoteShell = ssh(host: "studio.local", fingerprints: ["shell"])
            let conflictingShell = ssh(host: "STUDIO.local.", fingerprints: ["other"], time: 2)
            let renamedAddress = ssh(host: "other.local", fingerprints: ["nas"], time: 2)
            let revision = try storedRevision(at: file)

            XCTAssertThrowsError(try directory.saveConnections([], to: existing.deviceID, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .noConnectionsSelected)
            }
            XCTAssertThrowsError(try directory.saveConnections([display, display], to: nil, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .entryAlreadySaved)
            }
            XCTAssertThrowsError(try directory.saveConnections([display, remoteShell, conflictingShell], to: nil, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .conflictingIdentityEvidence)
            }
            XCTAssertThrowsError(try directory.saveConnections([display, renamedAddress], to: nil, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .entryAlreadySaved)
            }
            let changedFingerprint = ssh(host: "nas.local", fingerprints: ["other"], time: 2)
            XCTAssertThrowsError(try directory.saveConnections([display, changedFingerprint], to: existing.deviceID, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .conflictingIdentityEvidence)
            }
            let uncheckedShell = ssh(host: "studio.local", fingerprints: [])
            XCTAssertThrowsError(try directory.saveConnections([display, uncheckedShell], to: existing.deviceID, nickname: nil)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .sshFingerprintRequired)
            }

            XCTAssertEqual(directory.entries, [existing])
            XCTAssertEqual(directory.profiles.map(\.id), [existing.deviceID])
            XCTAssertEqual(directory.lifecycleEvents.map(\.kind), [.created])
            XCTAssertEqual(try storedRevision(at: file), revision)
            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.entries, [existing])
            XCTAssertEqual(reopened.profiles, directory.profiles)
            XCTAssertEqual(reopened.lifecycleEvents, directory.lifecycleEvents)
        }
    }

    func testSaveConnectionsRollsBackProfileAndEntriesWhenSQLiteWriteFails() throws {
        try withDirectory { file in
            let environment = StorageEnvironment(rootDirectory: file.deletingLastPathComponent())
            let database = try AppDatabase.open(environment: environment)
            var directory = try DeviceDirectory(database: database, legacyFileURL: file)
            let display = airPlay("Studio", host: "studio.local", id: "01")
            let remoteShell = ssh(host: "studio.local", fingerprints: ["shell"])
            let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
            let revision = try storedRevision(at: file)
            try database.connection.execute(
                """
                CREATE TRIGGER reject_second_device_entry BEFORE INSERT ON device_service_entries
                WHEN NEW.position = 1
                BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END;
                """
            )

            XCTAssertThrowsError(try directory.saveConnections(
                [display, remoteShell], to: nil, nickname: nil, sshLogin: login
            )) {
                XCTAssertNil($0 as? DeviceDirectoryError)
            }
            XCTAssertTrue(directory.profiles.isEmpty)
            XCTAssertTrue(directory.entries.isEmpty)
            XCTAssertTrue(directory.lifecycleEvents.isEmpty)
            XCTAssertEqual(try storedRevision(at: file), revision)

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertTrue(reopened.profiles.isEmpty)
            XCTAssertTrue(reopened.entries.isEmpty)
            XCTAssertTrue(reopened.lifecycleEvents.isEmpty)

            try database.connection.execute("DROP TRIGGER reject_second_device_entry")
            let retried = try directory.saveConnections(
                [display, remoteShell], to: nil, nickname: nil, sshLogin: login
            )
            XCTAssertEqual(retried.entries.map(\.sshLogin), [nil, login])
            XCTAssertEqual(try DeviceDirectory(fileURL: file).entries, retried.entries)
        }
    }

    func testMoveToExistingDeviceKeepsBothProfilesAndTheSSHReview() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "nas.local", fingerprints: ["original"], port: 2222)
            let entryID = try directory.save(original, nickname: "原设备")
            let sourceID = try XCTUnwrap(directory.profiles.first?.id)
            let targetEntryID = try directory.save(airPlay("电视", host: "tv.local", id: "01"), nickname: "目标设备")
            let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
            let changed = ssh(host: "nas.local", fingerprints: ["changed"], port: 2222, time: 2)
            let expectedReview = try directory.ingest([changed])
            let profiles = directory.profiles

            let destinationID = try directory.move(
                entryID: entryID, from: sourceID, to: .existing(targetID), emptyPolicy: .keep
            )

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(destinationID, targetID)
            XCTAssertEqual(reopened.profiles, profiles)
            XCTAssertTrue(reopened.entries.filter { $0.deviceID == sourceID }.isEmpty)
            XCTAssertEqual(reopened.entries.filter { $0.deviceID == targetID }.map(\.id), [entryID, targetEntryID])
            XCTAssertEqual(reopened.entries.first { $0.id == entryID }?.observation, original)
            XCTAssertEqual(reopened.entries.first { $0.id == entryID }?.addedSource, original.source)
            XCTAssertEqual(reopened.pendingSSHReviewMatches, expectedReview)
            XCTAssertEqual(reopened.lifecycleEvents.last?.emptyPolicy, .keep)
        }
    }

    func testMoveToNewDeviceCreatesTheProfileAndMovesOnlyTheSelectedEntry() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = airPlay("电视", host: "tv.local", id: "01")
            let firstID = try directory.save(original, nickname: "原设备")
            let source = try XCTUnwrap(directory.profiles.first)
            let shell = ssh(host: "nas.local", fingerprints: ["original"])
            let secondID = try directory.associate(shell, with: source.id)

            try directory.move(entryID: secondID, from: source.id, to: .newProfile(nickname: "  NAS  "))

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.count, 2)
            XCTAssertEqual(reopened.profiles.first, source)
            let target = try XCTUnwrap(reopened.profiles.first { $0.id != source.id })
            XCTAssertEqual(target.nickname, "NAS")
            XCTAssertEqual(target.fallbackName, "nas.local")
            XCTAssertEqual(reopened.entries, [
                DeviceServiceEntry(id: firstID, deviceID: source.id, observation: original, addedSource: original.source),
                DeviceServiceEntry(id: secondID, deviceID: target.id, observation: shell, addedSource: shell.source)
            ])
        }
    }

    func testLastEntryMoveRequiresAnExplicitPolicyForEitherDestination() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let entryID = try directory.save(airPlay("TV", host: "tv.local", id: "01"), nickname: nil)
            let targetEntryID = try directory.save(airPlay("Other", host: "other.local", id: "02"), nickname: nil)
            let sourceID = try XCTUnwrap(directory.entries.first?.deviceID)
            let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
            let before = try storedRevision(at: file)
            let events = directory.lifecycleEvents

            for destination in [DeviceOwnershipDestination.existing(targetID), .newProfile(nickname: "新设备")] {
                XCTAssertThrowsError(try directory.move(entryID: entryID, from: sourceID, to: destination)) {
                    XCTAssertEqual($0 as? DeviceDirectoryError, .emptyProfilePolicyRequired)
                }
            }
            XCTAssertThrowsError(try directory.move(
                entryID: entryID, from: sourceID, to: .newProfile(nickname: "  "), emptyPolicy: .archive
            )) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .newProfileNameRequired)
            }
            XCTAssertEqual(try storedRevision(at: file), before)
            XCTAssertEqual(directory.entries.first?.deviceID, sourceID)
            XCTAssertEqual(directory.lifecycleEvents, events)
        }
    }

    func testArchiveMovesOnlySelectedEntryAndRecordsScopedLifecycleEvents() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = ssh(host: "nas.local", fingerprints: ["first"])
            let entryID = try directory.save(original, nickname: "NAS")
            let sourceID = try XCTUnwrap(directory.profiles.first?.id)
            let other = airPlay("TV", host: "tv.local", id: "02")
            let otherEntryID = try directory.save(other, nickname: "TV")
            let otherID = try XCTUnwrap(directory.entries.last?.deviceID)
            let conflict = ssh(host: "nas.local", fingerprints: ["changed"], time: 2)
            let review = try directory.ingest([conflict])

            let targetID = try directory.move(
                entryID: entryID, from: sourceID, to: .newProfile(nickname: "Storage"), emptyPolicy: .archive
            )
            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.map(\.id), [otherID, targetID])
            XCTAssertEqual(reopened.entries.map(\.id), [entryID, otherEntryID])
            XCTAssertEqual(reopened.entries.first, .init(
                id: entryID, deviceID: targetID, observation: original, addedSource: original.source
            ))
            XCTAssertEqual(reopened.pendingSSHReviewMatches, review)

            let events = Array(reopened.lifecycleEvents.suffix(3))
            XCTAssertEqual(events.map(\.kind), [.created, .moved, .archived])
            XCTAssertEqual(Set(events.map(\.transactionID)).count, 1)
            XCTAssertEqual(Set(events.map(\.recordedAt)).count, 1)
            XCTAssertEqual(events.map(\.entryIDs), [[entryID], [entryID], [entryID]])
            XCTAssertEqual(events.map(\.targetProfileID), [targetID, targetID, targetID])
            XCTAssertEqual(events.map(\.sourceProfileID), [nil, sourceID, sourceID])
            XCTAssertEqual(events.map(\.emptyPolicy), [nil, .archive, .archive])

            try directory.deleteProfile(otherID)
            let afterDelete = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(afterDelete.entries.map(\.id), [entryID])
            XCTAssertEqual(afterDelete.pendingSSHReviewMatches, review)
            XCTAssertEqual(afterDelete.lifecycleEvents.last?.kind, .deleted)
            XCTAssertEqual(afterDelete.lifecycleEvents.last?.sourceProfileID, otherID)
            XCTAssertEqual(afterDelete.lifecycleEvents.last?.entryIDs, [otherEntryID])
        }
    }

    func testKeepingUnnamedEmptyProfileRequiresAName() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let entryID = try directory.save(airPlay("", host: nil, id: nil), nickname: nil)
            let sourceID = try XCTUnwrap(directory.profiles.first?.id)
            let targetEntryID = try directory.save(airPlay("TV", host: "tv.local", id: "01"), nickname: nil)
            let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
            let before = try storedRevision(at: file)

            XCTAssertThrowsError(try directory.move(
                entryID: entryID, from: sourceID, to: .existing(targetID), emptyPolicy: .keep
            )) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .retainedProfileNameRequired)
            }
            XCTAssertEqual(try storedRevision(at: file), before)

            XCTAssertEqual(try directory.move(
                entryID: entryID, from: sourceID, to: .existing(targetID), emptyPolicy: .archive
            ), targetID)
            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.map(\.id), [targetID])
            XCTAssertEqual(reopened.entries.map(\.deviceID), [targetID, targetID])
        }
    }

    func testAppearancePersistsNormalizedValuesAndRejectsInvalidUpdates() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let original = airPlay("TV", host: "tv.local", id: "01")
            try directory.save(original, nickname: "客厅")
            let profile = try XCTUnwrap(directory.profiles.first)
            let appearance = DeviceAppearance(icon: "  tv  ", colorHex: "#0bf", emoji: " 👩🏽‍💻 ")
            let expected = DeviceAppearance(icon: "tv", colorHex: "#00BBFF", emoji: "👩🏽‍💻")

            try directory.setAppearance(appearance, for: profile.id)
            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.first?.appearance, expected)
            XCTAssertEqual(reopened.profiles.first?.nickname, profile.nickname)
            XCTAssertEqual(reopened.profiles.first?.createdAt, profile.createdAt)
            XCTAssertEqual(reopened.entries, directory.entries)

            let before = try storedRevision(at: file)
            try directory.setAppearance(expected, for: profile.id)
            XCTAssertThrowsError(try directory.setAppearance(.init(icon: "", colorHex: "#123456"), for: profile.id)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .invalidAppearanceIcon)
            }
            XCTAssertThrowsError(try directory.setAppearance(.init(icon: "tv", colorHex: "#ZZZ"), for: profile.id)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .invalidAppearanceColor)
            }
            for invalidGlyph in ["客厅", "\u{200D}", "\u{2800}", "\u{0000}", "\t"] {
                XCTAssertThrowsError(try directory.setAppearance(
                    .init(icon: "tv", colorHex: "#123456", emoji: invalidGlyph), for: profile.id
                )) {
                    XCTAssertEqual($0 as? DeviceDirectoryError, .invalidAppearanceEmoji)
                }
            }
            XCTAssertEqual(try storedRevision(at: file), before)
            XCTAssertEqual(directory.profiles.first?.appearance, expected)
            XCTAssertEqual(directory.lifecycleEvents, reopened.lifecycleEvents)

            try directory.setAppearance(.init(icon: "tv", colorHex: "#00BBFF", emoji: " 客 "), for: profile.id)
            XCTAssertEqual(try DeviceDirectory(fileURL: file).profiles.first?.appearance?.emoji, "客")
            try directory.setAppearance(.init(icon: "tv", colorHex: "#00BBFF", emoji: " "), for: profile.id)
            XCTAssertNil(try DeviceDirectory(fileURL: file).profiles.first?.appearance?.emoji)
        }
    }

    func testNewProfilesPersistReportedNameOrHostAsFallback() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            try directory.save(airPlay("  客厅电视  ", host: "tv.local", id: "01"), nickname: "我的电视")
            try directory.save(airPlay(" \n ", host: "  other.local  ", id: "02"), nickname: nil)
            try directory.save(airPlay("", host: nil, id: nil), nickname: nil)

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.map(\.fallbackName), ["客厅电视", "other.local", nil])
            XCTAssertEqual(reopened.profiles.map(\.nickname), ["我的电视", nil, nil])
        }
    }

    func testLegacyProfilesKeepTheLastObservedNameWhenTheirLastEntryMoves() throws {
        try withDirectory { file in
            let sourceID = UUID()
            let alreadyEmptyID = UUID()
            let original = airPlay("Original name", host: "receiver.local", id: "01")
            let entry = DeviceServiceEntry(id: UUID(), deviceID: sourceID, observation: original)
            let legacyEntry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))
            let legacy: [String: Any] = [
                "version": 1,
                "profiles": [
                    ["id": sourceID.uuidString, "nickname": "我的电视", "createdAt": 1],
                    ["id": alreadyEmptyID.uuidString, "createdAt": 1]
                ],
                "entries": [legacyEntry]
            ]
            let legacyData = try JSONSerialization.data(withJSONObject: legacy)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try legacyData.write(to: file)

            var directory = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(directory.profiles.map(\.fallbackName), [nil, nil])
            XCTAssertTrue(directory.profiles.allSatisfy { $0.appearance == nil })
            XCTAssertNil(directory.entries.first?.addedSource)
            XCTAssertTrue(directory.lifecycleEvents.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), legacyData)
            let latest = airPlay("Latest name", host: "receiver.local", id: "01", time: 2)
            XCTAssertEqual(try directory.ingest([latest]), [.matched(entryID: entry.id)])
            try directory.move(entryID: entry.id, from: sourceID, to: .newProfile(nickname: "新设备"), emptyPolicy: .keep)

            let reopened = try DeviceDirectory(fileURL: file)
            let source = try XCTUnwrap(reopened.profiles.first { $0.id == sourceID })
            XCTAssertEqual(source.nickname, "我的电视")
            XCTAssertEqual(source.fallbackName, "Latest name")
            XCTAssertTrue(reopened.entries.filter { $0.deviceID == sourceID }.isEmpty)
            XCTAssertNil(reopened.entries.first?.addedSource)
            let alreadyEmpty = try XCTUnwrap(reopened.profiles.first { $0.id == alreadyEmptyID })
            XCTAssertNil(alreadyEmpty.fallbackName)
        }
    }

    func testMoveRejectsMissingEntryMissingTargetAndStaleOwnerWithoutWriting() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let entryID = try directory.save(airPlay("TV", host: "receiver.local", id: "01"), nickname: nil)
            let sourceID = try XCTUnwrap(directory.profiles.first?.id)
            try directory.move(entryID: entryID, from: sourceID, to: .newProfile(nickname: "新设备"), emptyPolicy: .keep)
            let currentID = try XCTUnwrap(directory.entries.first?.deviceID)
            let expected = try storedRevision(at: file)

            XCTAssertThrowsError(try directory.move(entryID: UUID(), from: currentID, to: .existing(sourceID))) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .entryNotFound)
            }
            XCTAssertThrowsError(try directory.move(entryID: entryID, from: currentID, to: .existing(UUID()))) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .deviceNotFound)
            }
            XCTAssertThrowsError(try directory.move(entryID: entryID, from: sourceID, to: .newProfile(nickname: "过期"))) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .staleOwnership)
            }
            XCTAssertEqual(try storedRevision(at: file), expected)
            XCTAssertEqual(directory.profiles.count, 2)
            XCTAssertEqual(directory.entries.first?.deviceID, currentID)
        }
    }

    func testDeleteProfileKeepsAnEntryMovedToAnotherSameNamedProfile() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let moved = airPlay("TV", host: "first.local", id: "01")
            let movedID = try directory.save(moved, nickname: "客厅")
            let sourceID = try XCTUnwrap(directory.profiles.first?.id)
            let removed = ssh(host: "nas.local", fingerprints: ["onlyHere"])
            let removedID = try directory.associate(removed, with: sourceID)
            let targetEntryID = try directory.save(airPlay("TV", host: "second.local", id: "02"), nickname: "客厅")
            let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
            try directory.move(entryID: movedID, from: sourceID, to: .existing(targetID))

            try directory.deleteProfile(sourceID)

            var reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles.map(\.id), [targetID])
            XCTAssertEqual(reopened.entries.map(\.id), [movedID, targetEntryID])
            XCTAssertEqual(reopened.entries.map(\.deviceID), [targetID, targetID])
            XCTAssertFalse(reopened.entries.contains { $0.id == removedID })
            XCTAssertEqual(reopened.match(moved), .matched(entryID: movedID))
            XCTAssertEqual(reopened.match(removed), .nearby(removed))
            XCTAssertThrowsError(try reopened.deleteProfile(sourceID)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .deviceNotFound)
            }
        }
    }

    func testDeleteProfileRemovesOnlyItsCandidateIDsFromPersistedSSHReviews() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let oldID = try directory.save(ssh(host: "first.local", fingerprints: ["first"]), nickname: nil)
            let sourceID = try XCTUnwrap(directory.entries.first?.deviceID)
            let onlyCandidateID = try directory.associate(ssh(host: "third.local", fingerprints: ["third"]), with: sourceID)
            let survivor = ssh(host: "second.local", fingerprints: ["second"])
            let survivorID = try directory.save(survivor, nickname: nil)
            let sharedConflict = ssh(host: "first.local", fingerprints: ["second"], time: 2)
            let singleConflict = ssh(host: "third.local", fingerprints: ["changed"], time: 2)
            XCTAssertEqual(try directory.ingest([sharedConflict, singleConflict]), [
                .needsConfirmation(
                    observation: sharedConflict, candidateEntryIDs: [oldID, survivorID], reason: .conflictingEvidence
                ),
                .needsConfirmation(
                    observation: singleConflict, candidateEntryIDs: [onlyCandidateID], reason: .conflictingEvidence
                )
            ])

            try directory.deleteProfile(sourceID)

            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.entries.map(\.id), [survivorID])
            XCTAssertEqual(reopened.entries.first?.observation, survivor)
            XCTAssertEqual(reopened.pendingSSHReviewMatches, [
                .needsConfirmation(
                    observation: sharedConflict, candidateEntryIDs: [survivorID], reason: .conflictingEvidence
                )
            ])
        }
    }

    func testFailedWriteDoesNotPartiallyChangeMemoryOrDatabase() throws {
        try withDirectory { file in
            let database = try AppDatabase.open(environment: StorageEnvironment(rootDirectory: file.deletingLastPathComponent()))
            var directory = try DeviceDirectory(database: database, legacyFileURL: file)
            let entryID = try directory.save(ssh(host: "nas.local", fingerprints: ["original"]), nickname: "原备注")
            let deviceID = try XCTUnwrap(directory.profiles.first?.id)
            let review = try directory.ingest([ssh(host: "nas.local", fingerprints: ["changed"], time: 2)])
            let revision = try storedRevision(at: file)
            try database.connection.execute(
                """
                CREATE TRIGGER reject_device_lifecycle_write BEFORE INSERT ON device_lifecycle_events
                BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END;
                """
            )

            let events = directory.lifecycleEvents
            XCTAssertThrowsError(try directory.move(entryID: entryID, from: deviceID, to: .existing(deviceID))) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .sameOwnershipDestination)
            }
            XCTAssertThrowsError(try directory.move(
                entryID: entryID, from: deviceID, to: .newProfile(nickname: "新设备"), emptyPolicy: .archive
            )) {
                XCTAssertNil($0 as? DeviceDirectoryError)
            }
            XCTAssertThrowsError(try directory.rename(deviceID, nickname: "新备注"))
            XCTAssertThrowsError(try directory.setAppearance(.init(icon: "tv", colorHex: "#334455"), for: deviceID))
            XCTAssertThrowsError(try directory.deleteProfile(deviceID))
            XCTAssertEqual(directory.profiles.count, 1)
            XCTAssertEqual(directory.profiles.first?.nickname, "原备注")
            XCTAssertNil(directory.profiles.first?.appearance)
            XCTAssertEqual(directory.lifecycleEvents, events)
            XCTAssertEqual(directory.pendingSSHReviewMatches, review)
            XCTAssertEqual(try storedRevision(at: file), revision)
            let previous = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(previous.profiles, directory.profiles)
            XCTAssertEqual(previous.entries, directory.entries)
            XCTAssertEqual(previous.entries.first?.deviceID, deviceID)
            XCTAssertEqual(previous.pendingSSHReviewMatches, review)
            XCTAssertEqual(previous.lifecycleEvents, events)
        }
    }

    func testMalformedDirectoryIsPreservedOnLoad() throws {
        try withDirectory { file in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let corruptData = Data("unreadable".utf8)
            try corruptData.write(to: file)
            XCTAssertThrowsError(try DeviceDirectory(fileURL: file)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .invalidDirectory)
            }
            XCTAssertEqual(try Data(contentsOf: file), corruptData)
            XCTAssertNil(try storedRevision(at: file))

            let repaired = try writeLegacyFixture(at: file)
            let imported = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(imported.entries, repaired.entries)
        }
    }

    func testExistingSharedV17DatabaseImportsLegacyDirectoryOnce() throws {
        try withDirectory { file in
            let fixture = try writeLegacyFixture(at: file)
            let originalData = try Data(contentsOf: file)
            let root = file.deletingLastPathComponent().deletingLastPathComponent()
            let environment = StorageEnvironment(rootDirectory: root)
            let oldDatabase = try AppDatabase.open(environment: environment)
            try oldDatabase.connection.execute(
                """
                INSERT INTO clipboard_sidecar_cleanup (relative_path, enqueued_at) VALUES ('fixture', 1);
                DROP TABLE device_service_entries;
                DROP TABLE device_profiles;
                DROP TABLE device_ssh_reviews;
                DROP TABLE device_lifecycle_events;
                DROP TABLE device_directory_state;
                """
            )
            oldDatabase.close()

            let database = try AppDatabase.open(environment: environment)
            var imported = try DeviceDirectory(database: database)
            XCTAssertEqual(try database.userVersion(), 17)
            XCTAssertEqual(try database.connection.firstString("SELECT relative_path FROM clipboard_sidecar_cleanup"), "fixture")
            XCTAssertEqual(try database.connection.firstInt("SELECT COUNT(*) FROM device_profiles"), fixture.profiles.count)
            XCTAssertEqual(imported.profiles, fixture.profiles)
            XCTAssertEqual(imported.entries, fixture.entries)
            XCTAssertEqual(imported.pendingSSHReviews, fixture.sshReviews.map(\.observation))
            XCTAssertEqual(imported.pendingSSHReviewMatches, fixture.sshReviews.map {
                .needsConfirmation(observation: $0.observation, candidateEntryIDs: $0.candidateEntryIDs, reason: .conflictingEvidence)
            })
            XCTAssertEqual(imported.lifecycleEvents, fixture.lifecycleEvents)

            for profile in fixture.profiles {
                try imported.deleteProfile(profile.id)
            }
            let reopened = try DeviceDirectory(database: AppDatabase.open(environment: environment))
            XCTAssertTrue(reopened.profiles.isEmpty)
            XCTAssertTrue(reopened.entries.isEmpty)
            XCTAssertTrue(reopened.pendingSSHReviewMatches.isEmpty)
            XCTAssertEqual(reopened.lifecycleEvents, imported.lifecycleEvents)
            XCTAssertEqual(try Data(contentsOf: file), originalData)
        }
    }

    func testInterruptedLegacyImportRollsBackAllRecordsAndCanRetry() throws {
        try withDirectory { file in
            let fixture = try writeLegacyFixture(at: file)
            let originalData = try Data(contentsOf: file)
            let database = try AppDatabase.open(environment: StorageEnvironment(rootDirectory: file.deletingLastPathComponent()))
            try database.connection.execute(
                """
                CREATE TRIGGER reject_import BEFORE INSERT ON device_lifecycle_events
                BEGIN SELECT RAISE(ABORT, 'fixture import failure'); END;
                """
            )

            XCTAssertThrowsError(try DeviceDirectory(database: database, legacyFileURL: file))
            for table in ["device_profiles", "device_service_entries", "device_ssh_reviews", "device_lifecycle_events", "device_directory_state"] {
                XCTAssertEqual(try database.connection.firstInt("SELECT COUNT(*) FROM \(table)"), 0, table)
            }
            XCTAssertEqual(try Data(contentsOf: file), originalData)

            try database.connection.execute("DROP TRIGGER reject_import")
            let retried = try DeviceDirectory(database: database, legacyFileURL: file)
            XCTAssertEqual(retried.profiles, fixture.profiles)
            XCTAssertEqual(retried.entries, fixture.entries)
            XCTAssertEqual(retried.pendingSSHReviews, fixture.sshReviews.map(\.observation))
            XCTAssertEqual(retried.lifecycleEvents, fixture.lifecycleEvents)
        }
    }

    func testStaleDirectoryCannotOverwriteAnotherConnection() throws {
        try withDirectory { file in
            var directory = try DeviceDirectory(fileURL: file)
            let entry = try directory.saveEntry(ssh(host: "nas.local", fingerprints: ["key"]), nickname: "Original")
            var stale = try DeviceDirectory(fileURL: file)
            try directory.rename(entry.deviceID, nickname: "Current")

            XCTAssertThrowsError(try stale.deleteProfile(entry.deviceID)) {
                XCTAssertEqual($0 as? DeviceDirectoryError, .storageChanged)
            }
            XCTAssertEqual(stale.profiles.first?.nickname, "Original")
            let reopened = try DeviceDirectory(fileURL: file)
            XCTAssertEqual(reopened.profiles, directory.profiles)
            XCTAssertEqual(reopened.entries, [entry])
            XCTAssertEqual(reopened.lifecycleEvents, directory.lifecycleEvents)
        }
    }

    private struct LegacyFixture: Encodable {
        struct Review: Encodable {
            let observation: DeviceObservation
            let candidateEntryIDs: [UUID]
        }

        let version = 1
        let profiles: [DeviceProfile]
        let entries: [DeviceServiceEntry]
        let sshReviews: [Review]
        let lifecycleEvents: [DeviceLifecycleEvent]
    }

    private func writeLegacyFixture(at file: URL) throws -> LegacyFixture {
        let created = Date(timeIntervalSinceReferenceDate: 10)
        let nas = DeviceProfile(
            id: UUID(), nickname: "NAS", createdAt: created, fallbackName: "Storage",
            appearance: .init(icon: "externaldrive", colorHex: "#004400", emoji: "碟")
        )
        let spare = DeviceProfile(id: UUID(), nickname: "备用", createdAt: created)
        let movedEntry = DeviceServiceEntry(
            id: UUID(), deviceID: nas.id, observation: ssh(host: "nas.local", fingerprints: ["original"]), addedSource: "manual"
        )
        let otherEntry = DeviceServiceEntry(id: UUID(), deviceID: nas.id, observation: airPlay("TV", host: "tv.local", id: "01"))
        let change = ssh(host: "nas.local", fingerprints: ["changed"], time: 20)
        let archivedID = UUID()
        let transactionID = UUID()
        let fixture = LegacyFixture(
            profiles: [nas, spare], entries: [movedEntry, otherEntry],
            sshReviews: [.init(observation: change, candidateEntryIDs: [movedEntry.id])],
            lifecycleEvents: [
                .init(.moved, transactionID: transactionID, recordedAt: created,
                      sourceProfileID: archivedID, targetProfileID: nas.id, entryIDs: [movedEntry.id], emptyPolicy: .archive),
                .init(.archived, transactionID: transactionID, recordedAt: created,
                      sourceProfileID: archivedID, targetProfileID: nas.id, entryIDs: [movedEntry.id], emptyPolicy: .archive),
            ]
        )
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(fixture).write(to: file, options: .atomic)
        return fixture
    }

    private func withDirectory(_ test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root.appendingPathComponent("Devices/Directory.json"))
    }

    private func storedRevision(at file: URL) throws -> Int? {
        let database = try AppDatabase.open(environment: StorageEnvironment(rootDirectory: file.deletingLastPathComponent()))
        return try database.connection.firstInt("SELECT revision FROM device_directory_state WHERE id = 1")
    }

    private func airPlay(
        _ name: String, host: String?, id: String?, model: String? = nil,
        instance: String? = nil, source: String? = nil, time: TimeInterval = 1
    ) -> DeviceObservation {
        DeviceObservation(
            kind: .airplay, name: name, host: host, port: host.map { _ in 7000 }, model: model,
            evidence: id.map { [DeviceIdentityEvidence(kind: "airplay.deviceid", value: $0)] } ?? [],
            source: source ?? localAirPlay, observedAt: Date(timeIntervalSinceReferenceDate: time),
            discoveryInstance: instance
        )
    }

    private func ssh(
        host: String, fingerprints: [String], source: String = "manual",
        port: Int = 22, time: TimeInterval = 1
    ) -> DeviceObservation {
        let algorithms = ["ssh.ssh-ed25519", "ssh.ecdsa-sha2-nistp256"]
        return DeviceObservation(
            kind: .ssh, name: host, host: host, port: port, model: nil,
            evidence: zip(algorithms, fingerprints).map {
                DeviceIdentityEvidence(kind: $0.0, value: "SHA256:" + $0.1)
            },
            source: source, observedAt: Date(timeIntervalSinceReferenceDate: time)
        )
    }
}
