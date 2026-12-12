import Foundation

/// A presentation of scan results. Choosing a service still uses its original candidate.
struct DeviceNearbyResults {
    struct CandidateGroup: Identifiable {
        let id: String
        let name: String
        let candidates: [DeviceCandidate]
        fileprivate(set) var showsAddress = false
    }

    struct SavedGroup: Identifiable {
        var id: UUID { profile.id }
        let name: String
        let profile: DeviceProfile
        let entries: [DeviceServiceEntry]
        let available: [DeviceCandidate]
        fileprivate(set) var showsAddress = false
    }

    private struct Endpoint: Hashable {
        let kind: DeviceServiceKind
        let host: String
        let port: Int

        init?(_ observation: DeviceObservation) {
            guard let host = HostAndName.displayHost(observation.host), let port = observation.port,
                  (1...65535).contains(port) else { return nil }
            kind = observation.kind
            self.host = host
            self.port = port
        }
    }

    fileprivate struct Placement {
        var unplaced: [DeviceCandidate] = []
        var visibleEntryIDs: Set<UUID>
        var available: [UUID: [DeviceCandidate]] = [:]
    }

    private struct HostAndName: Hashable {
        let host: String
        let name: String

        init?(_ observation: DeviceObservation) {
            guard let host = Self.displayHost(observation.host), let name = Self.displayText(observation.name) else {
                return nil
            }
            self.host = host
            self.name = name
        }

        static func displayText(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }

        static func displayHost(_ value: String?) -> String? {
            guard let value, var host = try? DeviceDiscovery.sshHost(value) else { return nil }
            if host.contains(":") {
                // A scope names a network interface and must keep its spelling.
                let parts = host.split(separator: "%", maxSplits: 1)
                return ([parts[0].lowercased()] + parts.dropFirst().map(String.init)).joined(separator: "%")
            }
            if host.hasSuffix(".") { host.removeLast() }
            return host.lowercased()
        }
    }

    let addable: [CandidateGroup]
    let needsReview: [CandidateGroup]
    let saved: [SavedGroup]

    fileprivate static func placement(
        of observations: [DeviceCandidate], entries: [DeviceServiceEntry],
        matchedEntryIDs: Set<UUID>, pendingReviews: [DeviceCandidate]
    ) -> Placement {
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let entriesByEndpoint = Dictionary(grouping: entries) { Endpoint($0.observation) }
        let unmatchedByEndpoint = Dictionary(grouping: observations.filter { $0.matchedEntryID == nil }) {
            Endpoint($0.observation)
        }
        let directMatches = Dictionary(grouping: observations.filter { $0.matchedEntryID != nil }, by: \.matchedEntryID)
        // A read-only scan can match one saved identity at multiple addresses.
        let competingMatches = directMatches.values.filter {
            Set($0.map { Endpoint($0.observation) }).count > 1
        }.flatMap { $0 }
        let reviews = pendingReviews + observations.filter {
            $0.conflictingEvidence || $0.isHistoricalReview || $0.candidateEntryIDs.count > 1
        } + competingMatches
        let reviewedIDs = Set(reviews.flatMap(\.candidateEntryIDs) + competingMatches.compactMap(\.matchedEntryID))
        let reviewedEndpoints = Set(reviews.compactMap { Endpoint($0.observation) })
        var placement = Placement(visibleEntryIDs: matchedEntryIDs)
        var anchors = entries.filter { directMatches[$0.id] == nil }.map { (entry: $0, observation: $0.observation) }

        for candidate in observations {
            let observation = candidate.observation
            if let id = candidate.matchedEntryID {
                guard let entry = entriesByID[id], entry.observation.kind == observation.kind else { continue }
                placement.visibleEntryIDs.insert(id)
                anchors.append((entry, observation))
            } else if let endpoint = Endpoint(observation),
                      let matches = entriesByEndpoint[endpoint], matches.count == 1,
                      let entry = matches.first, unmatchedByEndpoint[endpoint]?.count == 1,
                      !reviewedIDs.contains(entry.id), !reviewedEndpoints.contains(endpoint),
                      representsSavedAddress(candidate, entry: entry) {
                // Display the saved address without treating the scan as identity verification.
                placement.visibleEntryIDs.insert(entry.id)
                anchors.append((entry, observation))
            } else {
                placement.unplaced.append(candidate)
            }
        }

        let anchorsByHost = Dictionary(grouping: anchors) { HostAndName.displayHost($0.observation.host) }
        let unplacedByHost = Dictionary(grouping: placement.unplaced) { HostAndName.displayHost($0.observation.host) }
        let kindsByDevice = Dictionary(grouping: entries, by: \.deviceID).mapValues {
            Set($0.map(\.observation.kind))
        }
        let reviewedHosts = Set((reviews + placement.unplaced.filter(\.needsConfirmation))
            .compactMap { HostAndName.displayHost($0.observation.host) })

        placement.unplaced = placement.unplaced.filter { candidate in
            guard !candidate.needsConfirmation, let endpoint = Endpoint(candidate.observation),
                  let key = HostAndName(candidate.observation), !reviewedHosts.contains(endpoint.host),
                  entriesByEndpoint[endpoint] == nil, let anchors = anchorsByHost[endpoint.host],
                  Set(anchors.map(\.entry.deviceID)).count == 1, let deviceID = anchors.first?.entry.deviceID,
                  kindsByDevice[deviceID]?.contains(endpoint.kind) == false,
                  unplacedByHost[endpoint.host]?.count == 1 else { return true }
            let corroborating = anchors.filter {
                HostAndName($0.observation) == key && !reviewedIDs.contains($0.entry.id)
            }
            guard !corroborating.isEmpty else { return true }

            placement.available[deviceID, default: []].append(candidate)
            placement.visibleEntryIDs.formUnion(corroborating.map(\.entry.id))
            return false
        }
        return placement
    }

