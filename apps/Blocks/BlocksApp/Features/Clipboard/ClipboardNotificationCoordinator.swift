import AppKit
import Foundation

@MainActor
final class ClipboardNotificationCoordinator {
    let presentationState = BlocksNotificationPresentationState(isHostVisible: false)
    private let fallbackPanelPresenter: BlocksNotificationPanelPresenting

    convenience init() {
        self.init(
            fallbackPanelPresenter: BlocksNotificationPanelPresenter()
        )
    }

    init(fallbackPanelPresenter: BlocksNotificationPanelPresenting) {
        self.fallbackPanelPresenter = fallbackPanelPresenter
    }

    func setHostVisible(_ isVisible: Bool) {
        presentationState.setHostVisible(isVisible)
    }

    func capturePersistenceFailed() {
        present(
            level: .error,
            titleKey: "status.clipboardPolicyApplyFailed.title",
            detailKey: "status.clipboardPolicyApplyFailed.detail",
            deduplicationKey: "clipboard.capture.persistence"
        )
    }

    func captureUnavailable() {
        present(
            level: .warning,
            titleKey: "clipboard.captureUnavailable.title",
            detailKey: "clipboard.captureUnavailable.detail",
            deduplicationKey: "clipboard.capture.unavailable"
        )
    }

    func repositoryUnavailable() {
        present(
            level: .error,
            titleKey: "clipboard.hardening.state.unavailable.title",
            detailKey: "clipboard.hardening.state.unavailable.detail",
            deduplicationKey: "clipboard.repository.unavailable"
        )
    }

    func favoriteChanged(recordID: String, isFavorite: Bool) {
        presentationState.present(BlocksNotificationDescriptor(
            level: .success,
            title: L10n.string(isFavorite ? "status.clipboardFavorite.title" : "status.clipboardFavoriteRemoved.title"),
            deduplicationKey: "clipboard.favorite.\(recordID)"
        ))
    }

    func plainTextCopyFailed() {
        present(
            level: .error,
            titleKey: "status.clipboardPlainTextCopyFailed.title",
            detailKey: "status.clipboardPlainTextCopyFailed.detail",
            deduplicationKey: "clipboard.copy-plain-text.failed"
        )
    }

    func plainTextCopied() {
        presentationState.present(BlocksNotificationDescriptor(
            level: .success,
            title: L10n.string("status.clipboardPlainTextCopied.title"),
            deduplicationKey: "clipboard.copy-plain-text.succeeded"
        ))
    }

    /// The ordinary clipboard panel closes as soon as the Pasteboard write
    /// succeeds. Present this partial-success result in an independent HUD so
    /// it remains visible without leaking into the next panel invocation.
    func copiedWithoutAutomaticPaste(
        reason: ClipboardPasteFailureReason,
        detail: String? = nil,
        screen: NSScreen? = nil
    ) {
        fallbackPanelPresenter.present(
            BlocksNotificationDescriptor(
                level: .warning,
                title: L10n.string(
                    "status.clipboardPasteCopiedFallback.title"
                ),
                detail: detail ?? L10n.string(
                    "status.clipboardPasteCopiedFallback.detail"
                ),
                dismissPolicy: .automatic(after: 4),
                deduplicationKey:
                    "clipboard.paste.fallback.\(reason.rawValue)"
            ),
            on: screen ?? Self.screenUnderPointer(),
            avoiding: []
        )
    }

    func manualPasteAvailable(openSettings: @escaping @MainActor () -> Void) {
        fallbackPanelPresenter.present(
            BlocksNotificationDescriptor(
                level: .success,
                title: L10n.string("status.clipboard.copiedManualPaste"),
                dismissPolicy: .automatic(after: 6),
                deduplicationKey: "clipboard.paste.permission",
                action: BlocksNotificationAction(
                    title: L10n.string("status.clipboard.enableAutoPaste"),
                    handler: openSettings
                )
            ),
            on: Self.screenUnderPointer(),
            avoiding: []
        )
    }

    func dismissCopiedFallback() {
        fallbackPanelPresenter.dismiss()
    }

    func shutdown() {
        presentationState.shutdown()
        fallbackPanelPresenter.shutdown()
    }

    func recordRemoved() {
        presentationState.present(BlocksNotificationDescriptor(
            level: .success,
            title: L10n.string("status.clipboardRemoved.title"),
            deduplicationKey: "clipboard.record.removed"
        ))
    }

    func present(
        level: BlocksNotificationLevel,
        titleKey: String,
        detail: String,
        deduplicationKey: String
    ) {
        presentationState.present(BlocksNotificationDescriptor(
            level: level,
            title: L10n.string(titleKey),
            detail: detail,
            deduplicationKey: deduplicationKey
        ))
    }

    private func present(
        level: BlocksNotificationLevel,
        titleKey: String,
        detailKey: String,
        deduplicationKey: String
    ) {
        present(
            level: level,
            titleKey: titleKey,
            detail: L10n.string(detailKey),
            deduplicationKey: deduplicationKey
        )
    }

    private static func screenUnderPointer() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(location) })
            ?? NSScreen.main
    }
}
