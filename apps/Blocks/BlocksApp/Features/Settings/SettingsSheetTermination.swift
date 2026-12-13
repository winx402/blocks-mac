import AppKit
import SwiftUI

/// Only opt in sheets whose editors report changes that would be lost on quit.
/// Nested controls report a Boolean, never their contents or credentials.
private struct PendingSheetWork: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

extension View {
    func protectsSheetWork(_ pending: Bool) -> some View {
        transformPreference(PendingSheetWork.self) { $0 = $0 || pending }
    }

    func allowsQuitWhenIdle(busy: Bool = false) -> some View {
        backgroundPreferenceValue(PendingSheetWork.self) { pending in
            SheetTerminationBridge(protected: pending || busy)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

/// AppKit checks modal windows before applicationShouldTerminate. Leave normal
/// windows, unrelated sheets and the normal application shutdown path alone.
@MainActor
private struct SheetTerminationBridge: NSViewRepresentable {
    let protected: Bool

    func makeNSView(context: Context) -> Attachment {
        let view = Attachment(frame: .zero)
        view.protected = protected
        return view
    }

    func updateNSView(_ view: Attachment, context: Context) {
        view.protected = protected
        view.apply()
    }

    static func dismantleNSView(_ view: Attachment, coordinator: ()) {
        view.detach()
    }

    final class Attachment: NSView {
        var protected = false
        private weak var sheet: NSWindow?
        private var original = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            sheet = window
            original = window.preventsApplicationTerminationWhenModal
            NotificationCenter.default.addObserver(self, selector: #selector(didBecomeKey(_:)),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            apply()
            // SwiftUI can attach the content before AppKit sets sheetParent.
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        @objc private func didBecomeKey(_ note: Notification) { apply() }

        func apply() {
            guard let sheet, sheet.isSheet || sheet.sheetParent != nil else { return }
            let prevent = protected || sheet.isDocumentEdited
            if sheet.preventsApplicationTerminationWhenModal != prevent {
                sheet.preventsApplicationTerminationWhenModal = prevent
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            if let sheet, sheet.isSheet || sheet.sheetParent != nil {
                sheet.preventsApplicationTerminationWhenModal = original
            }
            sheet = nil
        }
    }
}