    private static func representsSavedAddress(_ candidate: DeviceCandidate, entry: DeviceServiceEntry) -> Bool {
        let observation = candidate.observation
        guard !candidate.isHistoricalReview, !candidate.conflictingEvidence else { return false }
        if candidate.needsConfirmation {
            return observation.kind == .ssh && !observation.hasSSHFingerprint
                && candidate.candidateEntryIDs == [entry.id]
        }
        return Set(observation.evidence).isSubset(of: Set(entry.observation.evidence))
    }

    fileprivate init(candidates: [DeviceCandidate], pendingReviews: [DeviceCandidate], saved: [SavedGroup]) {
        let addableCandidates = candidates.filter { !$0.needsConfirmation }
        let reviewCandidates = pendingReviews + candidates.filter(\.needsConfirmation)
        let occupied = Set((reviewCandidates.map(\.observation) + saved.flatMap(\.entries).map(\.observation))
            .compactMap(HostAndName.init))
        let byHostAndName = Dictionary(grouping: addableCandidates) { HostAndName($0.observation) }
        var addableGroups: [CandidateGroup] = []
        var ungrouped: [DeviceCandidate] = []
        for (key, services) in byHostAndName {
            if let key, !occupied.contains(key), services.count > 1,
               Set(services.map(\.observation.kind)).count == services.count {
                addableGroups.append(CandidateGroup(
                    id: "group/" + listIdentifier([key.host, key.name]), name: key.name,
                    candidates: services.sorted { $0.observation.kind.rawValue < $1.observation.kind.rawValue }
                ))
            } else {
                ungrouped.append(contentsOf: services)
            }
        }
        addableGroups += Self.singleGroups(ungrouped, prefix: "add/")
        var reviewGroups = Self.singleGroups(reviewCandidates, prefix: "review/")
        var savedGroups = saved

        // Disambiguate names across sections, including a new service beside a saved profile.
        let candidateRows = (addableGroups + reviewGroups).map {
            (id: $0.id, name: $0.name, services: $0.candidates.map(\.observation))
        }
        let savedRows = savedGroups.map {
            (id: $0.id.uuidString, name: $0.name, services: $0.entries.map(\.observation))
        }
        let rowsByName = Dictionary(grouping: candidateRows + savedRows) {
            $0.name.folding(options: .caseInsensitive, locale: nil)
        }
        var showsAddress: Set<String> = []
        for rows in rowsByName.values where rows.count > 1 {
            for (index, first) in rows.enumerated() {
                for second in rows.dropFirst(index + 1) where Self.hasDifferentAddress(first.services, second.services) {
                    showsAddress.insert(first.id)
                    showsAddress.insert(second.id)
                }
            }
        }
        for index in addableGroups.indices { addableGroups[index].showsAddress = showsAddress.contains(addableGroups[index].id) }
        for index in reviewGroups.indices { reviewGroups[index].showsAddress = showsAddress.contains(reviewGroups[index].id) }
        for index in savedGroups.indices { savedGroups[index].showsAddress = showsAddress.contains(savedGroups[index].id.uuidString) }

        addable = addableGroups.sorted { Self.precedes($0.name, $0.id, $1.name, $1.id) }
        needsReview = reviewGroups.sorted { Self.precedes($0.name, $0.id, $1.name, $1.id) }
        self.saved = savedGroups.sorted { Self.precedes($0.name, $0.id.uuidString, $1.name, $1.id.uuidString) }
    }

