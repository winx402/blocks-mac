import Darwin
import XCTest
@testable import Blocks

@MainActor
final class DeviceManagementModelTests: XCTestCase {
    private func isolatedURL() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path.appendingPathComponent("devices.json")
    }

    private func airplay(_ name: String, deviceID: String, host: String) -> DeviceObservation {
        .init(kind: .airplay, name: name, host: host, port: 7000, model: "Macmini9,1",
              evidence: [.init(kind: "airplay.deviceid", value: deviceID)], source: "bonjour:_airplay._tcp/local.", observedAt: Date())
    }

    private func discoveredSSH(_ name: String, host: String?, port: Int = 22, key: String? = nil) -> DeviceObservation {
        .init(kind: .ssh, name: name, host: host, port: port, model: nil,
              evidence: key.map { [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + $0)] } ?? [],
              source: "bonjour:_ssh._tcp/local.", observedAt: Date())
    }

    func testNearbyGroupsPreserveTheOriginalChoiceAndStayStableAcrossScans() async throws {
        let receiver = airplay("Studio", deviceID: "01", host: "Studio.local.")
        let ssh = discoveredSSH("Studio", host: "studio.local")
        var seen = [receiver, ssh, airplay("Attic", deviceID: "02", host: "attic.local")]
        let model = DeviceManagementModel(fileURL: try isolatedURL(), scan: {
            .init(observations: seen, issues: [], completedKinds: [.airplay, .ssh])
        }, probeEntry: { _ in
            XCTFail("Grouping nearby services should not probe SSH")
            throw CancellationError()
        })

        await model.refresh()
        let first = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertEqual(first.addable.map(\.name), ["Attic", "Studio"])
        XCTAssertTrue(first.saved.isEmpty)
        XCTAssertTrue(first.needsReview.isEmpty)
        let group = try XCTUnwrap(first.addable.last)
        XCTAssertEqual(group.candidates.map(\.observation), [receiver, ssh])
        XCTAssertFalse(group.showsAddress)
        XCTAssertEqual(Set(group.candidates.map(\.id)), Set(model.candidates.filter { $0.observation.name == "Studio" }.map(\.id)))
        XCTAssertTrue(model.entries.isEmpty)

        seen.reverse()
        await model.refresh()
        let rescanned = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertEqual(rescanned.addable.map(\.id), first.addable.map(\.id))
        let choice = try XCTUnwrap(rescanned.addable.last?.candidates.first)
        let profileID = try model.save(choice, nickname: nil)
        XCTAssertEqual(model.entries.map(\.observation), [receiver])
        let saved = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertEqual(saved.saved.map(\.id), [profileID])
        XCTAssertEqual(saved.saved.first?.available.map(\.observation), [ssh])
        XCTAssertEqual(saved.addable.map(\.name), ["Attic"])
        XCTAssertEqual(model.entries.map(\.observation), [receiver])
    }

    func testNearbyShowsAnUnverifiedSSHAdvertisementUnderItsSavedManualAddress() async throws {
        let url = try isolatedURL()
        let receiver = airplay("home", deviceID: "01", host: "home.local.")
        let knownSSH = ssh("HOME.LOCAL.", fingerprint: "known")
        let advertisedSSH = discoveredSSH("home", host: "home.local")
        let otherPort = discoveredSSH("home", host: "home.local.", port: 2222)
        let otherHost = discoveredSSH("home", host: "neighbor.local")
        var directory = try DeviceDirectory(fileURL: url)
        let profile = try directory.saveEntry(receiver, nickname: "Home")
        let sshID = try directory.associate(knownSSH, with: profile.deviceID)
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [receiver, advertisedSSH, otherPort, otherHost], issues: [],
                  completedKinds: [.airplay, .ssh])
        }, probeEntry: { _ in
            XCTFail("Displaying a saved address should not probe SSH")
            throw CancellationError()
        })

        await model.refresh()
        XCTAssertEqual(model.matchedEntryIDs, [profile.id])
        let results = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        let saved = try XCTUnwrap(results.saved.first)
        XCTAssertEqual(results.saved.map(\.id), [profile.deviceID])
        XCTAssertEqual(saved.entries.map(\.id), [profile.id, sshID])
        XCTAssertNotEqual(model.activity(for: saved.entries).kind, .needsReview)
        XCTAssertTrue(saved.available.isEmpty)
        XCTAssertTrue(results.needsReview.isEmpty)
        XCTAssertEqual(Set(results.addable.flatMap(\.candidates).map(\.observation)), [otherPort, otherHost])
        XCTAssertEqual(model.entries.first { $0.id == sshID }?.observation, knownSSH)
        XCTAssertEqual(DeviceManagementModel(fileURL: url).entries, model.entries)
    }

    func testNearbyPreservesAmbiguityWhenTwoProfilesOwnTheSameSSHAddress() async throws {
        let url = try isolatedURL()
        let first = ssh("Shared.local.", fingerprint: "first")
        let second = ssh("shared.local", fingerprint: "second")
        let advertised = discoveredSSH("Shared", host: "shared.local")
        var directory = try DeviceDirectory(fileURL: url)
        let firstID = try directory.save(first, nickname: "First")
        let secondID = try directory.save(second, nickname: "Second")
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [advertised], issues: [], completedKinds: [.airplay, .ssh])
        })

        await model.refresh()
        let results = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertTrue(results.saved.isEmpty)
        XCTAssertTrue(results.addable.isEmpty)
        let review = try XCTUnwrap(results.needsReview.first?.candidates.first)
        XCTAssertEqual(review.observation, advertised)
        XCTAssertEqual(Set(review.candidateEntryIDs), [firstID, secondID])
        XCTAssertEqual(model.entries.map(\.observation), [first, second])
    }

    func testAvailableConnectionsUsePureScanMatchesWithoutIncludingOtherProfilesOrReviewCandidates() async throws {
        let url = try isolatedURL()
        let receiver = airplay("Studio", deviceID: "01", host: "old.local")
        let otherReceiver = airplay("Studio", deviceID: "02", host: "other.local")
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(receiver, nickname: "Renamed")
        try directory.save(otherReceiver, nickname: "Studio")
        let rediscovered = airplay("Studio", deviceID: "01", host: "Studio.local.")
        let ssh = discoveredSSH("Studio", host: "studio.local")
        let otherSSH = discoveredSSH("Studio", host: "other.local")
        let staleSSH = discoveredSSH("Studio", host: "old.local")
        let unresolved = discoveredSSH("Studio", host: nil)
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [rediscovered, ssh, otherSSH, staleSSH, unresolved], issues: [],
                  completedKinds: [.airplay, .ssh])
        }, probeEntry: { _ in
            XCTFail("Listing available connections should not probe SSH")
            throw CancellationError()
        })

        let observations = try await model.discoverConnections()
        XCTAssertEqual(observations.first { $0.observation == rediscovered }?.matchedEntryID, entry.id)
        let sshCandidate = try XCTUnwrap(observations.first { $0.observation == ssh })
        let available = model.availableConnections(for: entry.deviceID, from: observations)
        XCTAssertEqual(available.map(\.id), [sshCandidate.id])
        XCTAssertEqual(model.entries.first?.observation, receiver)
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertTrue(model.matchedEntryIDs.isEmpty)

        let competingSSH = discoveredSSH("Studio", host: "studio.local.", port: 2222)
        XCTAssertTrue(model.availableConnections(
            for: entry.deviceID, from: observations + [.init(competingSSH, match: .nearby(competingSSH))]
        ).isEmpty)
        let conflicting = DeviceCandidate(ssh, match: .needsConfirmation(
            observation: ssh, candidateEntryIDs: [], reason: .conflictingEvidence
        ))
        XCTAssertTrue(model.availableConnections(for: entry.deviceID, from: observations + [conflicting]).isEmpty)
        let competingMatch = DeviceCandidate(receiver, match: .matched(entryID: entry.id))
        XCTAssertTrue(model.availableConnections(for: entry.deviceID, from: observations + [competingMatch]).isEmpty)
    }

    func testNearbyDoesNotFoldCompetingAirPlayIdentitiesAtTheSameAddress() async throws {
        let url = try isolatedURL()
        let receiver = airplay("Saved", deviceID: "01", host: "studio.local")
        let replacement = airplay("Renamed", deviceID: "02", host: "studio.local.")
        var directory = try DeviceDirectory(fileURL: url)
        try directory.save(receiver, nickname: nil)
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [replacement], issues: [], completedKinds: [.airplay, .ssh])
        })

        await model.refresh()
        let results = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertTrue(results.saved.isEmpty)
        XCTAssertEqual(results.addable.flatMap(\.candidates).map(\.observation), [replacement])
        XCTAssertEqual(model.entries.map(\.observation), [receiver])
    }

    func testNearbyGroupsKeepUnresolvedNamesAndCompetingEndpointsSeparate() async throws {
        let sameInstance = "multi-port-airplay"
        func airplayAtPort(_ port: Int) -> DeviceObservation {
            .init(kind: .airplay, name: "Multiport", host: "multiport.local", port: port, model: nil,
                  evidence: [.init(kind: "airplay.deviceid", value: "03")], source: "bonjour:_airplay._tcp/local.",
                  observedAt: Date(), discoveryInstance: sameInstance)
        }
        let observations = [
            airplay("Different host", deviceID: "01", host: "one.local"),
            discoveredSSH("Different host", host: "two.local"),
            airplay("Different name", deviceID: "02", host: "shared.local"),
            discoveredSSH("Other name", host: "shared.local"),
            airplayAtPort(7000), airplayAtPort(7001), discoveredSSH("Multiport", host: "multiport.local"),
            airplay("Unresolved", deviceID: "04", host: "."), discoveredSSH("Unresolved", host: nil),
            airplay(" ", deviceID: "05", host: "unnamed.local"), discoveredSSH(" ", host: "unnamed.local")
        ]
        var seen = observations
        let model = DeviceManagementModel(fileURL: try isolatedURL(), scan: {
            .init(observations: seen, issues: [], completedKinds: [.airplay, .ssh])
        })

        await model.refresh()
        let rows = model.nearbyResults(matchedEntryIDs: []).addable
        XCTAssertEqual(rows.count, observations.count)
        XCTAssertTrue(rows.allSatisfy { $0.candidates.count == 1 })
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(Set(rows.flatMap(\.candidates).map(\.observation)), Set(observations))
        let multiportRows = rows.filter { $0.name == "Multiport" }
        XCTAssertEqual(multiportRows.filter(\.showsAddress).count, 2)
        XCTAssertEqual(multiportRows.first { !$0.showsAddress }?.candidates.first?.observation.kind, .ssh)

        seen.reverse()
        await model.refresh()
        XCTAssertEqual(model.nearbyResults(matchedEntryIDs: []).addable.map(\.id), rows.map(\.id))
    }

    func testNearbySectionsKeepSeparateSavedProfilesAndShowHistoricalReviewOffline() async throws {
        let url = try isolatedURL()
        let savedReceiver = airplay("Studio TV", deviceID: "01", host: "studio.local")
        let sameNameSaved = airplay("Studio", deviceID: "02", host: "studio-2.local")
        let newReceiver = airplay("studio", deviceID: "03", host: "studio-3.local")
        let savedSSH = discoveredSSH("Studio Shell", host: "studio.local", key: "studio")
        let archivedSSH = discoveredSSH("Offline", host: "offline.local", key: "old")
        let replacementSSH = discoveredSSH("Offline", host: "offline.local", key: "new")
        let conflictingReceiver = DeviceObservation(
            kind: .airplay, name: "Ambiguous", host: "ambiguous.local", port: 7000, model: nil,
            evidence: ["04", "05"].map { .init(kind: "airplay.deviceid", value: $0) },
            source: savedReceiver.source, observedAt: Date()
        )
        let otherReceiver = airplay("Ambiguous", deviceID: "06", host: "ambiguous.local")
        let otherSSH = discoveredSSH("Ambiguous", host: "ambiguous.local")
        var directory = try DeviceDirectory(fileURL: url)
        let first = try directory.saveEntry(savedReceiver, nickname: "Studio")
        let second = try directory.saveEntry(sameNameSaved, nickname: "Studio")
        let sshID = try directory.associate(savedSSH, with: first.deviceID)
        try directory.associate(airplay("Unseen", deviceID: "07", host: "unseen.local"), with: first.deviceID)
        let reviewedEntryID = try directory.save(archivedSSH, nickname: nil)
        _ = try directory.ingest([replacementSSH])

        var seen = [savedReceiver, sameNameSaved, newReceiver, savedSSH, conflictingReceiver, otherReceiver, otherSSH]
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: seen, issues: [], completedKinds: [.airplay, .ssh])
        })
        await model.refresh()
        let results = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertEqual(Set(results.saved.map(\.id)), [first.deviceID, second.deviceID])
        let firstGroup = try XCTUnwrap(results.saved.first { $0.id == first.deviceID })
        XCTAssertEqual(firstGroup.name, "Studio")
        XCTAssertEqual(firstGroup.profile.id, first.deviceID)
        XCTAssertEqual(firstGroup.entries.map(\.id), [first.id, sshID])
        XCTAssertTrue(results.saved.allSatisfy(\.showsAddress))
        let addable = try XCTUnwrap(results.addable.first { $0.name == "studio" })
        XCTAssertEqual(addable.candidates.map(\.observation), [newReceiver])
        XCTAssertTrue(addable.showsAddress)
        XCTAssertEqual(results.addable.filter { $0.name == "Ambiguous" }.count, 2)
        XCTAssertEqual(results.needsReview.count, 2)
        XCTAssertEqual(results.needsReview.first?.candidates.first?.observation, conflictingReceiver)
        let historical = try XCTUnwrap(results.needsReview.last?.candidates.first)
        XCTAssertTrue(historical.isHistoricalReview)
        XCTAssertEqual(historical.candidateEntryIDs, [reviewedEntryID])

        seen = []
        await model.refresh()
        let offline = model.nearbyResults(matchedEntryIDs: model.matchedEntryIDs)
        XCTAssertTrue(offline.addable.isEmpty)
        XCTAssertTrue(offline.saved.isEmpty)
        XCTAssertEqual(offline.needsReview.map(\.id), results.needsReview.suffix(1).map(\.id))
        XCTAssertEqual(offline.needsReview.first?.candidates.first?.id, historical.id)
    }

    func testDiscoverySaveRenameRediscoverAndReload() async throws {
        let url = try isolatedURL()
        var seen = [airplay("home / Mi TV", deviceID: "01", host: "first.local"),
                    airplay("主卧的小米电视", deviceID: "02", host: "second.local")]
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: seen, issues: [], completedKinds: [.airplay, .ssh])
        })
        await model.refresh()
        XCTAssertEqual(model.scanState, .complete)
        XCTAssertEqual(model.candidates.count, 2)
        XCTAssertTrue(model.profiles.isEmpty)
        let first = try XCTUnwrap(model.candidates.first { $0.observation.name == "home / Mi TV" })
        let id = try model.save(first, nickname: "客厅")
        XCTAssertEqual(model.profiles.first?.id, id)
        try model.rename(id, nickname: "客厅电视")
        let second = try XCTUnwrap(model.candidates.first)
        XCTAssertEqual(try model.associate(second, with: id), id)
        seen[0] = airplay("New name", deviceID: "01", host: "new.local")
        await model.refresh()
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertEqual(model.matchedEntryIDs, Set(model.entries.map(\.id)))
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertEqual(reopened.profiles.first?.id, id)
        XCTAssertEqual(reopened.profiles.first?.nickname, "客厅电视")
        XCTAssertEqual(reopened.entries.first?.observation.host, "new.local")
        XCTAssertEqual(reopened.entries.map(\.deviceID), [id, id])
        XCTAssertEqual(reopened.scanState, .idle)
    }

    func testOnlySelectedSSHIsCheckedAndKeyChangeWaitsForConfirmation() async throws {
        let url = try isolatedURL()
        func ssh(_ key: String?) -> DeviceObservation {
            .init(kind: .ssh, name: "office", host: "office.local", port: 2222, model: nil,
                  evidence: key.map { [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + $0)] } ?? [],
                  source: "bonjour:_ssh._tcp/local.", observedAt: Date(), discoveryInstance: "office/ssh")
        }
        var probes = 0
        var key = "first"
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [ssh(nil)], issues: [], completedKinds: [.airplay, .ssh])
        }, probeEntry: { _ in probes += 1; return ssh(key) })
        await model.refresh()
        XCTAssertEqual(probes, 0)
        var nearby = try XCTUnwrap(model.candidates.first)
        XCTAssertThrowsError(try model.save(nearby, nickname: nil))
        let prepared = try await model.prepare(nearby)
        try model.save(prepared, nickname: "工作机")
        let original = try XCTUnwrap(model.entries.first)
        key = "replacement"
        await model.refresh()
        nearby = try XCTUnwrap(model.candidates.first)
        XCTAssertEqual(probes, 1)
        let change = try await model.prepare(nearby)
        XCTAssertTrue(change.conflictingEvidence)
        XCTAssertEqual(model.entries.first, original)
        XCTAssertEqual(model.pendingReviews.count, 1)
        XCTAssertTrue(model.candidates.isEmpty)
        let offline = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [], issues: [], completedKinds: [.airplay, .ssh])
        })
        await offline.refresh()
        XCTAssertTrue(offline.candidates.isEmpty)
        XCTAssertTrue(offline.matchedEntryIDs.isEmpty)
        XCTAssertEqual(offline.pendingReviews.first?.observation.evidence, change.observation.evidence)
        let previousCheck = try XCTUnwrap(offline.pendingReviews.first)
        XCTAssertEqual(try offline.confirm(previousCheck, replacing: original.id), original.deviceID)
        XCTAssertTrue(offline.pendingReviews.isEmpty)
        XCTAssertTrue(offline.matchedEntryIDs.isEmpty)
        XCTAssertEqual(offline.entries.first?.id, original.id)
        XCTAssertEqual(offline.entries.first?.observation.evidence.first?.value, "SHA256:replacement")
        XCTAssertEqual(offline.profiles.first?.nickname, "工作机")
    }

    func testManualRecheckResolvesTheMatchingUnverifiedBroadcast() async throws {
        let url = try isolatedURL()
        func service(broadcast: Bool, verified: Bool) -> DeviceObservation {
            .init(kind: .ssh, name: broadcast ? "Workstation" : "office.local",
                  host: broadcast ? "Office.local." : "office.local", port: 22, model: nil,
                  evidence: verified ? [.init(kind: "ssh.ssh-ed25519", value: "SHA256:known")] : [],
                  source: broadcast ? "bonjour:_ssh._tcp/local." : "manual", observedAt: Date())
        }
        var directory = try DeviceDirectory(fileURL: url)
        let id = try directory.save(service(broadcast: true, verified: true), nickname: "Office")
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [service(broadcast: true, verified: false)], issues: [], completedKinds: [.airplay, .ssh])
        }, probeAddress: { _, _ in service(broadcast: false, verified: true) })
        await model.refresh()
        XCTAssertTrue(try XCTUnwrap(model.candidates.first).needsConfirmation)
        let verified = try await model.probeSSH(host: "office.local", port: 22)
        XCTAssertEqual(verified.matchedEntryID, id)
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertTrue(model.matchedEntryIDs.contains(id))
        XCTAssertEqual(model.entries.first?.observation.name, "Workstation")
    }

    func testMoveSavedEntryKeepsItsPendingReviewAndReloadsItsNewOwner() async throws {
        let url = try isolatedURL()
        func ssh(_ fingerprint: String, time: TimeInterval) -> DeviceObservation {
            .init(kind: .ssh, name: "NAS", host: "nas.local", port: 2222, model: nil,
                  evidence: [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + fingerprint)],
                  source: "manual", observedAt: Date(timeIntervalSinceReferenceDate: time))
        }
        let known = ssh("known", time: 1)
        let changed = ssh("changed", time: 2)
        var directory = try DeviceDirectory(fileURL: url)
        let entryID = try directory.save(known, nickname: "原设备")
        let sourceID = try XCTUnwrap(directory.profiles.first?.id)
        let targetEntryID = try directory.save(airplay("TV", deviceID: "01", host: "tv.local"), nickname: "客厅")
        let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
        _ = try directory.ingest([changed])

        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [], issues: [], completedKinds: [.airplay, .ssh])
        })
        await model.refresh()
        let reviewID = try XCTUnwrap(model.pendingReviews.first?.id)
        let appearance = DeviceAppearance(icon: "externaldrive", colorHex: "#0077BB", emoji: "💾")
        try model.setAppearance(appearance, for: sourceID)
        XCTAssertThrowsError(try model.move(entryID: entryID, from: sourceID, to: .existing(targetID))) {
            XCTAssertEqual($0 as? DeviceDirectoryError, .emptyProfilePolicyRequired)
        }
        XCTAssertEqual(model.entries.first?.deviceID, sourceID)
        XCTAssertEqual(model.pendingReviews.first?.id, reviewID)

        XCTAssertEqual(try model.move(
            entryID: entryID, from: sourceID, to: .existing(targetID), emptyPolicy: .keep
        ), targetID)
        XCTAssertTrue(model.entries.filter { $0.deviceID == sourceID }.isEmpty)
        XCTAssertEqual(model.entries.filter { $0.deviceID == targetID }.map(\.id), [entryID, targetEntryID])
        XCTAssertEqual(model.pendingReviews.first?.id, reviewID)
        XCTAssertTrue(model.matchedEntryIDs.isEmpty)

        let newOwnerID = try model.move(entryID: entryID, from: targetID, to: .newProfile(nickname: "工作机"))

        let reopened = DeviceManagementModel(fileURL: url)
        let moved = try XCTUnwrap(reopened.entries.first { $0.id == entryID })
        XCTAssertEqual(moved.deviceID, newOwnerID)
        XCTAssertNotEqual(moved.deviceID, targetID)
        XCTAssertEqual(moved.observation, known)
        XCTAssertEqual(moved.addedSource, known.source)
        XCTAssertEqual(reopened.profiles.first { $0.id == moved.deviceID }?.nickname, "工作机")
        XCTAssertEqual(reopened.profiles.first { $0.id == moved.deviceID }?.fallbackName, "NAS")
        XCTAssertEqual(reopened.profiles.first { $0.id == sourceID }?.nickname, "原设备")
        XCTAssertEqual(reopened.profiles.first { $0.id == sourceID }?.fallbackName, "NAS")
        XCTAssertEqual(reopened.profiles.first { $0.id == sourceID }?.appearance, appearance)
        try reopened.rename(sourceID, nickname: nil)
        let emptySource = try XCTUnwrap(reopened.profiles.first { $0.id == sourceID })
        XCTAssertEqual(reopened.displayName(for: emptySource), "NAS")
        let review = try XCTUnwrap(reopened.pendingReviews.first)
        XCTAssertEqual(review.id, reviewID)
        XCTAssertEqual(review.candidateEntryIDs, [entryID])
        XCTAssertEqual(review.observation, changed)
        try reopened.confirm(review, replacing: entryID)
        XCTAssertEqual(reopened.entries.first { $0.id == entryID }?.deviceID, moved.deviceID)
        XCTAssertTrue(reopened.pendingReviews.isEmpty)
    }

    func testDeleteProfileRetainsMovedEntryAndOtherCandidatesInAReview() async throws {
        let url = try isolatedURL()
        func ssh(host: String, fingerprint: String, time: TimeInterval = 1) -> DeviceObservation {
            .init(kind: .ssh, name: host, host: host, port: 22, model: nil,
                  evidence: [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + fingerprint)],
                  source: "manual", observedAt: Date(timeIntervalSinceReferenceDate: time))
        }
        var directory = try DeviceDirectory(fileURL: url)
        let removed = airplay("TV", deviceID: "01", host: "first-tv.local")
        let removedID = try directory.save(removed, nickname: "客厅")
        let sourceID = try XCTUnwrap(directory.profiles.first?.id)
        let moved = airplay("TV", deviceID: "02", host: "second-tv.local")
        let movedID = try directory.associate(moved, with: sourceID)
        let originalSSH = ssh(host: "first.local", fingerprint: "first")
        let removedSSHID = try directory.associate(originalSSH, with: sourceID)
        let survivor = ssh(host: "second.local", fingerprint: "second")
        let targetEntryID = try directory.save(survivor, nickname: "客厅")
        let targetID = try XCTUnwrap(directory.entries.first { $0.id == targetEntryID }?.deviceID)
        let conflict = ssh(host: "first.local", fingerprint: "second", time: 2)
        _ = try directory.ingest([conflict])

        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [removed, moved], issues: [], completedKinds: [.airplay, .ssh])
        })
        await model.refresh()
        XCTAssertEqual(model.matchedEntryIDs, [removedID, movedID])
        XCTAssertEqual(model.pendingReviews.first?.candidateEntryIDs, [removedSSHID, targetEntryID])
        try model.move(entryID: movedID, from: sourceID, to: .existing(targetID))

        try model.deleteProfile(sourceID)

        XCTAssertEqual(model.profiles.map(\.id), [targetID])
        XCTAssertEqual(model.entries.map(\.id), [movedID, targetEntryID])
        XCTAssertEqual(model.matchedEntryIDs, [movedID])
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertEqual(reopened.profiles, model.profiles)
        XCTAssertEqual(reopened.entries, model.entries)
        XCTAssertEqual(reopened.pendingReviews.count, 1)
        XCTAssertEqual(reopened.pendingReviews.first?.observation, conflict)
        XCTAssertEqual(reopened.pendingReviews.first?.candidateEntryIDs, [targetEntryID])
    }

    func testPartialAndCancelledScansDoNotReportDeviceAbsent() async throws {
        let url = try isolatedURL()
        var cancelled = false
        let model = DeviceManagementModel(fileURL: url, scan: {
            if cancelled { throw CancellationError() }
            return .init(observations: [], issues: ["permission"], completedKinds: [.ssh])
        })
        await model.refresh()
        XCTAssertEqual(model.scanState, .partial)
        XCTAssertEqual(model.issues, ["permission"])
        cancelled = true
        await model.refresh()
        XCTAssertEqual(model.scanState, .idle)
        XCTAssertTrue(model.issues.isEmpty)
    }

    func testDiscoveryActivityKeepsPositiveEvidenceFromAPartialScanAndScopesAbsenceToBonjour() async throws {
        let url = try isolatedURL()
        let first = airplay("TV", deviceID: "01", host: "tv.local")
        let second = airplay("Speaker", deviceID: "02", host: "speaker.local")
        let manual = ssh("server.local", fingerprint: "known")
        var directory = try DeviceDirectory(fileURL: url)
        let firstID = try directory.save(first, nickname: "TV")
        let secondID = try directory.save(second, nickname: "Speaker")
        let manualID = try directory.save(manual, nickname: "Server")
        let scans = ControlledDeviceOperation<DeviceDiscoveryResult>()
        let model = DeviceManagementModel(fileURL: url, scan: { try await scans.run() })
        let firstEntry = try XCTUnwrap(model.entries.first { $0.id == firstID })
        let secondEntry = try XCTUnwrap(model.entries.first { $0.id == secondID })
        let manualEntry = try XCTUnwrap(model.entries.first { $0.id == manualID })

        XCTAssertEqual(model.activity(for: []), DeviceActivity(.noAddresses))
        XCTAssertEqual(model.activity(for: [firstEntry]), DeviceActivity(.unchecked))
        let partial = Task { await model.refresh() }
        await scans.waitForStart(1)
        XCTAssertEqual(model.activity(for: [firstEntry]), DeviceActivity(.checking))
        XCTAssertEqual(model.activity(for: [manualEntry]), DeviceActivity(.unchecked))
        scans.finish(1, with: .success(.init(observations: [first], issues: ["SSH browse failed"], completedKinds: [.airplay])))
        await partial.value
        let seen = DeviceActivity(.seen, at: first.observedAt)
        XCTAssertEqual(model.activity(for: [firstEntry]), seen)
        XCTAssertEqual(model.activity(for: [secondEntry]).kind, .inconclusive)
        XCTAssertEqual(model.activity(for: [secondEntry, firstEntry]), seen)
        XCTAssertEqual(model.activity(for: [manualEntry]), DeviceActivity(.unchecked))

        let superseded = Task { await model.refresh() }
        await scans.waitForStart(2)
        let complete = Task { await model.refresh() }
        await scans.waitForStart(3)
        scans.finish(3, with: .success(.init(observations: [second], issues: [], completedKinds: [.airplay, .ssh])))
        await complete.value
        let absent = model.activity(for: [firstEntry])
        XCTAssertEqual(absent.kind, .notSeen)
        XCTAssertNotNil(absent.at)
        XCTAssertEqual(model.activity(for: [manualEntry]), DeviceActivity(.unchecked))
        let stale = airplay("Superseded TV", deviceID: "01", host: "tv.local")
        scans.finish(2, with: .success(.init(observations: [stale], issues: [], completedKinds: [.airplay, .ssh])))
        await superseded.value
        XCTAssertEqual(model.activity(for: [firstEntry]), absent)
        XCTAssertEqual(model.entries.first { $0.id == firstID }?.observation.name, "TV")

        let cancelled = Task { await model.refresh() }
        await scans.waitForStart(4)
        cancelled.cancel()
        scans.finish(4, with: .success(.init(observations: [stale], issues: [], completedKinds: [.airplay, .ssh])))
        await cancelled.value
        XCTAssertEqual(model.activity(for: [firstEntry]), absent)
    }

    func testReachabilityChecksSavedEndpointsAndAggregatesOnlyCurrentEvidence() async throws {
        let url = try isolatedURL()
        let open = airplay("TV", deviceID: "01", host: "tv.local.")
        let closed = airplay("Speaker", deviceID: "02", host: "speaker.local.")
        let unresolved = airplay("Desk", deviceID: "03", host: "desk.local.")
        let malformed = airplay("Invalid", deviceID: "04", host: "10.0.0.0/24")
        let nearby = airplay("Nearby", deviceID: "05", host: "nearby.local.")
        var directory = try DeviceDirectory(fileURL: url)
        for observation in [open, closed, unresolved, malformed] {
            _ = try directory.save(observation, nickname: nil)
        }
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [open, nearby], issues: [], completedKinds: [.airplay, .ssh])
        }, probeReachability: { host, port in
            XCTAssertEqual(port, 7000)
            switch host {
            case "tv.local.": return .reachable
            case "speaker.local.": return .unreachable
            case "desk.local.": return .unknown
            default:
                XCTFail("Unexpected endpoint: \(host):\(port)")
                return .unknown
            }
        })

        await model.refresh()
        let entries = model.entries
        XCTAssertEqual(entries.map(\.observation), [open, closed, unresolved, malformed])
        XCTAssertEqual(model.candidates.first?.observation, nearby)
        XCTAssertEqual(model.activity(for: [entries[0]]).kind, .seen)
        XCTAssertEqual(model.deviceStatus(for: entries), .init(.unknown))

        await model.checkReachability()
        let result = model.deviceStatus(for: entries)
        XCTAssertEqual(result.kind, .reachable)
        XCTAssertEqual(model.deviceStatus(for: [entries[1]]).kind, .unreachable)
        XCTAssertEqual(model.deviceStatus(for: [entries[1], entries[2]]).kind, .unknown)
        XCTAssertEqual(model.deviceStatus(for: [entries[1], entries[3]]).kind, .unknown)
        XCTAssertEqual(model.deviceStatus(for: [entries[3]]), .init(.unknown))
        XCTAssertEqual(model.deviceStatus(for: []), .init(.unknown))
        let checkedAt = try XCTUnwrap(result.at)
        XCTAssertEqual(model.deviceStatus(for: [entries[0]], now: checkedAt.addingTimeInterval(299)), result)
        XCTAssertEqual(model.deviceStatus(for: [entries[0]], now: checkedAt.addingTimeInterval(300)), .init(.unknown))
    }

    func testReachabilityDiscardsCancelledChecksAndEvidenceForChangedEndpoints() async throws {
        let url = try isolatedURL()
        let original = airplay("TV", deviceID: "01", host: "tv.local.")
        let replacement = airplay("TV", deviceID: "01", host: "new-tv.local.")
        var directory = try DeviceDirectory(fileURL: url)
        _ = try directory.save(original, nickname: nil)
        let probes = ControlledDeviceOperation<DeviceReachabilityKind>()
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [replacement], issues: [], completedKinds: [.airplay, .ssh])
        }, probeReachability: { _, _ in (try? await probes.run()) ?? .unknown })

        let initial = Task { await model.checkReachability() }
        await probes.waitForStart(1)
        XCTAssertTrue(model.isCheckingReachability)
        probes.finish(1, with: .success(.reachable))
        await initial.value
        let firstResult = model.deviceStatus(for: model.entries)
        XCTAssertEqual(firstResult.kind, .reachable)

        let cancelled = Task { await model.checkReachability() }
        await probes.waitForStart(2)
        cancelled.cancel()
        probes.finish(2, with: .success(.unreachable))
        await cancelled.value
        XCTAssertFalse(model.isCheckingReachability)
        XCTAssertEqual(model.deviceStatus(for: model.entries), firstResult)

        let stale = Task { await model.checkReachability() }
        await probes.waitForStart(3)
        await model.refresh()
        XCTAssertEqual(model.entries.first?.observation, replacement)
        XCTAssertEqual(model.deviceStatus(for: model.entries), .init(.unknown))
        probes.finish(3, with: .success(.reachable))
        await stale.value
        XCTAssertEqual(model.deviceStatus(for: model.entries), .init(.unknown))
    }

    func testReachabilityLimitsConcurrentChecksAndMergesIdenticalEndpoints() async throws {
        let url = try isolatedURL()
        var directory = try DeviceDirectory(fileURL: url)
        for index in 0..<5 {
            let observation = airplay("Speaker \(index)", deviceID: String(index), host: "speaker-\(index).local")
            _ = try directory.save(observation, nickname: nil)
        }
        let sharedEndpoint = airplay("TV", deviceID: "06", host: "speaker-0.local")
        _ = try directory.save(sharedEndpoint, nickname: nil)
        let probes = ControlledDeviceOperation<DeviceReachabilityKind>()
        let model = DeviceManagementModel(fileURL: url, probeReachability: { _, _ in
            (try? await probes.run()) ?? .unknown
        })

        let check = Task { await model.checkReachability() }
        await probes.waitForStart(4)
        await model.checkReachability()
        XCTAssertEqual(probes.starts, 4)
        probes.finish(1, with: .success(.unreachable))
        await probes.waitForStart(5)
        for index in 2...5 { probes.finish(index, with: .success(.unreachable)) }
        await check.value

        XCTAssertFalse(model.isCheckingReachability)
        XCTAssertEqual(probes.starts, 5)
        XCTAssertEqual(model.entries.count, 6)
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .unreachable)
    }

    func testReachabilityMonitorChecksTheDirectoryImmediatelyAndPollsOnlyTheOpenProfile() async throws {
        let url = try isolatedURL()
        var directory = try DeviceDirectory(fileURL: url)
        _ = try directory.save(airplay("TV", deviceID: "01", host: "tv.local"), nickname: nil)
        _ = try directory.save(airplay("Speaker", deviceID: "02", host: "speaker.local"), nickname: nil)
        let probes = ControlledDeviceOperation<DeviceReachabilityKind>()
        let intervals = ControlledDeviceOperation<Void>()
        let model = DeviceManagementModel(
            fileURL: url,
            scan: {
                XCTFail("Monitoring should never browse nearby devices")
                return .init(observations: [], issues: [], completedKinds: [])
            },
            probeReachability: { _, _ in (try? await probes.run()) ?? .unknown },
            waitForReachabilityInterval: { deadline in
                let delay = ContinuousClock().now.duration(to: deadline)
                let seconds = intervals.starts < 2 ? 60 : 30
                XCTAssertGreaterThan(delay, .seconds(seconds - 5))
                XCTAssertLessThanOrEqual(delay, .seconds(seconds))
                try await intervals.run()
            }
        )
        let first = try XCTUnwrap(model.entries.first)
        let second = try XCTUnwrap(model.entries.last)
        defer { model.monitorReachability(in: nil) }

        model.monitorReachability(in: .directory)
        await probes.waitForStart(2)
        probes.finish(1, with: .success(.unreachable))
        probes.finish(2, with: .success(.unreachable))
        await intervals.waitForStart(1)
        XCTAssertEqual(model.deviceStatus(for: [first]).kind, .unreachable)
        XCTAssertEqual(model.deviceStatus(for: [second]).kind, .unreachable)

        intervals.finish(1, with: .success(()))
        await probes.waitForStart(4)
        probes.finish(3, with: .success(.reachable))
        probes.finish(4, with: .success(.reachable))
        await intervals.waitForStart(2)

        model.monitorReachability(in: .profile(first.deviceID))
        intervals.finish(2, with: .success(()))
        await probes.waitForStart(5)
        probes.finish(5, with: .success(.unreachable))
        await intervals.waitForStart(3)
        XCTAssertEqual(model.deviceStatus(for: [first]).kind, .unreachable)
        XCTAssertEqual(model.deviceStatus(for: [second]).kind, .reachable)

        intervals.finish(3, with: .success(()))
        await probes.waitForStart(6)
        probes.finish(6, with: .success(.reachable))
        await intervals.waitForStart(4)
        XCTAssertEqual(model.deviceStatus(for: [first]).kind, .reachable)
        XCTAssertEqual(probes.starts, 6)
        model.monitorReachability(in: nil)
        intervals.finish(4, with: .success(()))
    }

    func testReachabilityMonitorSerializesRestartsAndDropsResultsFromPausedChecks() async throws {
        let url = try isolatedURL()
        var directory = try DeviceDirectory(fileURL: url)
        _ = try directory.save(airplay("TV", deviceID: "01", host: "tv.local"), nickname: nil)
        let probes = ControlledDeviceOperation<DeviceReachabilityKind>()
        let intervals = ControlledDeviceOperation<Void>()
        let model = DeviceManagementModel(
            fileURL: url,
            probeReachability: { _, _ in (try? await probes.run()) ?? .unknown },
            waitForReachabilityInterval: { _ in try await intervals.run() }
        )
        defer { model.monitorReachability(in: nil) }

        model.monitorReachability(in: .directory)
        await probes.waitForStart(1)
        model.requestReachabilityCheck()
        probes.finish(1, with: .success(.reachable))
        await intervals.waitForStart(1)
        XCTAssertEqual(probes.starts, 1)
        let previous = model.deviceStatus(for: model.entries)
        XCTAssertEqual(previous.kind, .reachable)

        model.requestReachabilityCheck()
        model.requestReachabilityCheck()
        intervals.finish(1, with: .success(()))
        await probes.waitForStart(2)
        model.monitorReachability(in: nil)
        model.monitorReachability(in: .directory)
        probes.finish(2, with: .success(.unreachable))
        await probes.waitForStart(3)
        XCTAssertEqual(model.deviceStatus(for: model.entries), previous)
        probes.finish(3, with: .success(.unknown))
        await intervals.waitForStart(2)
        XCTAssertEqual(probes.starts, 3)
        model.monitorReachability(in: nil)
        intervals.finish(2, with: .success(()))
    }

    func testReachabilityConnectsToAListeningPortAndReportsARefusedLoopbackPort() async throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return XCTFail("Could not create the loopback socket") }
        var listening = true
        defer { if listening { close(descriptor) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard Darwin.bind(descriptor, socketAddress, length) == 0,
                      listen(descriptor, 1) == 0,
                      getsockname(descriptor, socketAddress, &length) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        let url = try isolatedURL()
        let observation = DeviceObservation(
            kind: .airplay, name: "Loopback", host: "127.0.0.1", port: Int(UInt16(bigEndian: address.sin_port)),
            model: nil, evidence: [], source: "bonjour:_airplay._tcp/local.", observedAt: Date()
        )
        var directory = try DeviceDirectory(fileURL: url)
        _ = try directory.save(observation, nickname: nil)
        let model = DeviceManagementModel(fileURL: url)

        await model.checkReachability()
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .reachable)
        close(descriptor)
        listening = false
        await model.checkReachability()
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .unreachable)
    }

    func testSSHMonitoringKeepsTheBaselineAndWaitsForEvidenceThatTheChangedKeyReturned() async throws {
        let url = try isolatedURL()
        let host = "server.local"
        func server(_ keys: [DeviceIdentityEvidence]) -> DeviceObservation {
            .init(kind: .ssh, name: host, host: host, port: 2222, model: nil, evidence: keys,
                  source: "manual", observedAt: .now)
        }
        let original = DeviceIdentityEvidence(kind: "ssh.ssh-ed25519", value: "SHA256:original")
        let replacement = DeviceIdentityEvidence(kind: original.kind, value: "SHA256:replacement")
        let rsa = DeviceIdentityEvidence(kind: "ssh.ssh-rsa", value: "SHA256:unchanged")
        let baseline = server([original, rsa])
        var directory = try DeviceDirectory(fileURL: url)
        let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
        let saved = try directory.saveEntry(baseline, nickname: "Server", sshLogin: login)
        let other = try directory.saveEntry(ssh("other.local", fingerprint: "replacement"), nickname: "Other")
        let probes = ControlledDeviceOperation<DeviceObservation>()
        let intervals = ControlledDeviceOperation<Void>()
        let model = DeviceManagementModel(
            fileURL: url,
            probeEntry: { entry in
                XCTAssertEqual(entry, baseline)
                return try await probes.run()
            },
            probeReachability: { host, port in
                if host == "server.local" {
                    XCTAssertEqual(port, 2222)
                    return .reachable
                }
                XCTAssertEqual(host, "other.local")
                return .unreachable
            },
            waitForReachabilityInterval: { _ in try await intervals.run() }
        )
        defer { model.monitorReachability(in: nil) }
        model.monitorReachability(in: .directory)

        await probes.waitForStart(1)
        let handshake = server([original])
        probes.finish(1, with: .success(handshake))
        await intervals.waitForStart(1)
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries, [saved, other])
        XCTAssertEqual(model.deviceStatus(for: [saved]), .init(.reachable, at: handshake.observedAt))
        XCTAssertEqual(model.deviceStatus(for: [other]).kind, .unreachable)

        intervals.finish(1, with: .success(()))
        await probes.waitForStart(2)
        probes.finish(2, with: .failure(DeviceSSHProbeError.noKeys))
        await intervals.waitForStart(2)
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.deviceStatus(for: [saved]), .init(.reachable, at: handshake.observedAt))

        intervals.finish(2, with: .success(()))
        await probes.waitForStart(3)
        let changed = server([rsa, replacement])
        probes.finish(3, with: .success(changed))
        await intervals.waitForStart(3)
        let review = try XCTUnwrap(model.pendingReviews.first)
        XCTAssertEqual(model.pendingReviews.count, 1)
        XCTAssertEqual(review.candidateEntryIDs, [saved.id])
        XCTAssertEqual(review.observation, changed)
        XCTAssertEqual(model.entries.map(\.observation), [saved.observation, other.observation])
        XCTAssertEqual(model.deviceStatus(for: [saved]).kind, .unknown)
        let reloaded = DeviceManagementModel(fileURL: url)
        XCTAssertEqual(reloaded.pendingReviews.first?.observation, changed)
        XCTAssertEqual(reloaded.entries, model.entries)
        XCTAssertEqual(reloaded.deviceStatus(for: reloaded.entries).kind, .unknown)

        for (index, keys) in [[replacement, rsa], [rsa]].enumerated() {
            let round = index + 4
            intervals.finish(round - 1, with: .success(()))
            await probes.waitForStart(round)
            probes.finish(round, with: .success(server(keys)))
            await intervals.waitForStart(round)
            XCTAssertEqual(model.pendingReviews.count, 1)
            XCTAssertEqual(model.pendingReviews.first?.observation, changed)
        }

        intervals.finish(5, with: .success(()))
        await probes.waitForStart(6)
        probes.finish(6, with: .success(server([original])))
        await intervals.waitForStart(6)
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries.map(\.observation), [saved.observation, other.observation])
        XCTAssertEqual(model.entries.first?.sshLogin, login)
        XCTAssertEqual(model.deviceStatus(for: [saved]).kind, .reachable)
        XCTAssertEqual(model.connectionStatus(for: saved).availability, .unverified)
        XCTAssertThrowsError(try model.confirm(review, replacing: saved.id)) { error in
            guard case DeviceDirectoryError.staleConfirmation = error else {
                return XCTFail("Unexpected confirmation error: \(error)")
            }
        }
        model.monitorReachability(in: nil)
        intervals.finish(6, with: .success(()))
    }

    func testSSHMonitoringDiscardsCancelledAndDeletedEntryResults() async throws {
        let url = try isolatedURL()
        let saved = ssh("server.local", fingerprint: "known")
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(saved, nickname: "Original")
        let probes = ControlledDeviceOperation<DeviceObservation>()
        let model = DeviceManagementModel(
            fileURL: url,
            probeEntry: { _ in try await probes.run() },
            probeReachability: { _, _ in .reachable }
        )

        let cancelled = Task { await model.checkReachability() }
        await probes.waitForStart(1)
        cancelled.cancel()
        probes.finish(1, with: .success(ssh("server.local", fingerprint: "cancelled")))
        await cancelled.value
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries, [entry])

        let check = Task { await model.checkReachability() }
        await probes.waitForStart(2)
        try model.deleteProfile(entry.deviceID)
        let new = ssh("server.local", fingerprint: "re-added")
        let newID = try model.save(DeviceCandidate(new, match: .nearby(new)), nickname: "Replacement")
        probes.finish(2, with: .success(ssh("server.local", fingerprint: "late")))
        await check.value
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries.map(\.deviceID), [newID])
        XCTAssertEqual(model.entries.map(\.observation), [new])
    }

    func testSSHMonitoringOnlyConfirmsTheCurrentChange() async throws {
        let url = try isolatedURL()
        let host = "server.local"
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(ssh(host, fingerprint: "known"), nickname: "Server")
        let probes = ControlledDeviceOperation<DeviceObservation>()
        let model = DeviceManagementModel(
            fileURL: url,
            probeEntry: { _ in try await probes.run() },
            probeReachability: { _, _ in .reachable }
        )

        let first = Task { await model.checkReachability() }
        await probes.waitForStart(1)
        probes.finish(1, with: .success(ssh(host, fingerprint: "first")))
        await first.value
        let previous = try XCTUnwrap(model.pendingReviews.first)

        let second = Task { await model.checkReachability() }
        await probes.waitForStart(2)
        let replacement = ssh(host, fingerprint: "second")
        probes.finish(2, with: .success(replacement))
        await second.value
        let current = try XCTUnwrap(model.pendingReviews.first)
        XCTAssertEqual(model.pendingReviews.count, 1)
        XCTAssertEqual(current.observation, replacement)
        XCTAssertEqual(model.entries, [entry])
        XCTAssertThrowsError(try model.confirm(previous, replacing: entry.id)) { error in
            guard case DeviceDirectoryError.staleConfirmation = error else {
                return XCTFail("Unexpected confirmation error: \(error)")
            }
        }
        XCTAssertEqual(try model.confirm(current, replacing: entry.id), entry.deviceID)
        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries.map(\.id), [entry.id])
        XCTAssertEqual(model.entries.map(\.observation), [replacement])
        XCTAssertEqual(DeviceManagementModel(fileURL: url).entries, model.entries)
    }

    func testSSHMonitoringRecordsTheFirstKeyForAStoredLegacyAddress() async throws {
        struct LegacyDirectory: Encodable {
            let version = 1
            let profiles: [DeviceProfile]
            let entries: [DeviceServiceEntry]
        }
        let url = try isolatedURL()
        let legacy = discoveredSSH("Server", host: "server.local")
        let profile = DeviceProfile(id: UUID(), nickname: "Existing server", createdAt: .now)
        let entry = DeviceServiceEntry(id: UUID(), deviceID: profile.id, observation: legacy)
        let data = try JSONEncoder().encode(LegacyDirectory(profiles: [profile], entries: [entry]))
        try data.write(to: url)
        let confirmed = discoveredSSH("Server", host: "server.local", key: "known")
        let model = DeviceManagementModel(
            fileURL: url, probeEntry: { _ in confirmed }, probeReachability: { _, _ in .reachable }
        )

        await model.checkReachability()

        XCTAssertTrue(model.pendingReviews.isEmpty)
        XCTAssertEqual(model.entries.map(\.id), [entry.id])
        XCTAssertEqual(model.entries.map(\.deviceID), [profile.id])
        XCTAssertEqual(model.entries.map(\.observation), [confirmed])
        XCTAssertEqual(model.deviceStatus(for: model.entries), .init(.reachable, at: confirmed.observedAt))
        XCTAssertEqual(model.connectionStatus(for: entry).availability, .unverified)
        XCTAssertEqual(DeviceManagementModel(fileURL: url).entries, model.entries)
    }

    func testExplicitSSHRechecksTrackTheSelectedAddressAndIgnoreSupersededAndCancelledResults() async throws {
        let url = try isolatedURL()
        let known = ssh("server.local", fingerprint: "known")
        let unrelated = ssh("unrelated.local", fingerprint: "other")
        var directory = try DeviceDirectory(fileURL: url)
        let entryID = try directory.save(known, nickname: "Server")
        let ownerID = try XCTUnwrap(directory.entries.first?.deviceID)
        let otherID = try directory.associate(unrelated, with: ownerID)
        let probes = ControlledDeviceOperation<DeviceObservation>()
        let model = DeviceManagementModel(fileURL: url, probeEntry: { _ in try await probes.run() })
        let entry = try XCTUnwrap(model.entries.first { $0.id == entryID })
        let other = try XCTUnwrap(model.entries.first { $0.id == otherID })
        let candidate = DeviceCandidate(entry.observation, match: .matched(entryID: entryID))

        let initial = Task { try await model.prepare(candidate) }
        await probes.waitForStart(1)
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.checking))
        XCTAssertEqual(model.activity(for: [entry, other]), DeviceActivity(.checking))
        XCTAssertEqual(model.activity(for: [other]), DeviceActivity(.unchecked))
        let verified = ssh("server.local", fingerprint: "known")
        probes.finish(1, with: .success(verified))
        _ = try await initial.value
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.sshVerified, at: verified.observedAt))

        let superseded = Task { try await model.prepare(candidate) }
        await probes.waitForStart(2)
        let failed = Task { try await model.prepare(candidate) }
        await probes.waitForStart(3)
        probes.finish(3, with: .failure(DeviceSSHProbeError.timeout))
        do {
            _ = try await failed.value
            XCTFail("Expected the explicit check to fail")
        } catch {
            XCTAssertEqual(error as? DeviceSSHProbeError, .timeout)
        }
        let failure = model.activity(for: [entry])
        XCTAssertEqual(failure.kind, .sshFailed)
        XCTAssertNotNil(failure.at)
        XCTAssertEqual(model.activity(for: [other]), DeviceActivity(.unchecked))

        let changed = ssh("server.local", fingerprint: "changed")
        probes.finish(2, with: .success(changed))
        do {
            _ = try await superseded.value
            XCTFail("Expected the previous check to be superseded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(model.activity(for: [entry]), failure)
        XCTAssertTrue(model.pendingReviews.isEmpty)

        let cancelled = Task { try await model.prepare(candidate) }
        await probes.waitForStart(4)
        cancelled.cancel()
        probes.finish(4, with: .success(changed))
        do {
            _ = try await cancelled.value
            XCTFail("Expected the cancelled check to be discarded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(model.activity(for: [entry]), failure)
        XCTAssertTrue(model.pendingReviews.isEmpty)
    }

    func testAddProbeAndHistoricalReviewUseOnlyTheirOwnEvidence() async throws {
        let url = try isolatedURL()
        let known = ssh("server.local", fingerprint: "known")
        var directory = try DeviceDirectory(fileURL: url)
        let entryID = try directory.save(known, nickname: "Server")
        let probes = ControlledDeviceOperation<DeviceObservation>()
        let model = DeviceManagementModel(fileURL: url, probeAddress: { _, _ in try await probes.run() })
        let entry = try XCTUnwrap(model.entries.first)

        let adding = Task { try await model.probeSSH(host: "new.local", port: 22) }
        await probes.waitForStart(1)
        XCTAssertTrue(model.isCheckingSSH)
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.unchecked))
        let new = ssh("new.local", fingerprint: "new")
        probes.finish(1, with: .success(new))
        let candidate = try await adding.value
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.unchecked))
        let newOwner = try model.save(candidate, nickname: nil)
        let newEntry = try XCTUnwrap(model.entries.first { $0.deviceID == newOwner })
        XCTAssertEqual(model.activity(for: [newEntry]), DeviceActivity(.sshVerified, at: new.observedAt))
        XCTAssertEqual(model.deviceStatus(for: [newEntry]), .init(.reachable, at: new.observedAt))
        XCTAssertEqual(model.connectionStatus(for: newEntry).availability, .unverified)

        let existing = Task { try await model.probeSSH(host: "server.local", port: 22) }
        await probes.waitForStart(2)
        let verified = ssh("server.local", fingerprint: "known")
        probes.finish(2, with: .success(verified))
        _ = try await existing.value
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.sshVerified, at: verified.observedAt))
        XCTAssertEqual(model.deviceStatus(for: [entry]), .init(.reachable, at: verified.observedAt))

        let identityReview = Task { try await model.probeSSH(host: "server.local", port: 22) }
        await probes.waitForStart(3)
        let changed = ssh("server.local", fingerprint: "changed")
        probes.finish(3, with: .success(changed))
        _ = try await identityReview.value
        let review = try XCTUnwrap(model.pendingReviews.first)
        XCTAssertEqual(model.activity(for: [newEntry, entry]), DeviceActivity(.needsReview, at: changed.observedAt))
        XCTAssertEqual(model.deviceStatus(for: [entry]), .init(.unknown))
        XCTAssertEqual(model.deviceStatus(for: [entry, newEntry]), .init(.reachable, at: new.observedAt))
        _ = try model.confirm(review, replacing: entryID)
        XCTAssertEqual(model.activity(for: [entry]), DeviceActivity(.unchecked))
        XCTAssertEqual(model.deviceStatus(for: [entry]), .init(.unknown))
        XCTAssertEqual(model.activity(for: [entry, newEntry]), DeviceActivity(.sshVerified, at: new.observedAt))
    }

    func testProxyOnlyLoginDoesNotTriggerDirectBackgroundChecks() async throws {
        let model = DeviceManagementModel(
            fileURL: try isolatedURL(),
            probeEntry: { _ in
                XCTFail("Passive monitoring must not start an SSH proxy")
                throw CancellationError()
            },
            probeReachability: { _, _ in
                XCTFail("Do not probe a proxy destination directly")
                return .unknown
            }
        )
        let observation = ssh("fixture.invalid", fingerprint: "known")
        let login = DeviceSSHLoginRecord(
            username: "operator", method: .automatic, privateKeyPath: nil, verifiedAt: .now,
            alias: "fixture-via-jump", usesProxy: true
        )
        try model.save(DeviceCandidate(observation, match: .nearby(observation)), nickname: nil, sshLogin: login)
        XCTAssertFalse(model.hasReachabilityTargets(in: .directory))
        await model.checkReachability()
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .reachable)
        let expiry = login.verifiedAt.addingTimeInterval(300)
        XCTAssertEqual(model.deviceStatus(for: model.entries, now: expiry).kind, .unknown)
    }

    func testSSHLoginAndHandshakeExpireIndependently() async throws {
        let url = try isolatedURL()
        let baseline = ssh("server.local", fingerprint: "known")
        let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
        let handshake = DeviceObservation(
            kind: .ssh, name: baseline.name, host: baseline.host, port: baseline.port, model: nil,
            evidence: baseline.evidence, source: baseline.source, observedAt: login.verifiedAt.addingTimeInterval(60)
        )
        let model = DeviceManagementModel(
            fileURL: url, probeEntry: { _ in handshake }, probeReachability: { _, _ in .reachable }
        )
        try model.save(DeviceCandidate(baseline, match: .nearby(baseline)), nickname: nil, sshLogin: login)
        let entry = try XCTUnwrap(model.entries.first)
        await model.checkReachability()
        let expiry = login.verifiedAt.addingTimeInterval(300)
        XCTAssertEqual(Set(model.reachabilityExpirationDates(for: [entry])), [expiry, expiry.addingTimeInterval(60)])
        let recent = model.connectionStatus(for: entry, now: expiry.addingTimeInterval(-1))
        XCTAssertEqual(recent.availability, .available)
        XCTAssertEqual(recent.verification, .succeeded)
        XCTAssertEqual(recent.session, .disconnected)
        let expired = model.connectionStatus(for: entry, now: expiry)
        XCTAssertEqual(expired.availability, .unverified)
        XCTAssertEqual(expired.verification, .expired)
        XCTAssertEqual(model.deviceStatus(for: [entry], now: expiry), .init(.reachable, at: handshake.observedAt))
        XCTAssertEqual(model.deviceStatus(for: [entry], now: expiry.addingTimeInterval(60)).kind, .unknown)
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertEqual(reopened.connectionStatus(for: entry, now: expiry).verification, .expired)
        XCTAssertEqual(reopened.deviceStatus(for: [entry], now: expiry).kind, .unknown)
    }

    func testRejectedSSHLoginLeavesServiceReachableButUnavailable() async throws {
        let url = try isolatedURL()
        let observation = ssh("server.local", fingerprint: "known")
        let model = DeviceManagementModel(fileURL: url, probeEntry: { _ in observation }, probeReachability: { _, _ in .reachable })
        let login = DeviceSSHLoginRecord(username: "operator", method: .privateKey, privateKeyPath: "/tmp/test", verifiedAt: .now)
        try model.save(DeviceCandidate(observation, match: .nearby(observation)), nickname: nil, sshLogin: login)
        let entry = try XCTUnwrap(model.entries.first)
        try model.invalidateSSHLogin(for: entry, authenticationRejected: true)
        await model.checkReachability()
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .reachable)
        let reopened = DeviceManagementModel(fileURL: url)
        let rejected = try XCTUnwrap(reopened.entries.first)
        XCTAssertEqual(rejected.sshLogin, login)
        let status = reopened.connectionStatus(for: rejected)
        XCTAssertEqual(status.availability, .unavailable)
        XCTAssertEqual(status.verification, .failed)
        XCTAssertEqual(status.reachability.kind, .reachable)
        XCTAssertEqual(status.session, .disconnected)
        let retry = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
        try reopened.recordSSHLogin(retry, for: rejected)
        XCTAssertThrowsError(try reopened.invalidateSSHLogin(for: entry)) {
            XCTAssertEqual($0 as? DeviceDirectoryError, .staleConfirmation)
        }
        XCTAssertEqual(reopened.connectionStatus(for: entry).availability, .available)
        XCTAssertEqual(reopened.connectionStatus(for: entry).verification, .succeeded)
    }

    func testSSHTCPByItselfDoesNotProveIdentityOrRestoreLogin() async throws {
        let url = try isolatedURL()
        let observation = ssh("server.local", fingerprint: "known")
        let probes = ControlledDeviceOperation<DeviceReachabilityKind>()
        let model = DeviceManagementModel(
            fileURL: url, probeEntry: { _ in throw DeviceSSHProbeError.noKeys },
            probeReachability: { _, _ in (try? await probes.run()) ?? .unknown }
        )
        let login = DeviceSSHLoginRecord(username: "operator", method: .agent, privateKeyPath: nil, verifiedAt: .now)
        try model.save(DeviceCandidate(observation, match: .nearby(observation)), nickname: nil, sshLogin: login)
        let entry = try XCTUnwrap(model.entries.first)
        let offline = Task { await model.checkReachability() }
        await probes.waitForStart(1)
        probes.finish(1, with: .success(.unreachable))
        await offline.value
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .unreachable)
        XCTAssertEqual(model.connectionStatus(for: entry).availability, .unavailable)
        let online = Task { await model.checkReachability() }
        await probes.waitForStart(2)
        probes.finish(2, with: .success(.reachable))
        await online.value
        XCTAssertEqual(model.deviceStatus(for: [entry]).kind, .unknown)
        XCTAssertEqual(model.connectionStatus(for: entry).verification, .unverified)
        XCTAssertEqual(DeviceManagementModel(fileURL: url).deviceStatus(for: [entry]).kind, .unknown)
    }

    func testMultiProtocolSummaryAndSessionLifecycle() async throws {
        let url = try isolatedURL()
        let tv = airplay("Studio", deviceID: "01", host: "studio.local")
        let ssh = ssh("studio.local", fingerprint: "known")
        var directory = try DeviceDirectory(fileURL: url)
        let saved = try directory.saveConnections([tv, ssh], to: nil, nickname: nil)
        let model = DeviceManagementModel(
            fileURL: url, probeEntry: { _ in ssh },
            probeReachability: { _, port in port == 22 ? .reachable : .unreachable }
        )
        let display = saved.entries[0]
        let terminal = saved.entries[1]
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .unknown)
        await model.checkReachability()
        XCTAssertEqual(model.deviceStatus(for: [display]).kind, .unreachable)
        XCTAssertEqual(model.deviceStatus(for: [terminal]).kind, .reachable)
        XCTAssertEqual(model.connectionStatus(for: terminal).availability, .unverified)
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .reachable)
        let first = try XCTUnwrap(model.beginSession(for: display))
        XCTAssertEqual(model.connectionStatus(for: display).session, .connecting)
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .reachable)
        model.sessionConnected(first)
        XCTAssertEqual(model.deviceStatus(for: [terminal, display]).kind, .connected)
        XCTAssertEqual(model.connectionStatus(for: display).availability, .available)
        let second = try XCTUnwrap(model.beginSession(for: display))
        model.sessionConnected(second)
        model.endSession(first)
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .connected)
        model.endSession(second)
        model.sessionConnected(first)
        XCTAssertEqual(model.deviceStatus(for: model.entries).kind, .reachable)
        let old = try XCTUnwrap(model.beginSession(for: terminal))
        model.sessionConnected(old)
        try model.deleteProfile(saved.deviceID)
        model.sessionConnected(old)
        XCTAssertEqual(model.deviceStatus(for: saved.entries).kind, .unknown)
    }

    func testDeviceStatusPriorityIgnoresAuthAndInputOrder() {
        let now = Date()
        let down = DeviceConnectionStatus(reachability: .init(.unreachable, at: now), availability: .unavailable,
                                          session: .disconnected, verification: .unverified)
        let failed = DeviceConnectionStatus(reachability: .init(.reachable, at: now), availability: .unavailable,
                                            session: .disconnected, verification: .failed)
        let active = DeviceConnectionStatus(reachability: .init(.reachable, at: now), availability: .available,
                                            session: .connected, verification: .unverified)
        let cases: [([DeviceConnectionStatus], DeviceStatusResult.Kind)] = [
            ([], .unknown), ([down, .unknown], .unknown), ([down, down], .unreachable),
            ([failed, down], .reachable), ([failed, .unknown], .reachable), ([failed, active, down], .connected)
        ]
        for (connections, expected) in cases {
            XCTAssertEqual(DeviceStatusResolver.resolve(connections).kind, expected)
            XCTAssertEqual(DeviceStatusResolver.resolve(connections.reversed()).kind, expected)
        }
    }

    func testResolvingOneBonjourReviewClearsTheOtherSuggestedAddressWarning() async throws {
        let url = try isolatedURL()
        var directory = try DeviceDirectory(fileURL: url)
        let firstID = try directory.save(airplay("TV", deviceID: "01", host: "tv.local"), nickname: "TV")
        let secondID = try directory.save(airplay("Speaker", deviceID: "02", host: "speaker.local"), nickname: "Speaker")
        let disputed = airplay("TV", deviceID: "02", host: "tv.local")
        let model = DeviceManagementModel(fileURL: url, scan: {
            .init(observations: [disputed], issues: [], completedKinds: [.airplay, .ssh])
        })
        let first = try XCTUnwrap(model.entries.first { $0.id == firstID })
        let second = try XCTUnwrap(model.entries.first { $0.id == secondID })

        await model.refresh()
        let review = try XCTUnwrap(model.candidates.first)
        XCTAssertEqual(Set(review.candidateEntryIDs), Set([firstID, secondID]))
        XCTAssertEqual(model.activity(for: [second]), DeviceActivity(.needsReview, at: disputed.observedAt))

        _ = try model.confirm(review, replacing: firstID)
        XCTAssertTrue(model.candidates.isEmpty)
        XCTAssertEqual(model.activity(for: [first]), DeviceActivity(.seen, at: disputed.observedAt))
        XCTAssertEqual(model.activity(for: [second]), DeviceActivity(.inconclusive, at: disputed.observedAt))
    }

    private func ssh(_ host: String, fingerprint: String) -> DeviceObservation {
        .init(kind: .ssh, name: host, host: host, port: 22, model: nil,
              evidence: [.init(kind: "ssh.ssh-ed25519", value: "SHA256:" + fingerprint)],
              source: "manual", observedAt: Date())
    }
}

@MainActor
private final class ControlledDeviceOperation<Value: Sendable> {
    private(set) var starts = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var results: [Int: CheckedContinuation<Value, Error>] = [:]

    func run() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            starts += 1
            results[starts] = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    func waitForStart(_ number: Int) async {
        while starts < number {
            await withCheckedContinuation { waiting = $0 }
        }
    }

    func finish(_ number: Int, with result: Result<Value, Error>) {
        results.removeValue(forKey: number)?.resume(with: result)
    }
}
