import BlocksCore
import SwiftUI

struct FeedbackComposerView: View {
    var report: FeedbackReport? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller = FeedbackController.shared
    @State private var draft = FeedbackComposerDraft()
    @State private var validationMessage: String?

    var body: some View {
        SettingsSheetScaffold(
            title: L10n.string(report == nil ? "feedback.manual.title" : "feedback.latest.title"),
            detail: L10n.string("feedback.consent.public")
        ) {
            SettingsFormRow(
                title: FeedbackPolicy.repositoryURL,
                detail: L10n.format("feedback.consent.account",
                    draft.confirmation?.account ?? controller.account ?? L10n.string("feedback.account.none"))
            ) {
                Button(L10n.string("feedback.refreshAccount")) {
                    draft.invalidatePreview()
                    validationMessage = nil
                    Task { await controller.refreshComposerAccount() }
                }
                .disabled(controller.isBusy || controller.issueURL != nil)
            }
            if let preview = draft.confirmation?.preview {
                SettingsReadOnlyRow(title: preview.title, detail: preview.body)
            } else if let report {
                SettingsReadOnlyRow(title: report.publicTitle, detail: report.publicBody)
            } else {
                SettingsTextFieldRow(title: L10n.string("feedback.composer.title"), detail: nil, text: $draft.title)
                SettingsReadOnlyRow(title: L10n.string("feedback.composer.body"), detail: L10n.string("feedback.manual.detail"))
                TextEditor(text: $draft.body)
                    .font(.body)
                    .accessibilityLabel(L10n.string("feedback.composer.body"))
                    .frame(minHeight: SettingsLayout.rowMinHeight * 3)
            }
            SettingsFeedbackSlot(feedback: validationMessage.map {
                SettingsFeedbackDescriptor(kind: .warning, title: L10n.string("feedback.section"), detail: $0)
            } ?? controller.composerFeedback)
            if let url = controller.issueURL, let destination = URL(string: url) {
                Link(L10n.string("feedback.openIssue"), destination: destination)
            }
        } actions: {
            Button(L10n.string("feedback.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                .disabled(controller.isBusy && controller.composerStatusCode != "checking_account")
            if let confirmation = draft.confirmation {
                if report == nil {
                    Button(L10n.string("feedback.edit")) { draft.invalidatePreview() }
                        .disabled(controller.isBusy || controller.issueURL != nil)
                }
                Button(L10n.string("feedback.submitPublic")) {
                    guard let account = confirmation.account, account == controller.account else { return }
                    if let report { controller.submitLatest(id: report.id, expectedAccount: account) }
                    else { controller.create(title: draft.title, body: draft.body, expectedAccount: account) }
                }
                .disabled(controller.isBusy || confirmation.account == nil
                    || confirmation.account != controller.account || controller.issueURL != nil)
            } else {
                Button(L10n.string("feedback.preview")) {
                    showPreview()
                }
                .disabled(controller.isBusy
                    || (report == nil && draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .allowsQuitWhenIdle(busy: controller.isBusy || (controller.issueURL == nil && (!draft.title.isEmpty || !draft.body.isEmpty)))
        .onAppear {
            controller.prepareComposer()
            if report != nil { showPreview() }
        }
        .onChange(of: draft.title) { _, _ in validationMessage = nil }
        .onChange(of: draft.body) { _, _ in validationMessage = nil }
        .onChange(of: controller.composerStatusCode) { _, code in
            if code == "account_changed" || code == "authentication_required" || code == "gh_missing" {
                draft.invalidatePreview()
            }
        }
    }

    private func showPreview() {
        do {
            let preview: FeedbackPreview
            if let report {
                preview = FeedbackPreview(title: report.publicTitle, body: report.publicBody)
            } else {
                preview = try controller.preview(title: draft.title, body: draft.body)
            }
            draft.confirm(preview, account: controller.account)
            validationMessage = nil
        } catch {
            validationMessage = FeedbackController.statusText(
                for: (error as? FeedbackFailure)?.code ?? "feedback_unavailable",
                fromComposer: true
            )
        }
    }
}

struct FeedbackComposerDraft {
    struct Confirmation {
        let preview: FeedbackPreview
        let account: String?
    }

    var title = ""
    var body = ""
    private(set) var confirmation: Confirmation?

    mutating func confirm(_ preview: FeedbackPreview, account: String?) {
        confirmation = Confirmation(preview: preview, account: account)
    }

    mutating func invalidatePreview() {
        confirmation = nil
    }
}
