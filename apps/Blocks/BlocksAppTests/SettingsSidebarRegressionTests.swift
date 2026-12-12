import AppKit
import SwiftUI
import BlocksCore
import XCTest
@testable import Blocks

@MainActor
final class SettingsSidebarRegressionTests: XCTestCase {
    func testSettingsArtworkUsesOpticalSizesAndKeepsSymbolsInsideBadge() throws {
        for section in AppSection.allCases {
            XCTAssertTrue((11...13).contains(section.settingsIconPointSize(for: 20)))
            XCTAssertNotNil(NSImage(systemSymbolName: section.settingsIconSystemImage, accessibilityDescription: nil))
            let badge = BlocksSettingsIconView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            XCTAssertTrue(badge.wantsLayer, "Reusable source-list artwork needs its own backing on cold launch")
            badge.configure(section: section, size: 20)
            badge.layoutSubtreeIfNeeded()
            let symbol = try XCTUnwrap(badge.subviews.first as? NSImageView)
            XCTAssertTrue(badge.bounds.contains(symbol.frame))
            XCTAssertNotNil(symbol.image)
            XCTAssertFalse(badge.isAccessibilityElement())
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                badge.appearance = NSAppearance(named: appearance)
                let bitmap = try XCTUnwrap(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
                badge.cacheDisplay(in: badge.bounds, to: bitmap)
                XCTAssertGreaterThan(bitmap.pixelsWide, 0)
            }
        }
        XCTAssertEqual(AppSection.shortcuts.settingsIconPointSize(for: 20), 11.6, accuracy: 0.01)
        XCTAssertEqual(AppSection.permissions.systemImage, "lock.shield", "Non-settings icons must not change")
    }

    func testSidebarUses32PointRowsAnd16PointGroupGaps() throws {
        let view = SettingsSourceListNativeView(frame: NSRect(x: 0, y: 0, width: 232, height: 680))
        view.layoutSubtreeIfNeeded()
        let screenshot = try XCTUnwrap(view.rowFrame(for: .screenshot))
        let clipboard = try XCTUnwrap(view.rowFrame(for: .clipboardSettings))
        let favorites = try XCTUnwrap(view.rowFrame(for: .translationFavorites))
        let shortcuts = try XCTUnwrap(view.rowFrame(for: .shortcuts))
        XCTAssertEqual(screenshot.height, 32, accuracy: 0.1)
        XCTAssertEqual(clipboard.minY - screenshot.maxY, 0, accuracy: 0.1)
        XCTAssertEqual(shortcuts.minY - favorites.maxY, 16, accuracy: 0.1)
    }

