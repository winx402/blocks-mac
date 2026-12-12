import SwiftUI

@MainActor
struct DeviceAddHub: View {
    @Environment(\.dismiss) private var dismiss
    let model: DeviceManagementModel
    let onSaved: (UUID) -> Void

    var body: some View {
        DeviceAddForm(
            model: model,
            source: .hub,
            onCancel: { dismiss() },
            onSaved: onSaved
        )
    }
}

enum DeviceAddMethod: Hashable {
    case nearby
    case manual
}

struct DeviceAddMethodPicker: View {
    @Binding var selection: DeviceAddMethod

    var body: some View {
        Picker(L10n.string("devices.add.method"), selection: $selection) {
            Text(L10n.string("devices.add.nearby")).tag(DeviceAddMethod.nearby)
            Text(L10n.string("devices.add.manual")).tag(DeviceAddMethod.manual)
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier("devices.add.methods")
    }
}

@MainActor
struct DeviceNearbyIntake: View {
    @ObservedObject var model: DeviceManagementModel
    @Binding var scannedEntryIDs: Set<UUID>?
    @Binding var expandedGroupID: String?
    @Binding var expandedProfileID: UUID?
    @Binding var focusRequest: String?
    let onSelect: (DeviceCandidate) -> Void

    @FocusState private var focusedCandidateID: String?

    private var isScanning: Bool { scannedEntryIDs == nil && model.storageError == nil }

    var body: some View {
        let results = model.nearbyResults(matchedEntryIDs: scannedEntryIDs ?? [])
        let reviewGroups = results.needsReview.filter { $0.candidates.contains(where: showsReview) }
        let reviews = isScanning
            ? reviewGroups.filter { $0.candidates.contains(where: \.isHistoricalReview) }
            : reviewGroups

        VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
            if model.storageError == nil {
                if isScanning {
                    scanning
                } else {
                    discoveryResults(results)
                }
            }
            if !reviews.isEmpty {
                DeviceNearbyList(title: L10n.string("devices.add.reviewSection")) {
                    ForEach(reviews) { candidateGroup($0) }
                }
            }
            if !results.saved.isEmpty {
                DeviceNearbyList(title: L10n.string("devices.add.savedSection")) {
                    ForEach(results.saved) { savedGroup($0) }
                }
            }
        }
        .task {
            guard let focusRequest else { return }
            await Task.yield()
            focusedCandidateID = focusRequest
            self.focusRequest = nil
        }
        .task(id: isScanning) {
            guard isScanning else { return }
            await model.refresh()
            guard !Task.isCancelled else { return }
            scannedEntryIDs = model.matchedEntryIDs
        }
    }

