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
        fileprivate(set) var showsAddress = false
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
            guard var host = displayText(value) else { return nil }
            // Keep the scope of an IPv6 address intact, including its spelling.
            if host.contains(":") { return host }
            if host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty, !host.hasSuffix(".") else { return nil }
            return host.lowercased()
        }
    }

    let addable: [CandidateGroup]
    let needsReview: [CandidateGroup]
    let saved: [SavedGroup]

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
        let matchedEntries = entries.filter { matchedEntryIDs.contains($0.id) }
        let byProfile = Dictionary(grouping: matchedEntries, by: \.deviceID)
        let saved = profiles.compactMap { profile -> DeviceNearbyResults.SavedGroup? in
            guard let matches = byProfile[profile.id] else { return nil }
            let sorted = matches.sorted {
                ($0.observation.kind.rawValue, $0.id.uuidString) < ($1.observation.kind.rawValue, $1.id.uuidString)
            }
            return DeviceNearbyResults.SavedGroup(name: displayName(for: profile), profile: profile, entries: sorted)
        }
        return DeviceNearbyResults(candidates: candidates, pendingReviews: pendingReviews, saved: saved)
    }
}

private func listIdentifier(_ fields: [String]) -> String {
    fields.map { "\($0.utf8.count):\($0)" }.joined()
}
