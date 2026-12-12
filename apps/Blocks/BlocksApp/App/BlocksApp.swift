import AppKit
import BlocksCore
import BlocksScreenshotCore
import SwiftUI

/// Give every open request the same value so the WindowGroup can reuse the
/// settings window without making its closure an application termination.
enum MainWindowIdentity: String, Codable, Hashable {
    case singleton
}

/// The language session and privacy settings may be read while SwiftUI builds
/// the first scene. Resolve legacy storage before initializing any of its stores.
@main
enum BlocksApplicationEntry {
    @MainActor
    static func main() {
        do {
            try DirectPreferenceUpgrade.prepare()
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = NSLocalizedString("startup.previousData.unavailable", comment: "")
            alert.informativeText = NSLocalizedString("startup.previousData.retry", comment: "")
            alert.addButton(withTitle: NSLocalizedString("menu.quit", comment: ""))
            alert.runModal()
            return
        }
        BlocksApp.main()
    }
}

enum DirectPreferenceUpgrade {
    static let marker = "migration.directPreferences.v1"

    static func prepare() throws {
        guard BlocksRuntimeIdentity.isOfficialDirectDistribution,
              Bundle.main.bundleIdentifier == BlocksRuntimeIdentity.applicationBundleIdentifier,
              !BlocksRuntimeEnvironment.isUnitTestHost,
              ProcessInfo.processInfo.environment[StorageEnvironment.storageRootOverrideEnvironmentKey]?.isEmpty != false
        else { return }

        _ = try StorageEnvironment.applicationSupportRoot()
        let container = BlocksRuntimeIdentity.legacyOfficialContainerLibrary(
            loginHomeDirectory: FileManager.default.homeDirectoryForCurrentUser
        )
        let domain = BlocksRuntimeIdentity.applicationBundleIdentifier
        let source = container.appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent(domain + ".plist")
        try importMissingValues(from: source, into: .standard, domain: domain)
    }

    static func importMissingValues(from source: URL, into defaults: UserDefaults, domain: String) throws {
        var current = defaults.persistentDomain(forName: domain) ?? [:]
        guard current[marker] as? Bool != true else { return }
        let data: Data
        do {
            data = try Data(contentsOf: source)
        } catch CocoaError.fileReadNoSuchFile {
            defaults.set(true, forKey: marker)
            return
        }
        guard let previous = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        for (key, value) in previous where current[key] == nil {
            guard !key.hasPrefix("NS"), !key.hasPrefix("Apple"), key != "devices.ssh.readAccess" else { continue }
            current[key] = value
        }
        current[marker] = true
        defaults.setPersistentDomain(current, forName: domain)
    }
}

struct BlocksApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appModel = AppModel()
    @StateObject private var appearanceStore = AppAppearanceStore()
    @StateObject private var appUpdates = AppUpdateCoordinator.shared

    var body: some Scene {
        WindowGroup(L10n.string("app.name"), id: "main", for: MainWindowIdentity.self) { _ in
            ContentView(
                initialSection:
                    verificationSettingsMode?.appSection
            )
                .environmentObject(appModel)
                .environmentObject(appModel.clipboardStore)
                .environmentObject(appModel.providerStore)
                .environmentObject(appModel.translationStore)
                .environmentObject(appModel.translationPluginManager)
                .environmentObject(appModel.pluginRuntimeCoordinator)
                .environmentObject(appModel.permissionStore)
                .environmentObject(appModel.screenshotStore)
                .environmentObject(appModel.shortcutStore)
                .environmentObject(appearanceStore)
                .frame(minWidth: 820, minHeight: 520)
                .blocksDefaultFont()
                .task { appUpdates.startIfPossible() }
                .background {
                    MainWindowAttachmentObserver(
                        onAttach: { window in
                            appDelegate.attachMainWindow(window)
                        },
                        onDetach: { window in
                            appDelegate.detachMainWindow(window)
                        }
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } defaultValue: { .singleton }
        .defaultSize(width: 980, height: 680)
        .commands {
            SettingsSidebarCommands()
            SettingsNavigationCommands()
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                if DistributionChannel.current.supportsInAppUpdates {
                    Button(appUpdates.checkButtonTitle) {
                        appUpdates.checkForUpdates()
                    }
                    .disabled(!appUpdates.canCheckForUpdates)
                    .help(appUpdates.statusText)
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button(L10n.string("menu.settings")) {
                    appModel.openMainWindow(section: .settings)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu(L10n.string("command.menu.blocks")) {
                Button(L10n.string("menu.startScreenshot")) {
                    Task { await appModel.startSmartScreenshot() }
                }
                .disabled(!appModel.featureAvailabilityStore.screenshotEnabled)

                Button(L10n.string("menu.clipboard")) {
                    appModel.showClipboardFloatingPanel {
                        appModel.openMainWindow(section: .clipboardSettings)
                    }
                }
                .disabled(!appModel.featureAvailabilityStore.clipboardEnabled)

                Divider()

                Button(L10n.string("menu.translation")) {
                    appModel.showTranslationFloatingPanel()
                }

                Button(L10n.string("translation.screenshot.menu")) {
                    appModel.showTranslationScreenshot()
                }
                .disabled(!appModel.featureAvailabilityStore.screenshotEnabled)
            }
        }
    }

    private var verificationSettingsMode: SettingsViewMode? {
        switch ProcessInfo.processInfo.environment["BLOCKS_SETTINGS_MODE"] {
        case "clipboard":
            .clipboard
        case "clipboardPrivacy":
            .clipboardPrivacy
        case "devices":
            .devices
        case "screenshot":
            .screenshot
        default:
            nil
        }
    }
}