    private var scanning: some View {
        HStack(spacing: BlocksVisualTokens.Spacing.sm) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(L10n.string("devices.scanning")).foregroundStyle(.secondary)
        }
        .padding(.horizontal, BlocksVisualTokens.Spacing.sm)
        .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("devices.add.scanning")
    }

    @ViewBuilder
    private func discoveryResults(_ results: DeviceNearbyResults) -> some View {
        if model.scanState == .partial || !model.issues.isEmpty {
            SettingsInlineFeedback(
                kind: .warning,
                title: L10n.string("devices.discovery.partial"),
                detail: model.issues.isEmpty
                    ? L10n.string("devices.discovery.partial.detail")
                    : model.issues.joined(separator: "\n")
            )
            .accessibilityIdentifier("devices.add.discoveryError")
        }
        let awaitingConnection = results.needsReview.filter { !$0.candidates.contains(where: showsReview) }
        let choices = results.addable + awaitingConnection
        if !choices.isEmpty {
            DeviceNearbyList {
                ForEach(choices) { candidateGroup($0) }
            }
        } else if results.saved.isEmpty && results.needsReview.isEmpty && model.scanState == .complete {
            SettingsSectionNote(text: L10n.string("devices.nearby.empty"))
        }
    }

    @ViewBuilder
    private func candidateGroup(_ group: DeviceNearbyResults.CandidateGroup) -> some View {
        if group.candidates.count == 1, let candidate = group.candidates.first {
            candidateRow(candidate, name: group.name, showsAddress: group.showsAddress)
        } else {
            let observations = group.candidates.map(\.observation)
            let protocols = protocolSummary(observations)
            let isExpanded = expandedGroupID == group.id

            BlocksInteractiveRowButton(action: {
                expandedGroupID = isExpanded ? nil : group.id
            }) {
                DeviceNearbyRowLabel(
                    title: group.name,
                    detail: group.showsAddress ? rowDetail(observations) : protocols,
                    chevron: isExpanded ? "chevron.down" : "chevron.right"
                ) {
                    nearbyIcon(observations)
                }
            }
            .help(connectionDetails(observations))
            .accessibilityLabel(disclosureLabel(group.name, protocols: protocols, isExpanded: isExpanded))
            .accessibilityValue(rowDetail(observations))
            .accessibilityIdentifier("devices.add.expand")

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(group.candidates) { candidate in
                        candidateRow(candidate, name: group.name, showsAddress: false, isConnection: true)
                    }
                }
                .padding(.leading, BlocksVisualTokens.Spacing.xl)
            }
        }
    }

    private func candidateRow(
        _ candidate: DeviceCandidate,
        name: String,
        showsAddress: Bool,
        isConnection: Bool = false
    ) -> some View {
        let observation = candidate.observation
        let action = L10n.string(showsReview(candidate) ? "devices.review" : "devices.add.choose")
        let protocolName = observation.protocolName
        let address = observation.address ?? L10n.string("devices.address.unavailable")
        let summary = showsAddress ? rowDetail([observation]) : protocolName
        let detail: String?
        if isConnection {
            detail = nil
        } else if candidate.isHistoricalReview {
            detail = L10n.format("devices.pendingReviews.checked", summary, observation.lastSeen)
        } else {
            detail = summary
        }
        let status = showsReview(candidate) ? candidate.reviewStatus : nil
        let addressAndCheckTime = candidate.isHistoricalReview
            ? L10n.format("devices.pendingReviews.checked", address, observation.lastSeen)
            : address
        let help = [addressAndCheckTime, status?.message].compactMap { $0 }.joined(separator: "\n")

        return BlocksInteractiveRowButton(action: { onSelect(candidate) }) {
            DeviceNearbyRowLabel(
                title: isConnection ? protocolName : name,
                detail: detail,
                status: status,
                chevron: "chevron.right"
            ) {
                if isConnection {
                    Image(systemName: observation.kind == .ssh ? "terminal" : "airplay.video")
                        .foregroundStyle(.secondary)
                } else {
                    nearbyIcon([observation])
                }
            }
        }
        .help(help)
        .accessibilityLabel(L10n.format("devices.candidate.accessibility", action, name, protocolName))
        .accessibilityValue(help.replacingOccurrences(of: "\n", with: ", "))
        .accessibilityIdentifier("devices.add.choose")
        .focused($focusedCandidateID, equals: candidate.id)
    }

    private func showsReview(_ candidate: DeviceCandidate) -> Bool {
        candidate.needsConfirmation && (candidate.observation.kind != .ssh || candidate.observation.hasSSHFingerprint)
    }

    @ViewBuilder
    private func savedGroup(_ group: DeviceNearbyResults.SavedGroup) -> some View {
        let observations = group.entries.map(\.observation)
        let protocols = protocolSummary(observations)
        let isExpanded = expandedProfileID == group.id

        BlocksInteractiveRowButton(action: {
            expandedProfileID = isExpanded ? nil : group.id
        }) {
            DeviceNearbyRowLabel(
                title: group.name,
                detail: group.showsAddress ? rowDetail(observations) : protocols,
                chevron: isExpanded ? "chevron.down" : "chevron.right"
            ) {
                if let appearance = group.profile.appearance {
                    DeviceCardEmblem(appearance: appearance, size: 24)
                } else {
                    nearbyIcon(model.savedEntries(for: group.id).map(\.observation))
                }
            }
        }
        .help(connectionDetails(observations))
        .accessibilityLabel(disclosureLabel(group.name, protocols: protocols, isExpanded: isExpanded))
        .accessibilityValue(rowDetail(observations))
        .accessibilityIdentifier("devices.add.saved")

        if isExpanded {
            VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xs) {
                ForEach(group.entries) { entry in
                    Text(connectionDetails([entry.observation]))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, BlocksVisualTokens.Spacing.xl + BlocksVisualTokens.Spacing.sm)
            .padding(.bottom, BlocksVisualTokens.Spacing.sm)
        }
    }

    private func nearbyIcon(_ observations: [DeviceObservation]) -> some View {
        let reportedIcons = Set(observations.compactMap { observation -> String? in
            let model = observation.model?.lowercased().replacingOccurrences(of: " ", with: "") ?? ""
            if model.hasPrefix("macmini") { return "macmini" }
            if model.hasPrefix("macbook") { return "laptopcomputer" }
            if model.hasPrefix("appletv") { return "tv" }
            if model.hasPrefix("imac") || model.hasPrefix("macpro") || model.hasPrefix("macstudio") {
                return "desktopcomputer"
            }
            if model.hasPrefix("iphone") { return "iphone" }
            if model.hasPrefix("ipad") { return "ipad" }
            if model.hasPrefix("homepod") { return "homepod" }
            return nil
        })
        let icon: String
        if reportedIcons.count == 1, let reportedIcon = reportedIcons.first {
            icon = reportedIcon
        } else if reportedIcons.isEmpty && observations.contains(where: { observation in
            let name = observation.name.lowercased()
            return name.contains("电视") || name.contains("電視")
                || name.contains("テレビ") || name.contains("apple tv") || name.hasSuffix(" tv")
        }) {
            icon = "tv"
        } else {
            icon = "network"
        }
        return Image(systemName: icon).foregroundStyle(.secondary)
    }

    private func disclosureLabel(_ name: String, protocols: String, isExpanded: Bool) -> String {
        L10n.format(isExpanded ? "devices.add.connections.hide" : "devices.add.connections.show", name, protocols)
    }

    private func protocolSummary(_ observations: [DeviceObservation]) -> String {
        Set(observations.map(\.protocolName)).sorted().joined(separator: " · ")
    }

    private func rowDetail(_ observations: [DeviceObservation]) -> String {
        let addresses = Set(observations.map { $0.address ?? L10n.string("devices.address.unavailable") })
        return L10n.format("devices.entry.fact", protocolSummary(observations), addresses.sorted().joined(separator: ", "))
    }

    private func connectionDetails(_ observations: [DeviceObservation]) -> String {
        observations.map {
            L10n.format("devices.entry.fact", $0.protocolName, $0.address ?? L10n.string("devices.address.unavailable"))
        }.joined(separator: "\n")
    }
}

private struct DeviceNearbyList<Content: View>: View {
    var title: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xxs) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHeading(.h2)
                    .padding(.horizontal, BlocksVisualTokens.Spacing.sm)
            }
            VStack(spacing: 0) { content }
        }
    }
}

private struct DeviceNearbyRowLabel<Icon: View>: View {
    let title: String
    let detail: String?
    var status: SettingsRowStatus? = nil
    let chevron: String
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: BlocksVisualTokens.Spacing.sm) {
            icon
                .font(.system(size: 16))
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let status {
                Label(status.message, systemImage: status.kind.systemImage)
                    .font(.caption)
                    .foregroundStyle(status.kind.color)
                    .lineLimit(2)
                    .frame(maxWidth: 158, alignment: .trailing)
            }
            Image(systemName: chevron)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, BlocksVisualTokens.Spacing.sm)
        .padding(.vertical, BlocksVisualTokens.Spacing.xs)
        .frame(minHeight: SettingsLayout.rowMinHeight)
    }
}