    func testMinimumWidthFitsEveryLocalizedTitle() throws {
        let view = SettingsSourceListNativeView(frame: NSRect(x: 0, y: 0, width: 208, height: 520))
        let window = sourceListWindow(containing: view, size: view.frame.size)
        defer { window.orderOut(nil) }
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(firstDescendant(of: NSOutlineView.self, in: view))
        for index in 0..<view.rowCount where view.isSelectable(row: index) {
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSTableCellView)
            cell.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(cell.textField)
            XCTAssertGreaterThanOrEqual(field.frame.width + 1, field.intrinsicContentSize.width, field.stringValue)
        }
    }

    func testTintedSidebarSelectionKeepsLabelAndArtworkLegible() throws {
        let sidebar = SettingsSourceListNativeView(frame: NSRect(x: 0, y: 0, width: 232, height: 680))
        sidebar.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(firstDescendant(of: NSOutlineView.self, in: sidebar))
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)
        XCTAssertEqual(outline.selectionHighlightStyle, .none)
        let row = try XCTUnwrap(outline.rowView(atRow: 1, makeIfNecessary: true))
        XCTAssertEqual(row.interiorBackgroundStyle, .normal)
        let icon = try XCTUnwrap(firstDescendant(of: BlocksSettingsIconView.self, in: cell))
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(icon.bounds.width, 20, accuracy: 0.1)
        let title = try XCTUnwrap(cell.textField)
        let textBounds = title.alignmentRect(forFrame: title.frame)
        XCTAssertEqual(textBounds.minX - icon.frame.maxX, 10, accuracy: 0.1)
        cell.backgroundStyle = .emphasized
        XCTAssertEqual(cell.textField?.textColor, NSColor.labelColor)
        cell.backgroundStyle = .normal
        XCTAssertEqual(cell.textField?.textColor, NSColor.labelColor)
    }

    func testCategoryArtMatchesNavigationAndOverviewInBothAppearances() throws {
        for dark in [false, true] {
            let groups = SettingsSidebarSourceListModel.groups
            XCTAssertEqual(Set(groups.map { $0.id.iconColor(dark: dark) }).count, 5)
            for group in groups {
                for section in group.sections {
                    XCTAssertEqual(section.settingsGroup, group.id)
                    XCTAssertEqual(section.settingsViewMode.appSection, section)
                    let image = SettingsCategoryArtwork.image(for: section, size: 20)
                    XCTAssertFalse(image.isTemplate)
                    let host = NSHostingView(rootView: SettingsPageHeader(
                        mode: section.settingsViewMode, compact: section == .devices
                    ).frame(width: 540))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.setFrameSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    let icon = try XCTUnwrap(firstDescendant(of: BlocksSettingsIconView.self, in: host))
                    XCTAssertEqual(icon.frame.size, NSSize(width: 40, height: 40))
                }
            }
        }
    }

    func testStatusMenuUsesSharedArtworkOnlyForCategories() throws {
        let model = AppModel()
        let controller = MenuBarController()
        controller.appModel = model
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        for title in [AppSection.screenshot.title, AppSection.clipboardSettings.title, AppSection.devices.title,
                      AppSection.translationSettings.title, L10n.string("menu.settings")] {
            let icon = try XCTUnwrap(menu.item(withTitle: title)?.image)
            XCTAssertFalse(icon.isTemplate)
            XCTAssertEqual(icon.size, NSSize(width: 20, height: 20))
        }
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: L10n.string("translation.screenshot.menu"))?.image).isTemplate)
    }

    func testSettingsHeaderOmitsUnusedSummaryWithoutReservingSpace() {
        func height(_ text: String?) -> CGFloat {
            NSHostingView(rootView: SettingsPageHeader(mode: .screenshot, summary: text)
                .frame(width: 480)).fittingSize.height
        }
        XCTAssertEqual(height(nil), height(""), accuracy: 0.5)
        XCTAssertGreaterThan(height("A useful exception"), height(nil) + 5)
    }

    func testAuditStatusDistinguishesConfigurationFromCompletedRequests() {
        func result(_ outcome: ProviderAuditOutcome) -> ProviderAuditPresentation {
            ProviderAuditPresentation(event: ProviderAuditEvent(
                id: "audit", createdAt: Date(), kind: .openAIConnectionTest, action: .connectionTest,
                outcome: outcome, confirmationLevel: .externalTransfer, auditID: "id", warningCount: 2
            ))
        }
        let actual = result(.completed)
        XCTAssertNotEqual(actual.detail, result(.ready).detail)
        XCTAssertNotEqual(actual.detail, result(.previewed).detail)
        XCTAssertEqual(actual.warnings, [L10n.format("providerAudit.warning.count", 2)])
        XCTAssertNotEqual(ShortcutCommand.clipboardQuickPaste1.localizedTitle, ShortcutCommand.clipboardQuickPaste9.localizedTitle)
    }

    func testFavoritesStayBelowOverviewWhenResizingAndReentering() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = try AppDatabase.open(environment: StorageEnvironment(rootDirectory: root))
        defer {
            database.close()
            try? FileManager.default.removeItem(at: root)
        }
        let repository = TranslationFavoriteRepository(database: database)
        for target in ["ja", "zh-Hans"] {
            try repository.save(session: TranslationSessionSnapshot(
                id: target,
                input: TranslationInput(source: .manual, text: "Monday"),
                direction: TranslationLanguageDirection(target: try XCTUnwrap(TranslationLanguageTag(target))),
                results: [TranslationResultSnapshot(
                    service: TranslationServiceDescriptor(id: "test", displayName: "Test", kind: .plugin),
                    state: .succeeded, translatedText: target == "ja" ? "月曜日" : "星期一"
                )]
            ))
        }
        let store = TranslationStore(favoriteRepository: repository)
        let model = AppModel(translationStore: store)
        model.selectedSection = .translationFavorites
        var frames: [String: CGRect] = [:]
        let host = NSHostingView(rootView: SettingsNavigationShell()
            .environmentObject(model)
            .environmentObject(store)
            .environmentObject(model.translationPluginManager)
            .environmentObject(model.pluginRuntimeCoordinator)
            .environmentObject(model.permissionStore)
            .environmentObject(model.clipboardStore)
            .environmentObject(model.providerStore)
            .frame(minWidth: 820, minHeight: 520)
            .settingsGeometryProbeReporter { frames[$0] = $1 })
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1440, height: 738),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        for _ in 0..<100 where store.favoriteSummaries.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.favoriteSummaries.count, 2)
        // Heights exclude the system title bar.
        for size in [NSSize(width: 1440, height: 738), NSSize(width: 980, height: 628),
                     NSSize(width: 820, height: 520), NSSize(width: 820, height: 520)] {
            model.selectedSection = .dataAudit
            try await Task.sleep(for: .milliseconds(50))
            window.setContentSize(size)
            frames.removeAll()
            model.selectedSection = .translationFavorites
            try await Task.sleep(for: .milliseconds(130))
            host.layoutSubtreeIfNeeded()
            let search = try XCTUnwrap(frames["translation.favorites.search"])
            let area = try XCTUnwrap(frames["translation.favorites.layout"])
            let list = try XCTUnwrap(frames["translation.favorites.list"])
            XCTAssertEqual(host.bounds.height, size.height, accuracy: 1)
            let sidebar = try XCTUnwrap(firstDescendant(of: SettingsSourceListNativeView.self, in: host))
            let sidebarFrame = sidebar.convert(sidebar.bounds, to: host)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(sidebarFrame))
            let overview = try XCTUnwrap(firstDescendant(of: BlocksSettingsIconView.self, in: host, excluding: sidebar))
            let headerIcon = window.convertToScreen(overview.convert(overview.bounds, to: nil))
            XCTAssertTrue(window.frame.contains(headerIcon))
            XCTAssertGreaterThan(headerIcon.minY, search.maxY)
            XCTAssertLessThanOrEqual(area.maxY, search.minY)
            XCTAssertTrue(area.insetBy(dx: -1, dy: -1).contains(list), "\(list) outside \(area)")
            XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(area))
            if size.width == 820 {
                XCTAssertNil(frames["translation.favorites.detail"])
            } else {
                let detail = try XCTUnwrap(frames["translation.favorites.detail"])
                XCTAssertTrue(area.insetBy(dx: -1, dy: -1).contains(detail), "\(detail) outside \(area)")
                XCTAssertFalse(list.intersects(detail))
            }
        }
    }

    func testSecondaryPageInsetDoesNotChangeOverviewRoutes() {
        let routes = SettingsRouteStateStore()
        for mode: SettingsViewMode in [.translation, .clipboard, .screenshot] {
            XCTAssertFalse(routes.isSecondaryPage(for: mode))
            let root = "root"
            let binding = routes.secondaryRouteBinding(for: mode, default: root)
            binding.wrappedValue = "details"
            XCTAssertTrue(routes.isSecondaryPage(for: mode))
            binding.wrappedValue = root
            XCTAssertFalse(routes.isSecondaryPage(for: mode))
        }
    }

    func testLocalizedSourceListKeepsViewportWidthAndVerticalSelectionAcrossResizeAndReload() async throws {
        let sourceList = SettingsSourceListNativeView(
            frame: NSRect(x: 0, y: 0, width: 208, height: 150),
            groups: longLocalizedGroups
        )
        let window = sourceListWindow(
            containing: sourceList,
            size: NSSize(width: 208, height: 150)
        )
        defer { window.orderOut(nil) }

        window.orderFront(nil)

        for size in [
            NSSize(width: 208, height: 150),
            NSSize(width: 248, height: 240),
            NSSize(width: 224, height: 180),
        ] {
            window.setContentSize(size)
            sourceList.update(selection: .settings, navigationGeneration: 1)
            sourceList.layoutSubtreeIfNeeded()
            sourceList.reloadSourceList()
            sourceList.layoutSubtreeIfNeeded()
            for _ in 0..<10 { await Task.yield() }
            sourceList.layoutSubtreeIfNeeded()

            let scrollView = try XCTUnwrap(firstDescendant(of: NSScrollView.self, in: sourceList))
            XCTAssertGreaterThan(scrollView.contentView.bounds.width, 0)
            XCTAssertEqual(
                sourceList.documentWidth,
                sourceList.viewportWidth,
                accuracy: 0.5
            )
            XCTAssertEqual(
                sourceList.documentColumnWidth,
                sourceList.viewportWidth,
                accuracy: 0.5
            )
            XCTAssertTrue(sourceList.horizontalScrollingIsDisabled)
            XCTAssertEqual(sourceList.horizontalScrollOffset, 0, accuracy: 0.001)
            XCTAssertEqual(sourceList.selectedSection, .settings)
            XCTAssertTrue(sourceList.selectedRowIsVisible)
        }

        XCTAssertEqual(sourceList.groupCount, 5)
        let groupRows = (0 ..< sourceList.rowCount).filter { !sourceList.isSelectable(row: $0) }
        XCTAssertEqual(groupRows.count, 5)
        XCTAssertTrue(groupRows.allSatisfy {
            sourceList.accessibilityRole(at: $0)?.rawValue != "AXHeading"
        })
    }

    func testSourceListRejectsDirectHorizontalClipViewScroll() async throws {
        let sourceList = SettingsSourceListNativeView(
            frame: NSRect(x: 0, y: 0, width: 224, height: 150)
        )
        let window = sourceListWindow(
            containing: sourceList,
            size: NSSize(width: 224, height: 150)
        )
        defer { window.orderOut(nil) }

        window.orderFront(nil)
        sourceList.update(selection: .settings, navigationGeneration: 1)
        sourceList.layoutSubtreeIfNeeded()
        for _ in 0..<10 { await Task.yield() }
        sourceList.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(firstDescendant(of: NSScrollView.self, in: sourceList))
        let verticalOrigin = scrollView.contentView.bounds.origin.y
        scrollView.contentView.scroll(to: NSPoint(x: 96, y: verticalOrigin))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        sourceList.layoutSubtreeIfNeeded()

        XCTAssertEqual(sourceList.horizontalScrollOffset, 0, accuracy: 0.001)
        XCTAssertEqual(
            sourceList.documentWidth,
            sourceList.viewportWidth,
            accuracy: 0.5
        )
        XCTAssertEqual(
            sourceList.documentColumnWidth,
            sourceList.viewportWidth,
            accuracy: 0.5
        )
        XCTAssertEqual(sourceList.selectedSection, .settings)
        XCTAssertTrue(sourceList.selectedRowIsVisible)
    }

    private func sourceListWindow(
        containing sourceList: SettingsSourceListNativeView,
        size: NSSize
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4_000, y: -4_000), size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = sourceList
        return window
    }

    private var longLocalizedGroups: [SettingsSidebarGroupDescriptor] {
        let longJapaneseTitle = String(
            repeating: "長いローカライズ済み設定ナビゲーション",
            count: 4
        )
        return SettingsSidebarSourceListModel.groups.map { group in
            SettingsSidebarGroupDescriptor(
                id: group.id,
                localizationKey: group.localizationKey,
                sections: group.sections,
                displayTitle: longJapaneseTitle
            )
        }
    }

    private func firstDescendant<T: NSView>(of type: T.Type, in view: NSView, excluding ignored: NSView? = nil) -> T? {
        if view === ignored { return nil }
        if let view = view as? T { return view }
        for child in view.subviews {
            if let result = firstDescendant(of: type, in: child, excluding: ignored) {
                return result
            }
        }
        return nil
    }
}
