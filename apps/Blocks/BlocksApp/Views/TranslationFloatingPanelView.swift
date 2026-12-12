import AppKit
import AVFoundation
import BlocksCore
import OSLog
import SwiftUI

enum TranslationPanelMetrics {
    static let minimumWidth: CGFloat = 420
    static let minimumHeight: CGFloat = 282
    static let passiveContentHeight: CGFloat = 124
    static let contentInset: CGFloat = 20
    static let sectionSpacing: CGFloat = 10
    static let compactIconHitTarget =
        BlocksVisualTokens.Control.compactHeight
    static let headerContentHeight = compactIconHitTarget
    static let headerVerticalPadding: CGFloat = 9
    static let headerTotalHeight =
        headerContentHeight + headerVerticalPadding * 2
    static let ocrStatusMinimumWidth: CGFloat = 72
    static let ocrStatusIdealWidth: CGFloat = 156
    static let sourceHeaderSpacing: CGFloat = 8
}

private struct TranslationPanelResultStateReader<Content: View>:
    View
{
    @ObservedObject var state: TranslationPanelResultState
    private let content:
        (TranslationResultSnapshot) -> Content

    init(
        state: TranslationPanelResultState,
        @ViewBuilder content:
            @escaping (TranslationResultSnapshot) -> Content
    ) {
        _state = ObservedObject(wrappedValue: state)
        self.content = content
    }

    var body: some View {
        content(state.result)
    }
}

/// A quiet, independent status row. The source title and editor never share
/// its geometry; recovery details are available in an explicit native popover.
struct TranslationPanelInlineFeedbackView: View {
    @ObservedObject var state: BlocksNotificationPresentationState
    var alternativeText: String? = nil
    var onDetailInteractionChange: (Bool) -> Void = { _ in }

    @FocusState private var focusedControl: FocusedControl?
    @State private var isHovered = false
    @State private var showsDetail = false

    private enum FocusedControl: Hashable {
        case action
        case detail
        case dismiss
    }

