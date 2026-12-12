import AppKit

enum AppSection: String, CaseIterable, Identifiable {
    case screenshot
    case clipboardSettings
    case clipboardPrivacy
    case translationSettings
    case translationFavorites
    case shortcuts
    case permissions
    case providers
    case agentCLI
    case hooks
    case devices
    case dataAudit
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenshot:
            L10n.string("menu.screenshot")
        case .clipboardSettings:
            L10n.string("menu.clipboard")
        case .clipboardPrivacy:
            L10n.string("menu.clipboardPrivacy")
        case .translationSettings:
            L10n.string("menu.translation")
        case .translationFavorites:
            L10n.string("menu.translationFavorites")
        case .shortcuts:
            L10n.string("menu.shortcuts")
        case .permissions:
            L10n.string("menu.permissions")
        case .providers:
            L10n.string("menu.providers")
        case .agentCLI:
            L10n.string("menu.agentCLI")
        case .hooks:
            L10n.string("menu.hooks")
        case .devices:
            L10n.string("devices.section.title")
        case .dataAudit:
            L10n.string("menu.dataAudit")
        case .settings:
            L10n.string("settings.general.title")
        }
    }

    var systemImage: String {
        switch self {
        case .screenshot:
            "camera.viewfinder"
        case .clipboardSettings:
            "doc.on.clipboard.fill"
        case .clipboardPrivacy:
            "hand.raised.fill"
        case .translationSettings:
            "character.book.closed.fill"
        case .translationFavorites:
            "star.bubble.fill"
        case .shortcuts:
            "keyboard"
        case .permissions:
            "lock.shield"
        case .providers:
            "point.3.connected.trianglepath.dotted"
        case .agentCLI:
            "terminal"
        case .hooks:
            "puzzlepiece.extension"
        case .devices:
            "desktopcomputer"
        case .dataAudit:
            "list.bullet.rectangle.portrait"
        case .settings:
            "gearshape"
        }
    }

    var settingsGroup: SettingsSidebarGroupID {
        switch self {
        case .screenshot, .clipboardSettings, .clipboardPrivacy, .devices,
             .translationSettings, .translationFavorites: .tools
        case .shortcuts, .permissions: .system
        case .providers, .agentCLI, .hooks: .intelligence
        case .dataAudit: .data
        case .settings: .app
        }
    }

    var settingsIconSystemImage: String {
        switch self {
        case .screenshot: "camera"
        case .clipboardSettings: "clipboard"
        case .translationSettings: "character.bubble"
        case .translationFavorites: "star"
        case .providers: "sparkles"
        case .permissions: "lock"
        case .dataAudit: "list.bullet.rectangle"
        default: systemImage
        }
    }

    func settingsIconPointSize(for side: CGFloat) -> CGFloat {
        switch self {
        case .devices, .shortcuts, .agentCLI, .dataAudit: side * 0.58
        default: side * 0.64
        }
    }
}

enum SettingsSidebarGroupID: String, CaseIterable {
    case tools, system, intelligence, data, app

    func iconColor(dark: Bool) -> NSColor {
        let rgb: Int = switch self {
        case .tools: dark ? 0x72B9FF : 0x216AC1
        case .system: dark ? 0xF8AC76 : 0xAB531D
        case .intelligence: dark ? 0xB7A1FF : 0x714AC0
        case .data: dark ? 0x68CFC0 : 0x09786E
        case .app: dark ? 0xBEC8D6 : 0x4F6077
        }
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
