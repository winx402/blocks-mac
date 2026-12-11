import AppKit
import BlocksCore
import SwiftUI
import UniformTypeIdentifiers

enum TranslationFavoritesLayoutMode: Equatable {
    case singlePane
    case columns
    case stacked
    case compact

    static let minimumListHeight: CGFloat = 150
    static let minimumDetailHeight: CGFloat = 210

    static func resolve(
        availableWidth: CGFloat,
        availableHeight: CGFloat = .infinity,
        hasFavorites: Bool = true
    ) -> Self {
        guard hasFavorites else { return .singlePane }
        if availableWidth >= 760, availableHeight >= minimumDetailHeight {
            return .columns
        }
        if availableHeight >= minimumListHeight + minimumDetailHeight + 10 {
            return .stacked
        }
        return .compact
    }
}

enum TranslationFavoriteAccessibilitySummary {
    static let maximumCharacterCount = 72

    static func compact(
        _ text: String,
        maximumCharacterCount: Int = 72
    ) -> String {
        let normalized = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard normalized.count > maximumCharacterCount else {
            return normalized
        }
        return String(normalized.prefix(maximumCharacterCount)) + "…"
    }
}

struct TranslationFavoritesPane: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var routeStateStore: SettingsRouteStateStore
    @EnvironmentObject private var translationStore: TranslationStore

    let onRetranslate: (TranslationFavorite) -> Void

    @SceneStorage("settings.translationFavorites.query") private var query = ""
    @SceneStorage("settings.translationFavorites.selection") private var selectedFavoriteID: String?
    @SceneStorage("settings.translationFavorites.selectionPosition") private var selectedFavoritePosition = 0
    @State private var pendingDeletion: TranslationFavoriteSummary?
    @State private var searchTask: Task<Void, Never>?
    @State private var showsCompactDetail = false
    @State private var restoreRowFocus = false
    @FocusState private var focusedControl: FocusedControl?

    private enum FocusedControl: Hashable {
        case search
        case row(String)
        case back
    }

    @StateObject private var notificationState = BlocksNotificationPresentationState()

    init(onRetranslate: @escaping (TranslationFavorite) -> Void = { _ in }) {
        self.onRetranslate = onRetranslate
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            Divider()
            GeometryReader { proxy in
                favoriteLayout(
                    availableWidth: proxy.size.width,
                    availableHeight: proxy.size.height
                )
                .clipped()
                .overlay(alignment: .topTrailing) {
                    if notificationState.current != nil {
                        BlocksNotificationHost(state: notificationState)
                            .padding(12)
                    }
                }
            }
        }
        .task {
            reloadFavorites()
        }
        .onDisappear {
            searchTask?.cancel()
            notificationState.shutdown()
        }
        .onChange(of: query) { _, value in
            showsCompactDetail = false
            scheduleSearch(value)
        }
        .onChange(of: translationStore.favoriteQueryRevision) { _, _ in
            restoreSelection()
        }
        .onChange(of: selectedFavoriteID) { _, id in
            updateSelectionPosition()
            if translationStore.favoriteDetailID != id {
                translationStore.loadFavorite(id: id)
            }
        }
        .confirmationDialog(
            L10n.string("translation.favorite.deleteConfirmation"),
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            )
        ) {
            Button(L10n.string("translation.favorite.delete"), role: .destructive) {
                deletePendingFavorite()
            }
            Button(L10n.string("common.cancel"), role: .cancel) {
                pendingDeletion = nil
            }
        } message: {
            Text(deletionConfirmationSummary)
        }
    }

    @ViewBuilder
    private func favoriteLayout(availableWidth: CGFloat, availableHeight: CGFloat) -> some View {
        switch TranslationFavoritesLayoutMode.resolve(
            availableWidth: availableWidth,
            availableHeight: availableHeight,
            hasFavorites: !translationStore.favoriteSummaries.isEmpty
        ) {
        case .singlePane:
            sidebar(opensDetail: false)
        case .columns:
            HSplitView {
                sidebar(opensDetail: false)
                    .frame(minWidth: 260, idealWidth: 310, maxWidth: 380)
                stableDetail
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
        case .stacked:
            VSplitView {
                sidebar(opensDetail: false)
                    .frame(minHeight: TranslationFavoritesLayoutMode.minimumListHeight, idealHeight: 220)
                stableDetail
                    .frame(minHeight: TranslationFavoritesLayoutMode.minimumDetailHeight, maxHeight: .infinity)
            }
        case .compact:
            if showsCompactDetail, selectedFavoriteID != nil {
                VStack(alignment: .leading, spacing: 0) {
                    Button(action: returnToList) {
                        Label(L10n.string("common.back"), systemImage: "chevron.backward")
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .focusable()
                    .focused($focusedControl, equals: .back)
                    .accessibilityIdentifier("translation.favorites.back")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    Divider()
                    stableDetail
                }
                .task {
                    await Task.yield()
                    focusedControl = .back
                }
            } else {
                sidebar(opensDetail: true)
                    .task {
                        guard restoreRowFocus, let selectedFavoriteID else { return }
                        await Task.yield()
                        focusedControl = .row(selectedFavoriteID)
                        restoreRowFocus = false
                    }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(L10n.string("translation.favorite.searchPlaceholder"), text: $query)
                .textFieldStyle(.plain)
                .focused($focusedControl, equals: .search)
                .accessibilityIdentifier("translation.favorites.search")
            if !query.isEmpty {
                BlocksCompactIconButton(
                    systemImage: "xmark.circle.fill",
                    label: L10n.string("translation.favorite.clearSearch"),
                    density: .micro
                ) {
                    query = ""
                    focusedControl = .search
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .blocksSurface(.interactive, cornerRadius: BlocksVisualTokens.CornerRadius.control)
        .padding(10)
    }

    private func sidebar(opensDetail: Bool) -> some View {
        VStack(spacing: 0) {
            if translationStore.isLoadingFavorites,
               translationStore.favoriteSummaries.isEmpty {
                BlocksStateView(
                    kind: .loading,
                    title: L10n.string(
                        "translation.favorite.loading"
                    )
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = translationStore.favoriteQueryErrorMessage {
                BlocksStateView(
                    kind: .error,
                    title: L10n.string(
                        "translation.favorite.loadFailed"
                    ),
                    detail: error,
                    actionTitle: L10n.string("common.retry"),
                    action: reloadFavorites
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if translationStore.favoriteSummaries.isEmpty {
                BlocksStateView(
                    kind: .empty,
                    title:
                        query.isEmpty
                            ? L10n.string("translation.favorite.empty")
                            : L10n.string(
                                "translation.favorite.noSearchResults"
                            ),
                    detail:
                        query.isEmpty
                            ? L10n.string(
                                "translation.favorite.emptyDetail"
                            )
                            : L10n.string(
                                "translation.favorite.noSearchResultsDetail"
                            )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: opensDetail ? nil : $selectedFavoriteID) {
                    ForEach(translationStore.favoriteSummaries) { summary in
                        favoriteRow(summary, opensDetail: opensDetail)
                            .tag(summary.id)
                            .contextMenu {
                                Button {
                                    copy(summary.sourceText)
                                } label: {
                                    Label(L10n.string("translation.favorite.copySource"), systemImage: "doc.on.doc")
                                }
                                Button(role: .destructive) {
                                    pendingDeletion = summary
                                } label: {
                                    Label(L10n.string("translation.favorite.delete"), systemImage: "trash")
                                }
                            }
                    }
                    if let failure = translationStore.favoritePageErrorMessage {
                        TranslationFavoriteLoadMoreFailureRow(
                            message: failure,
                            retry: translationStore.loadMoreFavorites
                        )
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier(
                            "translation.favorites.loadMoreFailure"
                        )
                    } else if translationStore.favoriteHasMore {
                        Button(action: translationStore.loadMoreFavorites) {
                            HStack {
                                Spacer()
                                if translationStore.isLoadingMoreFavorites {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Label(
                                        L10n.string("translation.favorite.loadMore"),
                                        systemImage: "chevron.down.circle"
                                    )
                                }
                                Spacer()
                            }
                            .frame(minHeight: 32)
                        }
                        .buttonStyle(.plain)
                        .disabled(translationStore.isLoadingMoreFavorites)
                        .accessibilityIdentifier(
                            "translation.favorites.loadMore"
                        )
                    }
                }
                .listStyle(.inset)
                .disabled(translationStore.isLoadingFavorites)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.hidden)
                .background {
                    SettingsScrollPositionBridge(
                        restorationID: "settings.translationFavorites.list",
                        offset: routeStateStore.scrollOffsetBinding(
                            key: "settings.translationFavorites.list"
                        )
                    )
                    .frame(width: 0, height: 0)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text(
                    L10n.format(
                        "translation.favorite.count",
                        String(translationStore.favoriteSummaries.count)
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button(L10n.string("translation.favorite.exportMarkdown")) {
                        exportFavorites(format: .markdown)
                    }
                    Button(L10n.string("translation.favorite.exportJSON")) {
                        exportFavorites(format: .json)
                    }
                } label: {
                    Label(
                        L10n.string("translation.favorite.exportAll"),
                        systemImage: "square.and.arrow.up"
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L10n.string("translation.favorite.exportAllHelp"))
                .accessibilityHint(L10n.string("translation.favorite.exportAllHelp"))
                .disabled(translationStore.favoriteTotalCount == 0)
                .accessibilityIdentifier("translation.favorites.export")
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
        }
    }

    @ViewBuilder
    private func favoriteRow(_ summary: TranslationFavoriteSummary, opensDetail: Bool) -> some View {
        let row = TranslationFavoriteSummaryRow(summary: summary)
        if opensDetail {
            Button {
                selectedFavoriteID = summary.id
                showsCompactDetail = true
            } label: {
                HStack {
                    row
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.accessibilitySummary)
            .focusable()
            .focused($focusedControl, equals: .row(summary.id))
            .accessibilityAddTraits(selectedFavoriteID == summary.id ? .isSelected : [])
        } else {
            row
        }
    }

    private func returnToList() {
        restoreRowFocus = true
        showsCompactDetail = false
    }

    @ViewBuilder
    private var detail: some View {
        if let favorite = translationStore.selectedFavorite,
           favorite.id == selectedFavoriteID {
            TranslationFavoriteDetail(
                favorite: favorite,
                scrollOffset: routeStateStore.scrollOffsetBinding(
                    key: "settings.translationFavorites.detail.\(favorite.id)"
                ),
                copySource: { copy(favorite.sourceText) },
                copyResult: copy,
                retranslate: { retranslate(favorite) },
                delete: {
                    pendingDeletion = translationStore.favoriteSummaries.first {
                        $0.id == favorite.id
                    }
                }
            )
        } else if translationStore.isLoadingFavoriteDetail,
                  selectedFavoriteID != nil {
            BlocksStateView(
                kind: .loading,
                title: L10n.string("translation.favorite.loading")
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = translationStore.favoriteDetailErrorMessage,
                  translationStore.favoriteDetailID == selectedFavoriteID {
            BlocksStateView(
                kind: .error,
                title: L10n.string(
                    "translation.favorite.loadFailed"
                ),
                detail: error,
                actionTitle: L10n.string("common.retry"),
                action: {
                    guard let selectedFavoriteID else { return }
                    translationStore.loadFavorite(id: selectedFavoriteID)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            BlocksStateView(
                kind: .empty,
                title: L10n.string("translation.favorite.select"),
                detail: L10n.string(
                    "translation.favorite.selectDetail"
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var stableDetail: some View {
        ZStack {
            detail
                .id(detailPresentationID)
                .transition(.opacity)
        }
        .blocksAnimation(.selection, value: detailPresentationID)
    }

    private var detailPresentationID: String {
        if let favorite = translationStore.selectedFavorite,
           favorite.id == selectedFavoriteID {
            return "favorite:\(favorite.id)"
        }
        if translationStore.isLoadingFavoriteDetail,
           let selectedFavoriteID {
            return "loading:\(selectedFavoriteID)"
        }
        if translationStore.favoriteDetailErrorMessage != nil,
           translationStore.favoriteDetailID == selectedFavoriteID {
            return "error:\(selectedFavoriteID ?? "none")"
        }
        return "empty"
    }

    private func scheduleSearch(_ value: String) {
        searchTask?.cancel()
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            translationStore.refreshFavorites(query: value)
        }
    }

    private func reloadFavorites() {
        translationStore.refreshFavorites(query: query, minimumCount: selectedFavoritePosition)
    }

    private func restoreSelection() {
        guard translationStore.favoriteQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let ids = translationStore.favoriteSummaries.map(\.id)
        let id = selectedFavoriteID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        if selectedFavoriteID != id {
            showsCompactDetail = false
            selectedFavoriteID = id
        }
        updateSelectionPosition()
        if translationStore.favoriteDetailID != id {
            translationStore.loadFavorite(id: id)
        }
    }

    private func updateSelectionPosition() {
        if let index = translationStore.favoriteSummaries.firstIndex(where: { $0.id == selectedFavoriteID }) {
            selectedFavoritePosition = index + 1
        } else {
            selectedFavoritePosition = 0
        }
    }

    private func copy(_ text: String) {
        Task { @MainActor in
            let outcome = await appModel.copyTranslationText(text)
            let level: BlocksNotificationLevel
            let titleKey: String
            switch outcome {
            case .copiedAndRecorded:
                level = .success
                titleKey = "translation.favorite.copySucceeded"
            case .copiedWithoutHistory:
                level = .warning
                titleKey =
                    "translation.notification.copiedHistoryUnavailable"
            case .failed:
                level = .error
                titleKey = "translation.favorite.copyFailed"
            }
            notificationState.present(
                BlocksNotificationDescriptor(
                    level: level,
                    title: L10n.string(titleKey),
                    presentationStyle:
                        level == .success
                            ? .compactConfirmation
                            : .standard,
                    systemImage:
                        level == .success ? "checkmark" : nil
                )
            )
        }
    }

    private func retranslate(_ favorite: TranslationFavorite) {
        onRetranslate(favorite)
    }

    private func deletePendingFavorite() {
        guard let pendingDeletion else { return }
        let deletingID = pendingDeletion.id
        self.pendingDeletion = nil
        Task {
            if !(await translationStore.deleteFavorite(id: deletingID)) {
                notificationState.present(
                    BlocksNotificationDescriptor(
                        level: .error,
                        title: L10n.string(
                            "translation.favorite.deleteFailed"
                        ),
                        detail: TranslationFavoriteErrorPresentation.userMessage
                    )
                )
            }
        }
    }

    private var deletionConfirmationSummary: String {
        guard let pendingDeletion else { return "" }
        let source = TranslationFavoriteAccessibilitySummary.compact(pendingDeletion.sourceText, maximumCharacterCount: 120)
        let result = pendingDeletion.firstTranslatedText.map {
            TranslationFavoriteAccessibilitySummary.compact($0)
        } ?? L10n.string("translation.favorite.noResultPreview")
        let date = pendingDeletion.updatedAt.formatted(date: .abbreviated, time: .standard)
        return L10n.format("translation.favorite.deleteConfirmationDetail", source, result, date)
    }

    private func exportFavorites(format: TranslationFavoriteExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = format.defaultFileName
        panel.allowedContentTypes = [format.contentType]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            do {
                let data = try await (format == .json
                    ? translationStore.exportFavoritesJSON()
                    : translationStore.exportFavoritesMarkdown())
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: url, options: .atomic)
                }.value
                notificationState.present(
                    BlocksNotificationDescriptor(
                        level: .success,
                        title: L10n.string(
                            "translation.favorite.exportSucceeded"
                        ),
                        presentationStyle: .compactConfirmation,
                        systemImage: "checkmark"
                    )
                )
            } catch {
                notificationState.present(
                    BlocksNotificationDescriptor(
                        level: .error,
                        title: L10n.string(
                            "translation.favorite.exportFailed"
                        ),
                        detail:
                            TranslationFavoriteErrorPresentation.userMessage
                    )
                )
            }
        }
    }
}

private struct TranslationFavoriteLoadMoreFailureRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string("translation.favorite.loadMoreFailed"))
                    .font(.caption.weight(.semibold))
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(L10n.string("common.retry"), action: retry)
                .buttonStyle(.borderless)
        }
        .padding(8)
        .blocksSurface(
            .interactive,
            cornerRadius: BlocksVisualTokens.CornerRadius.control
        )
        .accessibilityElement(children: .contain)
    }
}

private struct TranslationFavoriteSummaryRow: View {
    let summary: TranslationFavoriteSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(summary.sourceText)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            if let result = summary.firstTranslatedText, !result.isEmpty {
                Text(result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 5) {
                Text(languageDirection)
                Text("·")
                Text(
                    L10n.format(
                        "translation.favorite.resultCount",
                        String(summary.resultCount)
                    )
                )
                Spacer(minLength: 4)
                Text(summary.updatedAt.formatted(.dateTime.year().month(.abbreviated).day().locale(.current)))
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var languageDirection: String {
        let source = summary.sourceLanguage.map {
            TranslationLanguagePreferences.localizedName(for: $0, locale: L10n.languageDisplayLocale)
        } ?? L10n.string("translation.language.auto")
        let target = TranslationLanguagePreferences.localizedName(
            for: summary.targetLanguage, locale: L10n.languageDisplayLocale
        )
        return "\(source) → \(target)"
    }

    var accessibilitySummary: String {
        let source = TranslationFavoriteAccessibilitySummary.compact(
            summary.sourceText
        )
        let result = summary.firstTranslatedText.flatMap { text in
            text.isEmpty
                ? nil
                : TranslationFavoriteAccessibilitySummary.compact(text)
        } ?? L10n.string("translation.favorite.noResultPreview")
        return L10n.format(
            "translation.favorite.rowAccessibility",
            source,
            result,
            languageDirection,
            L10n.format(
                "translation.favorite.resultCount",
                String(summary.resultCount)
            )
        )
    }
}

private struct TranslationFavoriteDetail: View {
    let favorite: TranslationFavorite
    @Binding var scrollOffset: CGFloat
    let copySource: () -> Void
    let copyResult: (String) -> Void
    let retranslate: () -> Void
    let delete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.string("translation.favorite.detailTitle"))
                            .font(.title3.weight(.semibold))
                        Text(metadata)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    BlocksCompactActionGroup {
                        BlocksCompactIconButton(
                            systemImage: "arrow.clockwise",
                            label: L10n.string(
                                "translation.favorite.retranslate"
                            ),
                            action: retranslate
                        )
                        BlocksCompactIconButton(
                            systemImage: "trash",
                            label: L10n.string(
                                "translation.favorite.delete"
                            ),
                            emphasis: .destructive,
                            action: delete
                        )
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.string("translation.favorite.source"))
                            .font(.headline)
                        Spacer()
                        BlocksCompactIconButton(
                            systemImage: "doc.on.doc",
                            label: L10n.string(
                                "translation.favorite.copySource"
                            ),
                            action: copySource
                        )
                    }
                    Text(favorite.sourceText)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .blocksSurface(
                            .section,
                            cornerRadius: BlocksVisualTokens.CornerRadius.control
                        )
                }

                ForEach(favorite.results) { result in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                TranslationServiceName(
                                    name: result.serviceDisplayName,
                                    font: .headline
                                )
                                Text(serviceMetadata(result))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            BlocksCompactIconButton(
                                systemImage: "doc.on.doc",
                                label: L10n.string(
                                    "translation.favorite.copyResult"
                                )
                            ) {
                                copyResult(
                                    result.translatedText
                                )
                            }
                        }
                        Text(result.translatedText)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .blocksSurface(.section)
                }
            }
            .padding(18)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .background {
                SettingsScrollPositionBridge(
                    restorationID: "settings.translationFavorites.detail.\(favorite.id)",
                    offset: $scrollOffset
                )
                    .frame(width: 0, height: 0)
            }
        }
        .scrollIndicators(.hidden)
    }

    private var metadata: String {
        let source = favorite.sourceLanguage.map {
            TranslationLanguagePreferences.localizedName(for: $0, locale: L10n.languageDisplayLocale)
        } ?? L10n.string("translation.language.auto")
        let target = TranslationLanguagePreferences.localizedName(
            for: favorite.targetLanguage, locale: L10n.languageDisplayLocale
        )
        return "\(source) → \(target) · \(favorite.updatedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    private func serviceMetadata(_ result: TranslationFavoriteResult) -> String {
        let kind = L10n.string("translation.service.kind.\(result.serviceKind.rawValue)")
        guard let version = result.serviceVersion, !version.isEmpty else {
            return kind
        }
        return "\(kind) · \(version)"
    }
}

private enum TranslationFavoriteExportFormat {
    case markdown
    case json

    var defaultFileName: String {
        switch self {
        case .markdown:
            "Blocks-Translation-Favorites.md"
        case .json:
            "Blocks-Translation-Favorites.json"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown:
            .plainText
        case .json:
            .json
        }
    }
}