    var body: some View {
        Group {
            if let presentation = state.current {
                VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xs) {
                    feedback(presentation)

                    if let alternativeText {
                        Text(alternativeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onHover { hovered in
            isHovered = hovered
            updateAutoDismissPause()
        }
        .onChange(of: focusedControl) { _, _ in
            updateAutoDismissPause()
        }
        .onChange(of: showsDetail) { _, _ in
            updateAutoDismissPause()
        }
        .onChange(of: state.current?.descriptor.id) { _, _ in
            setDetailPresented(false)
        }
        .onDisappear {
            setDetailPresented(false)
            state.setAutoDismissPaused(false)
        }
    }

    private func feedback(
        _ presentation: BlocksPresentedNotification
    ) -> some View {
        HStack(alignment: .center, spacing: BlocksVisualTokens.Spacing.xs) {
            Group {
                if presentation.descriptor.showsIndeterminateProgress {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: presentation.descriptor.systemImage
                        ?? presentation.descriptor.level.systemImage)
                        .foregroundStyle(iconColor(for: presentation))
                }
            }
            .frame(width: 13, height: 13)
            .accessibilityHidden(true)

            Text(presentation.descriptor.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if presentation.occurrenceCount > 1 {
                Text("×\(presentation.occurrenceCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let action = presentation.descriptor.action {
                Button(action.title) {
                    action.handler()
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .lineLimit(1)
                // Keep the recovery action readable. The title can wrap; a
                // higher-priority flexible title used to consume this slot.
                .fixedSize(horizontal: true, vertical: false)
                .blocksInteractionGeometryProbe("translation.panel.feedback.action")
                .focused($focusedControl, equals: .action)
                .accessibilityHint(action.accessibilityHint ?? "")
                .frame(minHeight: TranslationPanelMetrics.compactIconHitTarget)
                .accessibilityIdentifier("translation.panel.feedback.action")
            }

            if let detail = presentation.descriptor.detail, !detail.isEmpty {
                Button {
                    setDetailPresented(!showsDetail)
                } label: {
                    Image(systemName: "questionmark.circle")
                        .frame(
                            width: TranslationPanelMetrics.compactIconHitTarget,
                            height: TranslationPanelMetrics.compactIconHitTarget
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .focused($focusedControl, equals: .detail)
                .help(L10n.string("translation.panel.feedback.details"))
                .accessibilityLabel(L10n.string("translation.panel.feedback.details"))
                .accessibilityIdentifier("translation.panel.feedback.details")
                .popover(isPresented: Binding(
                    get: { showsDetail },
                    set: { setDetailPresented($0) }
                ), arrowEdge: .bottom) {
                    ScrollView {
                        Text(detail)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(BlocksVisualTokens.Spacing.md)
                    }
                    .frame(width: 300)
                    .frame(maxHeight: 240)
                    .fixedSize(horizontal: false, vertical: true)
                    .onExitCommand {
                        setDetailPresented(false)
                    }
                }
            }

            Button {
                state.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(
                        width: TranslationPanelMetrics.compactIconHitTarget,
                        height: TranslationPanelMetrics.compactIconHitTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .focused($focusedControl, equals: .dismiss)
            .help(L10n.string("common.close"))
            .accessibilityLabel(L10n.string("common.close"))
            .accessibilityIdentifier("translation.panel.feedback.dismiss")
        }
        .frame(minHeight: TranslationPanelMetrics.compactIconHitTarget)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary(for: presentation))
        .accessibilityIdentifier("translation.panel.feedback")
    }

    private func iconColor(for presentation: BlocksPresentedNotification) -> Color {
        presentation.descriptor.level == .info
            ? .secondary : presentation.descriptor.level.color
    }

    private func accessibilitySummary(
        for presentation: BlocksPresentedNotification
    ) -> String {
        [presentation.descriptor.title, presentation.descriptor.detail]
            .compactMap { $0 }
            .joined(separator: "。")
    }

    private func updateAutoDismissPause() {
        state.setAutoDismissPaused(isHovered || focusedControl != nil || showsDetail)
    }

    private func setDetailPresented(_ presented: Bool) {
        // Begin protection synchronously, before native popover presentation
        // can change the key window or dispatch Escape. The presenter defers
        // release until the closing event has left its tracking loop.
        onDetailInteractionChange(presented)
        showsDetail = presented
        updateAutoDismissPause()
    }
}

private struct TranslationPanelFeedbackHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

enum TranslationPanelSelectionFeedback {
    static func descriptor(
        for reason: AXSelectionReadFailureReason,
        detail: String,
        deduplicationKey: String,
        openSetup: @escaping @MainActor () -> Void
    ) -> BlocksNotificationDescriptor? {
        guard !TranslationSelectionFailurePresentation.isSilentManualInput(reason) else {
            return nil
        }
        switch reason {
        case .focusedElementUnavailable, .selectionUnavailable, .emptySelection:
            // A selection attempt is different from opening ordinary manual
            // input. Keep its explanation local, informational, and actionable
            // without suggesting that healthy pairing/permissions be reset.
            return BlocksNotificationDescriptor(
                level: .info,
                title: L10n.string("translation.selection.unavailable"),
                deduplicationKey: deduplicationKey,
                systemImage: "text.cursor"
            )
        default:
            break
        }
        let setup: (title: String, action: String)?
        let completeSetup = "translation.selection.status.completeSetup"
        switch reason {
        case .agentUnavailable:
            setup = ("translation.selection.status.disconnected", "translation.selection.status.connectHelper")
        case .agentRequiresApproval:
            setup = ("translation.selection.status.pairingRequired", completeSetup)
        case .accessibilityPermissionDenied:
            setup = ("translation.selection.status.permissionRequired", "translation.selection.status.openPermission")
        case .agentInstallationConflict:
            setup = ("translation.selection.status.installationConflict", completeSetup)
        case .agentVersionOutdated:
            setup = ("translation.selection.status.updateRequired", completeSetup)
        case .agentConnectionFailed:
            setup = ("translation.selection.status.connectionFailed", completeSetup)
        default:
            setup = nil
        }
        if let setup {
            return BlocksNotificationDescriptor(
                level: .info,
                title: L10n.string(setup.title),
                detail: detail,
                dismissPolicy: .manual,
                deduplicationKey: deduplicationKey,
                action: BlocksNotificationAction(
                    title: L10n.string(setup.action),
                    handler: openSetup
                ),
                systemImage: "text.cursor"
            )
        }
        return BlocksNotificationDescriptor(
            level: .warning,
            title: L10n.string("translation.panel.operationFailed"),
            detail: detail,
            deduplicationKey: deduplicationKey
        )
    }
}

struct TranslationFloatingPanelView: View {
    private static let automaticTargetTag = "__blocks_auto_target__"
    private static let selectionReadingNotificationKey =
        "translation.selection.reading"
    private static let selectionFailureNotificationKey =
        "translation.selection.failure"
    private static let operationErrorNotificationKey =
        "translation.operation.error"
    @ObservedObject var model: TranslationPanelSessionModel
    let actions: TranslationPanelActions
    @ObservedObject var notificationState:
        BlocksNotificationPresentationState
    var pluginManager: BlocksNativePluginManager?
    var pluginRuntime: BlocksPluginRuntimeCoordinator?
    @ObservedObject var resultOrderDragCoordinator:
        TranslationServiceOrderDragCoordinator
    var onLanguageMenuTrackingChange: (String, Bool) -> Void = { _, _ in }
    var onFeedbackDetailInteractionChange: (Bool) -> Void = { _ in }
    let onExit: () -> Void
    let onClose: () -> Void

    @StateObject private var preparationController = AppleTranslationPreparationController()
    @StateObject private var speechController = TranslationSpeechController()
    @State private var sourceEditorHasDisplayedText = false
    @State private var feedbackHeight: CGFloat = 0

    private var targetLanguageSections: TranslationLanguageMenuSections {
        TranslationLanguagePreferences.menuSections(
            available: model.supportedLanguages,
            current: model.targetLanguage
        )
    }

    private var sourceLanguageSections: TranslationLanguageMenuSections {
        TranslationLanguagePreferences.menuSections(
            available: model.supportedSourceLanguages,
            current: model.sourceLanguage
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(
                    height: TranslationPanelMetrics.headerTotalHeight
                )

            Divider()

            translationContent
        }
        .frame(
            minWidth: TranslationPanelMetrics.minimumWidth,
            minHeight: TranslationPanelMetrics.minimumHeight
        )
        // The content header already supplies its own drag lane. Consume the
        // transparent titlebar inset, while retaining native window corners.
        .ignoresSafeArea(.container, edges: .top)
        .background(BlocksWindowGlassConfigurator())
        // This is a titled, resizable AppKit window: its system frame owns
        // the outer corners. Do not overlap it with a second glass rim whose
        // custom radius differs from the system window contour.
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            ZStack {
                AppleTranslationPreparationHost(controller: preparationController)
                AppleTranslationRuntimeHost(controller: model.appleRuntimeController)
            }
        }
        .onAppear {
            model.beginSupportedLanguagesConsumer()
            if model.shouldRunOnPresentation {
                model.runImmediately()
            } else if model.inputSource == .manual {
                model.requestSourceFocus()
            }
        }
        .onExitCommand(perform: onExit)
        .onChange(of: model.runPhase) { _, phase in
            if let message = phase.accessibilityMessage {
                TranslationAccessibilityAnnouncer.announce(message)
            }
        }
        .onChange(of: model.selectionReadState, initial: true) {
            _, state in
            updateSelectionNotification(for: state)
        }
        .onChange(of: model.operationError, initial: true) {
            _, operationError in
            updateOperationErrorNotification(operationError)
        }
        .onChange(of: model.ocrState) { _, state in
            if let message = state.accessibilityMessage {
                TranslationAccessibilityAnnouncer.announce(message)
            }
        }
        .onChange(of: model.sourceText) { _, _ in
            speechController.stop()
        }
        .onChange(of: model.sourceLanguage) { _, _ in
            speechController.stop()
        }
        .onChange(of: model.targetLanguage) { _, _ in
            speechController.stop()
        }
        .onDisappear {
            model.endSupportedLanguagesConsumer()
            resultOrderDragCoordinator.endSession()
            preparationController.cancel()
            speechController.stop()
        }
    }

    private var translationContent: some View {
        TranslationPanelContentLayout(
            inputSource: model.inputSource,
            sourceText: model.sourceText,
            feedbackHeight: notificationState.current == nil ? 0 : feedbackHeight,
            sourceContent: { editorHeight in
                sourceSection(editorHeight: editorHeight)
            },
            languageContent: {
                languageBar
            },
            resultsContent: {
                resultsSection
            }
        )
    }

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(L10n.string("translation.panel.title"), systemImage: "character.bubble")
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
                    .help(sourceTitle)

                Spacer(minLength: 8)
            }
            .frame(
                maxWidth: .infinity,
                minHeight: TranslationPanelMetrics.headerTotalHeight,
                maxHeight: TranslationPanelMetrics.headerTotalHeight,
                alignment: .leading
            )
            .padding(.leading, TranslationPanelMetrics.contentInset)
            .padding(.trailing, 8)
            .overlay {
                // The title lane includes its full vertical and leading
                // padding. Controls remain a disjoint sibling, so making the
                // blank lane generous does not capture button or text events.
                TranslationPanelWindowDragArea(
                    height: TranslationPanelMetrics.headerTotalHeight
                )
            }

            BlocksCompactActionGroup {
                if let pluginManager, let pluginRuntime {
                    BlocksPluginUISlotHost(
                        manager: pluginManager,
                        runtime: pluginRuntime,
                        slot: .translationPanelAction,
                        context: [
                            "session_id": .string(model.id.uuidString),
                            "input_source": .string(
                                model.inputSource.rawValue
                            ),
                        ]
                    )
                }

                BlocksCompactIconButton(
                    systemImage: isFavorite ? "star.fill" : "star",
                    label: favoriteActionTitle,
                    isEnabled: model.canFavorite,
                    isSelected: isFavorite
                ) {
                    if isFavorite {
                        actions.openFavorites()
                    } else {
                        Task {
                            presentFavoriteResult(await model.favorite())
                        }
                    }
                }
                .accessibilityIdentifier("translation.panel.favorite")
                .accessibilityValue(
                    L10n.string(
                        isFavorite
                            ? "translation.favorite.state.saved"
                            : "translation.favorite.state.notSaved"
                    )
                )

                BlocksCompactIconButton(
                    systemImage: model.isPinned ? "pin.fill" : "pin",
                    label: pinActionTitle,
                    isSelected: model.isPinned
                ) {
                    model.isPinned.toggle()
                }
                .accessibilityIdentifier("translation.panel.pin")
                .accessibilityValue(
                    L10n.string(
                        model.isPinned
                            ? "translation.panel.pin.state.pinned"
                            : "translation.panel.pin.state.unpinned"
                    )
                )

                BlocksCompactIconButton(
                    systemImage: "gearshape",
                    label: L10n.string("menu.settings")
                ) {
                    actions.openTranslationSettings()
                }

                BlocksCompactIconButton(
                    systemImage: "xmark",
                    label: L10n.string("common.close"),
                    emphasis: .destructive,
                    action: onClose
                )
                .accessibilityIdentifier("translation.panel.close")
            }

            TranslationPanelWindowDragArea(
                height: TranslationPanelMetrics.headerTotalHeight
            )
            .frame(width: TranslationPanelMetrics.contentInset)
        }
        .frame(height: TranslationPanelMetrics.headerTotalHeight)
    }

    private var isFavorite: Bool {
        model.isFavorite
    }

    private var favoriteActionTitle: String {
        L10n.string(
            isFavorite
                ? "translation.favorite.open"
                : "translation.favorite.action"
        )
    }

    private var pinActionTitle: String {
        L10n.string(
            model.isPinned
                ? "translation.panel.unpin"
                : "translation.panel.pin"
        )
    }

    private func sourceSection(editorHeight: CGFloat) -> some View {
        VStack(
            alignment: .leading,
            spacing: TranslationPanelSourceLayout.sourceEditorSpacing
        ) {
            HStack(
                spacing: TranslationPanelMetrics.sourceHeaderSpacing
            ) {
                Text(L10n.string("translation.panel.source"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()

                if model.inputSource == .screenshotOCR {
                    ocrInlineStatus
                        .frame(
                            minWidth:
                                TranslationPanelMetrics
                                    .ocrStatusMinimumWidth,
                            idealWidth:
                                TranslationPanelMetrics
                                    .ocrStatusIdealWidth,
                            maxWidth:
                                TranslationPanelMetrics
                                    .ocrStatusIdealWidth,
                            alignment: .leading
                        )
                        .layoutPriority(0)
                }

                Spacer(minLength: 4)

                if model.inputSource == .screenshotOCR {
                    BlocksCompactIconButton(
                        systemImage: "viewfinder",
                        label: L10n.string(
                            "translation.screenshot.retake"
                        )
                    ) {
                        actions.retakeScreenshot()
                    }
                    .accessibilityIdentifier("translation.panel.retake")
                }

                if !model.sourceText.isEmpty {
                    Text(
                        TranslationLocalizedFormat.characterCount(
                            model.sourceText.count
                        )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                }
            }
            // OCR actions stay in the trailing lane. The
            // text-line frame anchors their larger hit targets upward, so they
            // remain an overlay rather than increasing the source section or
            // touching the editor below.
            .frame(
                height:
                    TranslationPanelSourceLayout
                        .sourceHeaderHeight(for: model.inputSource),
                alignment: .bottom
            )

            if let descriptor = notificationState.current?.descriptor {
                TranslationPanelInlineFeedbackView(
                    state: notificationState,
                    alternativeText: descriptor.deduplicationKey == Self.selectionFailureNotificationKey
                        && descriptor.action != nil
                        ? L10n.string("translation.selection.status.alternatives") : nil,
                    onDetailInteractionChange: onFeedbackDetailInteractionChange
                )
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: TranslationPanelFeedbackHeightKey.self,
                                value: geometry.size.height
                            )
                        }
                    }
                    .onPreferenceChange(TranslationPanelFeedbackHeightKey.self) {
                        feedbackHeight = $0
                    }
            }

            ZStack(alignment: .topLeading) {
                TranslationSourceTextEditor(
                    text: model.sourceText,
                    focusRequest: model.sourceFocusRequest,
                    onTextChange: {
                        model.updateSourceTextFromUser($0)
                    },
                    onDisplayedTextChange: {
                        sourceEditorHasDisplayedText = $0
                    },
                    onCompositionChange: {
                        model.updateSourceCompositionState($0)
                    }
                )
                    .frame(height: editorHeight)
                    .accessibilityLabel(
                        L10n.string("translation.panel.sourceEditor")
                    )
                    .accessibilityIdentifier(
                        "translation.panel.sourceEditor"
                    )

                if model.sourceText.isEmpty,
                   !sourceEditorHasDisplayedText {
                    Text(L10n.string("translation.panel.emptyInput"))
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 5)
                        .padding(.top, TranslationPanelSourceLayout.editorTextVerticalInset + 2)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func selectionFailureMessage(
        _ reason: AXSelectionReadFailureReason
    ) -> String {
        switch reason {
        case .accessibilityPermissionDenied:
            L10n.string("translation.selection.permission.detail")
        case .agentUnavailable:
            L10n.string("translation.selection.agentUnavailable")
        case .agentInstallationConflict:
            L10n.string("translation.selectionHelper.error.installationConflict")
        case .agentRequiresApproval:
            L10n.string("translation.selection.agentRequiresApproval")
        case .agentVersionOutdated:
            L10n.string("translation.selectionHelper.error.outdated")
        case .agentConnectionFailed:
            L10n.string("translation.selection.agentConnectionFailed")
        case .targetExited:
            L10n.string("translation.selection.targetExited")
        case .timedOut:
            L10n.string("translation.selection.timedOut")
        case .selectionTooLarge:
            L10n.string("translation.selection.selectionTooLarge")
        case .passwordField:
            L10n.string("translation.selection.password")
        case .cancelled:
            L10n.string("translation.selection.unavailable")
        case .noFrontmostApplication,
             .blocksIsFrontmost,
             .focusedElementUnavailable,
             .selectionUnavailable,
             .emptySelection:
            L10n.string("translation.selection.unavailable")
        }
    }

    private var languageBar: some View {
        HStack(spacing: 10) {
            TranslationLanguageMenuPicker(
                title: L10n.string("translation.panel.sourceLanguage"),
                identifier: "translation.panel.sourceLanguage",
                entries: languageMenuEntries(
                    automaticTitle: automaticSourceTitle,
                    automaticValue: "",
                    sections: sourceLanguageSections
                ),
                selection: model.sourceLanguage?.rawValue ?? "",
                onSelection: {
                    notificationState.dismiss(
                        deduplicationKey: "translation.language.swap.automaticSource"
                    )
                    model.updateSourceLanguage(
                        $0.isEmpty ? nil : TranslationLanguageTag($0)
                    )
                },
                onTrackingChange: {
                    onLanguageMenuTrackingChange("source", $0)
                }
            )
            .frame(maxWidth: .infinity)

            BlocksCompactIconButton(
                systemImage: "arrow.left.arrow.right",
                label: L10n.string(
                    "translation.panel.swapLanguages"
                ),
                density: .micro,
                showsHelp: false
            ) {
                if model.sourceLanguage == nil {
                    notificationState.present(BlocksNotificationDescriptor(
                        level: .info,
                        title: automaticSourceSwapHint,
                        deduplicationKey: "translation.language.swap.automaticSource"
                    ))
                } else {
                    model.swapLanguagesAndRun()
                }
            }
            .help(model.sourceLanguage == nil ? automaticSourceSwapHint : L10n.string("translation.panel.swapLanguages"))
            .accessibilityHint(model.sourceLanguage == nil ? automaticSourceSwapHint : "")
            .accessibilityIdentifier("translation.panel.swapLanguages")

            TranslationLanguageMenuPicker(
                title: L10n.string("translation.panel.targetLanguage"),
                identifier: "translation.panel.targetLanguage",
                entries: languageMenuEntries(
                    automaticTitle: automaticTargetTitle,
                    automaticValue: Self.automaticTargetTag,
                    sections: targetLanguageSections
                ),
                selection: model.usesAutomaticTarget
                    ? Self.automaticTargetTag
                    : model.targetLanguage.rawValue,
                onSelection: { value in
                    if value == Self.automaticTargetTag {
                        model.enableAutomaticTarget()
                        return
                    }
                    guard let target = TranslationLanguageTag(value) else { return }
                    model.updateTargetLanguage(target)
                },
                onTrackingChange: {
                    onLanguageMenuTrackingChange("target", $0)
                }
            )
            .frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, TranslationPanelMetrics.contentInset)
        .frame(height: TranslationPanelSourceLayout.languageBarHeight)
    }

    private var automaticSourceSwapHint: String {
        L10n.string("translation.panel.swapLanguages.automaticSourceHint")
    }

    private func languageMenuEntries(
        automaticTitle: String,
        automaticValue: String,
        sections: TranslationLanguageMenuSections
    ) -> [TranslationLanguageMenuEntry] {
        var entries = [TranslationLanguageMenuEntry(title: automaticTitle, value: automaticValue)]
        for (key, languages) in [
            ("translation.language.common", sections.common),
            ("translation.language.all", sections.all),
        ] where !languages.isEmpty {
            entries.append(TranslationLanguageMenuEntry(title: L10n.string(key), value: nil))
            entries += languages.map {
                TranslationLanguageMenuEntry(
                    title: TranslationLanguagePreferences.localizedName(for: $0),
                    value: $0.rawValue
                )
            }
        }
        return entries
    }

    private var automaticSourceTitle: String {
        guard model.sourceLanguage == nil,
              let language = model.snapshot?.direction.source else {
            return L10n.string("language.auto")
        }
        return TranslationLanguagePreferences.localizedName(for: language)
            + " · " + L10n.string("language.auto")
    }

    private var automaticTargetTitle: String {
        guard model.usesAutomaticTarget else {
            return L10n.string("translation.language.automaticTarget")
        }
        return TranslationLanguagePreferences.localizedName(for: model.targetLanguage)
            + " · " + L10n.string("language.auto")
    }

    @ViewBuilder
    private var resultsSection: some View {
        if let snapshot = model.snapshot,
           !model.resultStates.isEmpty {
            let resultStates = model.resultStates
            LazyVStack(spacing: 0) {
                ForEach(
                    Array(resultStates.enumerated()),
                    id: \.element.serviceID
                ) { index, resultState in
                    TranslationPanelResultStateReader(
                        state: resultState
                    ) { result in
                        resultCard(
                            result,
                            index: index,
                            resultCount: resultStates.count,
                            snapshot: snapshot
                        )
                        if index < resultStates.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        } else if model.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            passiveResultsArea
        } else if model.runPhase == .debouncing {
            translationActivity(
                L10n.string("translation.status.debouncing")
            )
        } else if model.runPhase == .running {
            translationActivity(
                L10n.string("translation.status.running")
            )
        } else if model.runPhase == .noServices {
            BlocksStateView(
                kind: .information,
                title: L10n.string(
                    "translation.service.noneEnabled"
                ),
                detail: L10n.string(
                    "translation.service.noneEnabledDetail"
                ),
                actionTitle: L10n.string("menu.settings"),
                action: actions.openTranslationSettings
            )
            .frame(
                maxWidth: .infinity,
                minHeight: TranslationPanelMetrics.passiveContentHeight
            )
        } else {
            passiveResultsArea
        }
    }

    private var passiveResultsArea: some View {
        Color.clear
            .frame(
                maxWidth: .infinity,
                minHeight: TranslationPanelMetrics.passiveContentHeight
            )
            // Result cards own their text selection and interactions.
            .overlay(TranslationPanelWindowDragArea())
            .accessibilityHidden(true)
    }

    private func resultCard(
        _ result: TranslationResultSnapshot,
        index: Int,
        resultCount: Int,
        snapshot: TranslationSessionSnapshot
    ) -> some View {
        let recovery = TranslationResultRecoveryPolicy.resolve(
            errorCode: result.errorCode
        )
        let prepareLanguage: (() -> Void)?
        if recovery.shouldDownloadLanguage {
            prepareLanguage = {
                prepareAppleLanguage(
                    for: snapshot,
                    serviceID: result.service.id
                )
            }
        } else {
            prepareLanguage = nil
        }
        let openSettings: (() -> Void)?
        if recovery.shouldOpenSettings {
            openSettings = {
                actions.openTranslationSettings()
            }
        } else {
            openSettings = nil
        }

        return TranslationResultCard(
            result: result,
            isSpeaking: speechController.isSpeaking(resultID: result.id),
            isPreparingLanguage:
                recovery.shouldDownloadLanguage
                    && preparationController.isPreparing,
            canRetry: result.isRetryable ?? recovery.canRetry,
            onCopy: {
                await copyResultText(result.translatedText)
            },
            onSpeak: {
                speechController.toggleSpeaking(
                    resultID: result.id,
                    text: result.translatedText,
                    language: snapshot.direction.target
                )
            },
            onRetry: {
                model.retry(serviceID: result.service.id)
            },
            onPrepareAppleLanguage: prepareLanguage,
            onOpenSettings: openSettings,
            canMoveUp: index > 0,
            canMoveDown: index < resultCount - 1,
            onMoveUp: {
                model.moveResultServiceUp(result.service.id)
            },
            onMoveDown: {
                model.moveResultServiceDown(result.service.id)
            },
            onPerformDrop: { target in
                model.moveResultService(
                    serviceID: target.sourceServiceID,
                    relativeTo: target.destinationServiceID,
                    placement: target.placement
                )
            },
            dragCoordinator: resultOrderDragCoordinator,
            activeDropPlacement:
                resultOrderDragCoordinator.target?
                    .destinationServiceID
                    == result.service.id
                    ? resultOrderDragCoordinator.target?.placement
                    : nil,
            isBeingDragged:
                resultOrderDragCoordinator.activeServiceID
                    == result.service.id,
            pluginDetail: translationPluginResultDetail(result)
        )
    }

    private func translationPluginResultDetail(
        _ result: TranslationResultSnapshot
    ) -> AnyView? {
        guard let pluginManager, let pluginRuntime else { return nil }
        return AnyView(
            BlocksPluginUISlotHost(
                manager: pluginManager,
                runtime: pluginRuntime,
                slot: .translationResultDetail,
                context: [
                    "session_id": .string(model.id.uuidString),
                    "service_id": .string(result.service.id),
                    "state": .string(result.state.rawValue),
                ],
                protectedContext: [
                    "source_text": .string(model.sourceText),
                    "translated_text": .string(result.translatedText),
                ],
                requiredDataPermission: .translationContent
            )
        )
    }

    @MainActor
    private func copyResultText(_ text: String) async -> Bool {
        let outcome = await actions.copyText(text)
        switch outcome {
        case .copiedAndRecorded:
            return true
        case .copiedWithoutHistory:
            notificationState.present(
                BlocksNotificationDescriptor(
                    level: .warning,
                    title: L10n.string(
                        "translation.notification.copiedHistoryUnavailable"
                    )
                )
            )
            return true
        case .failed:
            notificationState.present(
                BlocksNotificationDescriptor(
                    level: .error,
                    title: L10n.string(
                        "translation.notification.copyFailed"
                    )
                )
            )
            return false
        }
    }

    private func translationActivity(_ title: String) -> some View {
        BlocksStateView(kind: .loading, title: title)
        .frame(
            maxWidth: .infinity,
            minHeight: TranslationPanelMetrics.passiveContentHeight
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private var ocrInlineStatus: some View {
        switch model.ocrState {
        case .notApplicable:
            Color.clear
                .frame(height: TranslationPanelMetrics.compactIconHitTarget)
                .accessibilityHidden(true)
        case .recognizing:
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.string("translation.screenshot.recognizing"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
        case let .recognized(lineCount, _):
            let summary = TranslationLocalizedFormat.ocrLines(lineCount)
            Label(
                summary,
                systemImage: "checkmark.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(summary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(summary)
        case let .failed(_, message):
            Label(
                message,
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(message)
            .accessibilityLabel(message)
        }
    }

    private var sourceTitle: String {
        switch model.inputSource {
        case .manual:
            L10n.string("translation.source.manual")
        case .selection:
            L10n.string("translation.source.selection")
        case .screenshotOCR:
            L10n.string("translation.source.screenshot")
        case .clipboardRecord:
            L10n.string("translation.source.clipboard")
        }
    }

    private var sourceSystemImage: String {
        switch model.inputSource {
        case .manual: "text.cursor"
        case .selection: "selection.pin.in.out"
        case .screenshotOCR: "viewfinder"
        case .clipboardRecord: "doc.on.clipboard"
        }
    }

    private func prepareAppleLanguage(
        for snapshot: TranslationSessionSnapshot,
        serviceID: String
    ) {
        preparationController.prepare(
            input: snapshot.input,
            direction: snapshot.direction
        ) { result in
            guard model.snapshot?.id == snapshot.id else {
                return
            }
            switch result {
            case .success:
                model.retry(serviceID: serviceID)
            case let .failure(error) where error is CancellationError:
                return
            case let .failure(error):
                Logger(
                    subsystem: "app.blocks.app",
                    category: "TranslationPanel"
                ).error(
                    "Apple language preparation failed: \(String(describing: error), privacy: .public)"
                )
                notificationState.present(
                    BlocksNotificationDescriptor(
                        level: .error,
                        title:
                            TranslationErrorPresentation.notificationTitle(
                                for: error
                            ),
                        detail: TranslationErrorPresentation.message(for: error)
                    )
                )
            }
        }
    }

    private func presentFavoriteResult(_ succeeded: Bool) {
        notificationState.present(
            BlocksNotificationDescriptor(
                level: succeeded ? .success : .error,
                title: L10n.string(
                    succeeded
                        ? "translation.notification.favorited"
                        : "translation.notification.favoriteFailed"
                ),
                detail: succeeded ? nil : model.operationError,
                presentationStyle:
                    succeeded ? .compactConfirmation : .standard,
                systemImage: succeeded ? "star.fill" : nil
            )
        )
    }

    private func updateSelectionNotification(
        for state: TranslationSelectionReadState
    ) {
        switch state {
        case .reading:
            notificationState.dismiss(
                deduplicationKey:
                    Self.selectionFailureNotificationKey
            )
            notificationState.present(
                BlocksNotificationDescriptor(
                    level: .info,
                    title: L10n.string(
                        "translation.selection.reading"
                    ),
                    showsIndeterminateProgress: true,
                    dismissPolicy: .manual,
                    deduplicationKey:
                        Self.selectionReadingNotificationKey
                )
            )
        case .notApplicable, .selected:
            notificationState.dismiss(
                deduplicationKey:
                    Self.selectionReadingNotificationKey
            )
            notificationState.dismiss(
                deduplicationKey:
                    Self.selectionFailureNotificationKey
            )
        case let .unavailable(reason):
            notificationState.dismiss(
                deduplicationKey:
                    Self.selectionReadingNotificationKey
            )
            if let descriptor = TranslationPanelSelectionFeedback.descriptor(
                for: reason,
                detail: selectionFailureMessage(reason),
                deduplicationKey: Self.selectionFailureNotificationKey,
                openSetup: actions.openSelectionHelperSettings
            ) {
                notificationState.present(descriptor)
            } else {
                notificationState.dismiss(
                    deduplicationKey: Self.selectionFailureNotificationKey
                )
            }
        }
    }

    private func updateOperationErrorNotification(
        _ operationError: String?
    ) {
        guard let operationError,
              !operationError.isEmpty else {
            notificationState.dismiss(
                deduplicationKey:
                    Self.operationErrorNotificationKey
            )
            return
        }
        notificationState.present(
            BlocksNotificationDescriptor(
                level: .warning,
                title: L10n.string(
                    "translation.panel.operationFailed"
                ),
                detail: operationError,
                deduplicationKey:
                    Self.operationErrorNotificationKey
            )
        )
    }

}
