import BlocksCore
import SwiftUI

struct FeedbackSettingsSection: View {
    @ObservedObject private var controller = FeedbackController.shared
    private struct ConsentContext: Identifiable {
        let id = UUID()
        let account: String
    }
    @State private var consentContext: ConsentContext?
    @State private var showComposer = false
    @State private var showLatest = false

    var body: some View {
        SettingsSection(title: L10n.string("feedback.section")) {
            SettingsToggleRow(title: L10n.string("feedback.automatic.title"),
                              detail: L10n.string("feedback.automatic.detail"),
                              isOn: Binding(get: { controller.consent.enabled }, set: { enabled in
                if enabled {
                    consentContext = ConsentContext(account: controller.account ?? "")
                } else { controller.setAutomatic(false) }
            }))
            .disabled(controller.isBusy)

            SettingsRowDivider()
            SettingsStatusRow(title: L10n.string("feedback.account.title"),
                              detail: controller.account ?? L10n.string("feedback.account.none"),
                              status: SettingsRowStatus(kind: .information, message: controller.statusText)) {
                Button(L10n.string("feedback.refresh")) { controller.refresh() }
                    .disabled(controller.isBusy)
            }
            if controller.latest != nil {
                SettingsRowDivider()
                SettingsFormRow(title: L10n.string("feedback.latest.title"), detail: L10n.string("feedback.latest.detail")) {
                    Button(L10n.string("feedback.preview")) { showLatest = true }
                        .disabled(controller.isBusy)
                }
            }
            SettingsRowDivider()
            SettingsFormRow(title: L10n.string("feedback.manual.title")) {
                Button(L10n.string("feedback.manual.compose")) { showComposer = true }
                    .disabled(controller.isBusy)
            }
        }
        .task { controller.refresh() }
        .sheet(item: $consentContext) { context in
            SettingsSheetScaffold(
                title: L10n.string("feedback.consent.title"),
                detail: L10n.string("feedback.consent.automaticPublic")
            ) {
                SettingsReadOnlyRow(
                    title: FeedbackPolicy.repositoryURL,
                    detail: L10n.format(
                        "feedback.consent.account",
                        context.account.isEmpty ? L10n.string("feedback.account.none") : context.account
                    )
                )
                SettingsReadOnlyRow(
                    title: L10n.string("feedback.consent.fields.title"),
                    detail: L10n.string("feedback.consent.fields.summary")
                )
                SettingsReadOnlyRow(
                    title: L10n.string("feedback.consent.excludes.title"),
                    detail: L10n.string("feedback.consent.excludes")
                )
                SettingsReadOnlyRow(
                    title: L10n.string("feedback.consent.behavior.title"),
                    detail: L10n.string("feedback.consent.behavior")
                )
                DisclosureGroup {
                    SettingsSectionNote(text: L10n.string("feedback.consent.fields"))
                    SettingsSectionNote(text: L10n.string("feedback.consent.frequency"))
                } label: {
                    Text(L10n.string("feedback.consent.technicalDetails"))
                }
                .padding(.vertical, BlocksVisualTokens.Spacing.sm)
            } actions: {
                Button(L10n.string("common.cancel"), role: .cancel) { consentContext = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.string("feedback.consent.enable")) {
                    controller.setAutomatic(true, account: context.account)
                    consentContext = nil
                }
                .disabled(context.account.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .allowsQuitWhenIdle(busy: controller.isBusy)
        }
        .sheet(isPresented: $showComposer) { FeedbackComposerView() }
        .sheet(isPresented: $showLatest) {
            if let report = controller.latest { FeedbackComposerView(report: report) }
        }
    }
}