    private static func singleGroups(_ candidates: [DeviceCandidate], prefix: String) -> [CandidateGroup] {
        let byService = Dictionary(grouping: candidates, by: serviceIdentifier)
        return byService.flatMap { identifier, matches in
            // Unsaved observations can share even their Bonjour instance identifier.
            matches.sorted { ($0.observation.observedAt, $0.id) < ($1.observation.observedAt, $1.id) }
                .enumerated().map { index, candidate in
                    let name = HostAndName.displayText(candidate.observation.name) ?? L10n.string("devices.unnamed")
                    return CandidateGroup(id: prefix + identifier + "/\(index)", name: name, candidates: [candidate])
                }
        }
    }

    private static func serviceIdentifier(_ candidate: DeviceCandidate) -> String {
        let observation = candidate.observation
        let evidence = observation.evidence.map { listIdentifier([$0.kind, $0.value]) }.sorted()
        let reviewEntries = candidate.candidateEntryIDs.map(\.uuidString).sorted()
        return listIdentifier([
            observation.id, observation.name, HostAndName.displayHost(observation.host) ?? "",
            observation.port.map(String.init) ?? "", observation.model ?? "",
            listIdentifier(evidence), listIdentifier(reviewEntries),
            candidate.isHistoricalReview ? "historical" : "scan",
            candidate.conflictingEvidence ? "conflict" : ""
        ])
    }

    private static func hasDifferentAddress(_ first: [DeviceObservation], _ second: [DeviceObservation]) -> Bool {
        first.contains { observation in
            let host = HostAndName.displayHost(observation.host)
            return second.contains {
                $0.kind == observation.kind
                    && (HostAndName.displayHost($0.host) != host || $0.port != observation.port)
            }
        }
    }

    private static func precedes(_ name: String, _ id: String, _ otherName: String, _ otherID: String) -> Bool {
        let order = name.localizedStandardCompare(otherName)
        return order == .orderedSame ? id < otherID : order == .orderedAscending
    }
}

extension DeviceManagementModel {
    func nearbyResults(matchedEntryIDs: Set<UUID>) -> DeviceNearbyResults {
        let pendingReviews = pendingReviews
        let placement = DeviceNearbyResults.placement(
            of: candidates, entries: entries, matchedEntryIDs: matchedEntryIDs, pendingReviews: pendingReviews
        )
        let byProfile = Dictionary(grouping: entries.filter { placement.visibleEntryIDs.contains($0.id) }, by: \.deviceID)
        let saved = profiles.compactMap { profile -> DeviceNearbyResults.SavedGroup? in
            guard let matches = byProfile[profile.id] else { return nil }
            let sorted = matches.sorted {
                ($0.observation.kind.rawValue, $0.id.uuidString) < ($1.observation.kind.rawValue, $1.id.uuidString)
            }
            return DeviceNearbyResults.SavedGroup(
                name: displayName(for: profile), profile: profile, entries: sorted,
                available: placement.available[profile.id] ?? []
            )
        }
        return DeviceNearbyResults(candidates: placement.unplaced, pendingReviews: pendingReviews, saved: saved)
    }

    func availableConnections(for deviceID: UUID, from observations: [DeviceCandidate]) -> [DeviceCandidate] {
        DeviceNearbyResults.placement(
            of: observations, entries: entries, matchedEntryIDs: [], pendingReviews: pendingReviews
        ).available[deviceID] ?? []
    }
}

private func listIdentifier(_ fields: [String]) -> String {
    fields.map { "\($0.utf8.count):\($0)" }.joined()
}
