import AppKit
import BlocksCore
import SwiftUI
import XCTest
@testable import Blocks

/// Production panel layout checks and an opt-in manual acceptance harness. Isolated defaults,
/// in-memory records and synthetic translation only. No pasteboard/network/TCC.
@MainActor
final class PanelRuntimePreviewTests: XCTestCase {
    func testFilterPositionsStayStableAndSideMenusFit() throws {
        for (position, width) in [(FloatingPanelPosition.bottom, 990), (.left, 460), (.right, 350)] {
            let size = NSSize(width: width, height: position == .bottom ? 280 : 500)
            let window = fixtureWindow(size)
            defer { window.close() }
            let host = NSHostingView(rootView: PanelAcceptanceFilters(position: position)
                .background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.orderFront(nil)
            func menus() -> [NSPopUpButton] {
                descendants(host).compactMap { $0 as? ClipboardNativeFilterMenu.FirstMousePopUpButton }
                    .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
                    .sorted { $0.convert($0.bounds, to: host).minX < $1.convert($1.bounds, to: host).minX }
            }
            settle(host)
            let initial = menus().map { $0.convert($0.bounds, to: host).minX }
            XCTAssertEqual(initial.count, 3, "\(position)")
            for index in 0..<3 {
                let button = try XCTUnwrap(menus().dropFirst(index).first)
                // Non-clipping AppKit ancestors can report a visibleRect wider
                // than the actual button. Require its whole hit area to fit.
                let visible = button.bounds.intersection(button.visibleRect)
                XCTAssertEqual(button.bounds.width, visible.width, accuracy: 1, "\(position)")
                XCTAssertEqual(button.bounds.height, visible.height, accuracy: 1, "\(position)")
                button.selectItem(at: 1)
                XCTAssertTrue(button.sendAction(button.action, to: button.target))
                settle(host)
                XCTAssertEqual(menus().count, 3)
                for (start, menu) in zip(initial, menus()) {
                    XCTAssertEqual(start, menu.convert(menu.bounds, to: host).minX, accuracy: 1, "\(position)")
                }
            }
        }
    }

    func testTranslationPanelRenderedFeedbackAndSourceEditing() throws {
        let suite = "PanelAcceptance.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = TranslationStore(defaults: UserDefaults(suiteName: suite)!)
        let adapter = PanelAcceptanceTranslationAdapter()
        store.replacePluginAdapters([adapter])
        store.setServiceEnabled(false, serviceID: "apple-local")
        store.setServiceEnabled(true, serviceID: adapter.descriptor.id)
        for width in [420, 520] {
            let model = TranslationPanelSessionModel(input: .init(source: .selection, text: ""),
                direction: .init(source: nil, target: TranslationLanguageTag("en")!), translationStore: store)
            let state = BlocksNotificationPresentationState()
            let window = fixtureWindow(NSSize(width: width, height: 420))
            defer { window.close() }
            var actionFrame: CGRect?
            let host = NSHostingView(rootView: TranslationFloatingPanelView(
                model: model, actions: .init(copyText: { _ in .failed }, openFavorites: {},
                    openTranslationSettings: {}, retakeScreenshot: {}),
                notificationState: state, resultOrderDragCoordinator: .init(), onExit: {}, onClose: {})
                .blocksInteractionGeometryProbeReporter { id, rect in
                    if id == "translation.panel.feedback.action" { actionFrame = rect }
                })
            window.contentView = host
            window.orderFront(nil)
            settle(host)
            model.updateSelection(.unavailable(.init(reason: .agentUnavailable, target: nil)))
            settle(host)
            XCTAssertEqual(state.current?.descriptor.level, .info)
            XCTAssertNotNil(state.current?.descriptor.action)
            let action = try XCTUnwrap(actionFrame)
            XCTAssertGreaterThan(action.width, 24)
            let viewport = window.convertToScreen(host.convert(host.bounds, to: nil))
            XCTAssertTrue(viewport.contains(action), "\(action) outside \(viewport)")
            let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? TranslationSourceNSTextView }.first)
            XCTAssertTrue(window.makeFirstResponder(editor))
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                settle(host)
                try capture(host, name: "Translation-\(width)-\(appearance.rawValue)")
            }
            let originalHeight = try XCTUnwrap(editor.enclosingScrollView).bounds.height
            state.dismiss()
            editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(editor.hasMarkedText())
            editor.insertText("中文", replacementRange: editor.markedRange())
            settle(host)
            XCTAssertEqual(editor.string, "中文")
            XCTAssertFalse(editor.hasMarkedText())
            let longText = String(repeating: "中文示例 abcdefg\n", count: 20)
            editor.insertText(longText, replacementRange: NSRange(location: 0, length: 2))
            settle(host)
            XCTAssertEqual(model.sourceText, longText)
            XCTAssertGreaterThan(try XCTUnwrap(editor.enclosingScrollView).bounds.height, originalHeight)
            XCTAssertGreaterThan(editor.frame.height, try XCTUnwrap(editor.enclosingScrollView).bounds.height)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.focusRingType, .none)
            XCTAssertFalse(editor.drawsBackground)
            try capture(host, name: "Translation-long-\(width)")
            model.cancel()
        }
    }

    func testOCRAndTwoStreamingResultsKeepLanguageControlsAndSourceVisibleAfterResize() throws {
        let suite = "PanelAcceptance.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = TranslationStore(defaults: UserDefaults(suiteName: suite)!)
        let first = ControlledStreamingTranslationAdapter(id: "plugin:stream-first")
        let second = ControlledStreamingTranslationAdapter(id: "plugin:stream-second")
        store.replacePluginAdapters([first, second])
        store.setServiceEnabled(false, serviceID: "apple-local")
        store.setServiceEnabled(true, serviceID: first.descriptor.id)
        store.setServiceEnabled(true, serviceID: second.descriptor.id)
        let model = TranslationPanelSessionModel(input: .init(source: .screenshotOCR, text: ""),
            direction: .init(source: TranslationLanguageTag("en"), target: TranslationLanguageTag("zh-Hans")!),
            translationStore: store)
        let window = fixtureWindow(NSSize(width: 520, height: 460))
        defer { model.cancel(); window.close() }
        let host = NSHostingView(rootView: TranslationFloatingPanelView(
            model: model, actions: .init(copyText: { _ in .failed }, openFavorites: {},
                openTranslationSettings: {}, retakeScreenshot: {}),
            notificationState: .init(), resultOrderDragCoordinator: .init(), onExit: {}, onClose: {}))
        window.contentView = host
        window.orderFront(nil)
        settle(host)
        let source = String(repeating: "Synthetic OCR source.\n", count: 16)
        model.updateOCRResult(text: source, lineCount: 16, meanConfidence: 0.95)
        model.runImmediately()
        settle(host)
        let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? TranslationSourceNSTextView }.first)
        XCTAssertEqual(editor.string, source)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let initialHeight = scroll.bounds.height
        XCTAssertGreaterThan(initialHeight, 96)
        let deadline = Date().addingTimeInterval(3)
        while (first.attemptCount == 0 || second.attemptCount == 0), Date() < deadline { settle(host) }
        XCTAssertEqual(model.resultStates.count, 2)
        for width in [520, 420] {
            window.setContentSize(NSSize(width: width, height: 460))
            settle(host)
            let result = String(repeating: "Synthetic result.\n", count: width / 10)
            first.yieldPartial(result)
            second.yieldPartial(result)
            let end = Date().addingTimeInterval(2)
            repeat { settle(host) } while Date() < end && model.resultStates.contains { $0.result.translatedText != result }
            XCTAssertEqual(model.resultStates.map(\.result.translatedText), [result, result])
            XCTAssertEqual(host.bounds.width, CGFloat(width), accuracy: 1)
            XCTAssertEqual(scroll.bounds.height, initialHeight, accuracy: 1)
            let menus = descendants(host).compactMap { $0 as? TranslationLanguageMenuPicker.FirstMousePopUpButton }
            XCTAssertEqual(menus.count, 2)
            for menu in menus {
                XCTAssertTrue(menu.isEnabled)
                XCTAssertTrue(host.bounds.contains(menu.convert(menu.bounds, to: host)))
                XCTAssertFalse(menu.convert(menu.bounds, to: host).intersects(scroll.convert(scroll.bounds, to: host)))
            }
            try capture(host, name: "Translation-OCR-streaming-\(width)")
        }
        first.complete("Done")
        second.complete("Done")
    }

    func testResultStatusFollowsDraggableNameWithoutCoveringActions() throws {
        let coordinator = TranslationServiceOrderDragCoordinator()
        let states = TranslationResultState.allCases
        for (width, appearance) in [(420, NSAppearance.Name.darkAqua), (520, .aqua)] {
            let window = fixtureWindow(NSSize(width: width, height: 620))
            defer { window.close() }
            window.appearance = NSAppearance(named: appearance)
            var frames: [String: CGRect] = [:]
            let host = NSHostingView(rootView: VStack(spacing: 0) {
                ForEach(states, id: \.self) { state in
                    let name = state == .succeeded ? "MyMemory"
                        : "翻译服务 · " + String(repeating: "Long Name ", count: 8) + state.rawValue
                    TranslationResultCard(
                        result: .init(service: .init(id: state.rawValue, displayName: name, kind: .plugin),
                                      state: state, translatedText: "示例译文", errorMessage: "请求超时",
                                      diagnostics: .init(auditID: "fixture", durationMS: 10, route: "test", status: "test")),
                        isSpeaking: false, isPreparingLanguage: false, canRetry: state == .failed,
                        onCopy: { true }, onSpeak: {}, onRetry: {}, onPrepareAppleLanguage: nil,
                        onOpenSettings: nil, canMoveUp: true, canMoveDown: true, onMoveUp: {},
                        onMoveDown: {}, onPerformDrop: { _ in }, dragCoordinator: coordinator,
                        activeDropPlacement: nil, isBeingDragged: false
                    )
                    Divider()
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .blocksInteractionGeometryProbeReporter { id, rect in frames[id] = rect })
            window.contentView = host
            window.orderFront(nil)
            settle(host)
            try capture(host, name: "Result-headers-\(width)")
            XCTAssertEqual(host.bounds.width, CGFloat(width), accuracy: 1)
            let handles = descendants(host).compactMap { $0 as? TranslationServiceOrderNativeDragSource.DragSourceView }
            XCTAssertEqual(handles.count, states.count)
            for state in states {
                let id = state.rawValue
                let name = try XCTUnwrap(frames["translation.result.name.\(id)"])
                let icon = try XCTUnwrap(frames["translation.result.status.\(id)"])
                let actions = try XCTUnwrap(frames["translation.result.actions.\(id)"])
                XCTAssertEqual(icon.minX - name.maxX, BlocksVisualTokens.Spacing.xs, accuracy: 1)
                XCTAssertEqual(name.midY, icon.midY, accuracy: 1)
                XCTAssertEqual(icon.width, TranslationResultHeaderStatusLayout.visualSize, accuracy: 1)
                XCTAssertLessThan(icon.maxX, actions.minX)
                XCTAssertEqual(actions.width, TranslationResultHeaderActionLayout.reservedWidth, accuracy: 1)
                if state == .succeeded { XCTAssertLessThan(name.width, 90) }
                let handle = try XCTUnwrap(handles.first { $0.serviceID == id })
                let center = window.convertPoint(fromScreen: CGPoint(x: name.midX, y: name.midY))
                XCTAssertTrue(host.hitTest(center) === handle, id)
                XCTAssertTrue(handle.accessibilityLabel()?.contains(L10n.string("translation.result.state.\(id)")) == true)
            }
        }
    }

    private func fixtureWindow(_ size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -4000, y: -4000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        return window
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
    }

    private func capture(_ host: NSView, name: String) throws {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testManualProductionPanels() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BLOCKS_PANEL_PREVIEW"] == "1",
                          "Manual CUA acceptance only")
        let previous = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        var overrides = previous
        overrides[TranslationPanelPresenter.userResizedPreferenceKey] = false
        UserDefaults.standard.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        let preview = PanelAcceptanceController()
        preview.show()
        defer {
            preview.shutdown()
            UserDefaults.standard.setVolatileDomain(previous, forName: UserDefaults.argumentDomain)
        }
        let deadline = ContinuousClock.now + .seconds(600)
        while !preview.finished, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(preview.finished, "Finish acceptance with the dashboard button")
        print("PANEL_ACCEPTANCE_COUNTS \(preview.events.counts)")
    }
}

@MainActor
private final class PanelAcceptanceEvents: ObservableObject {
    @Published var counts: [String: Int] = [:]
    func record(_ key: String) { counts[key, default: 0] += 1 }
}

@MainActor
private final class PanelAcceptanceController: NSObject {
    private var dashboard: NSWindow?
    private var clipboardPanel: NSPanel?
    private let clipboardDismissal = FloatingPanelDismissMonitor()
    private var translation: TranslationPanelPresenter?
    private var suites: [String] = []
    let events = PanelAcceptanceEvents()
    private(set) var finished = false

    func show() {
        let window = NSWindow(contentRect: NSRect(x: 50, y: 260, width: 280, height: 540),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Panel Acceptance — Synthetic Only"
        window.isReleasedWhenClosed = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 10
        for (tag, title) in [(0, "Translation: empty"), (1, "Translation: multiline"),
                             (2, "Translation: OCR"), (3, "Translation: non-key"),
                             (4, "Translation: minimum size"), (5, "Clipboard: bottom cards"),
                             (6, "Clipboard: left rows"), (7, "Clipboard: right rows"),
                             (9, "Filters: bottom"), (10, "Filters: left"), (11, "Filters: right"),
                             (12, "Translation: helper unavailable"), (13, "Translation: empty selection"),
                             (14, "Light"), (15, "Dark"), (8, "Finish acceptance")] {
            let button = NSButton(title: title, target: self, action: #selector(handlePreviewAction(_:)))
            button.tag = tag
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        if let root = window.contentView {
            NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                                         stack.centerYAnchor.constraint(equalTo: root.centerYAnchor)])
        }
        window.makeKeyAndOrderFront(nil)
        dashboard = window
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func handlePreviewAction(_ sender: NSButton) {
        switch sender.tag {
        case 0...3: showTranslation(mode: sender.tag)
        case 4:
            translation?.panelForTesting?.setContentSize(NSSize(width: 420, height: 282))
            translation?.focus()
        case 5...7: showClipboard(mode: sender.tag)
        case 9...11: showFilters(mode: sender.tag)
        case 12, 13: showTranslation(mode: sender.tag)
        case 14, 15:
            let appearance = NSAppearance(named: sender.tag == 14 ? .aqua : .darkAqua)
            NSApp.appearance = appearance
            clipboardPanel?.appearance = appearance
            translation?.panelForTesting?.appearance = appearance
        default: finished = true
        }
    }

    private func showTranslation(mode: Int) {
        translation?.forceClose()
        let suite = "PanelAcceptance.\(UUID().uuidString)"
        suites.append(suite)
        let store = TranslationStore(defaults: UserDefaults(suiteName: suite)!)
        let adapter = PanelAcceptanceTranslationAdapter()
        store.replacePluginAdapters([adapter])
        store.setServiceEnabled(false, serviceID: "apple-local")
        store.setServiceEnabled(true, serviceID: adapter.descriptor.id)
        let text = mode == 1 || mode == 2 ? String(repeating: "Synthetic editable source line.\n", count: 10) : ""
        let source: TranslationInputSource = mode == 2 ? .screenshotOCR : (mode >= 3 ? .selection : .manual)
        let model = TranslationPanelSessionModel(
            input: TranslationInput(source: source, text: text),
            direction: TranslationLanguageDirection(source: nil, target: TranslationLanguageTag("en")!),
            translationStore: store)
        translation = TranslationPanelPresenter(model: model, actions: TranslationPanelActions(
            copyText: { [events] _ in events.record("copy-result"); return .failed },
            openFavorites: {}, openTranslationSettings: {}, retakeScreenshot: {},
            openSelectionHelperSettings: { [events] in events.record("helper-settings") }),
            onClose: { [weak self, events] _ in
                events.record("translation-closed")
                if mode == 2 || mode == 3 { self?.dashboard?.makeKeyAndOrderFront(nil) }
            })
        translation?.present()
        if mode == 12 || mode == 13 {
            model.updateSelection(.unavailable(.init(
                reason: mode == 12 ? .agentUnavailable : .emptySelection, target: nil)))
        }
        if mode == 2 || mode == 3 { dashboard?.orderOut(nil) }
    }

    private func showFilters(mode: Int) {
        clipboardDismissal.stop()
        clipboardPanel?.orderOut(nil)
        let position: FloatingPanelPosition = mode == 9 ? .bottom : (mode == 10 ? .left : .right)
        let panel = NSPanel(contentRect: NSRect(x: 360, y: 150, width: mode == 9 ? 990 : (mode == 10 ? 460 : 350),
                                               height: mode == 9 ? 286 : 500),
                            styleMask: [.titled, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Filters — Synthetic Only"
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: PanelAcceptanceFilters(position: position))
        panel.makeKeyAndOrderFront(nil)
        clipboardPanel = panel
    }

    private func showClipboard(mode: Int) {
        clipboardDismissal.stop()
        clipboardPanel?.orderOut(nil)
        let panel = NSPanel(contentRect: NSRect(x: mode == 7 ? 800 : 360, y: 120,
                                               width: mode == 5 ? 860 : 350,
                                               height: mode == 5 ? 250 : 420),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = mode == 5 ? "Production Clipboard Cards" : "Production Clipboard Rows"
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: PanelAcceptanceRecords(bottom: mode == 5, events: events))
        panel.makeKeyAndOrderFront(nil)
        clipboardPanel = panel
        clipboardDismissal.start(panel: panel) { [weak panel, events] in
            panel?.orderOut(nil)
            events.record("clipboard-dismissed")
        }
    }

    func shutdown() {
        clipboardDismissal.stop()
        clipboardPanel?.orderOut(nil)
        translation?.forceClose()
        dashboard?.orderOut(nil)
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }
}

@MainActor
private final class PanelAcceptanceTranslationAdapter: TranslationServiceAdapter {
    let descriptor = TranslationServiceDescriptor(id: "plugin:panel-acceptance", displayName: "Synthetic Offline", kind: .plugin)
    func translate(_ request: TranslationServiceRequest) -> AsyncThrowingStream<TranslationServiceEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.completed("Synthetic offline result. No network request was made."))
            continuation.finish()
        }
    }
}

private struct PanelAcceptanceFilters: View {
    let position: FloatingPanelPosition
    @State private var state = ClipboardFilterState()
    @State private var query = "Synthetic"
    @FocusState private var searchFocused: Bool
    private let source = ClipboardSourceFilterOption(key: .sourceIdentity("example"), bundleIdentifier: nil,
                                                     displayName: "Example application with a long title", eventCount: 1)
    private var header: some View {
        ClipboardPanelHeader(query: $query, searchFocused: $searchFocused, values: .init(
            position: position, hasActiveFilters: state.hasActiveFilters, filterState: state,
            sourceOptions: [source], favoriteTag: nil, tags: [], selectedTagID: nil,
            tagOperationErrorMessage: nil, recorderPaused: false, isPinned: false,
            activeTitle: { group in
                switch group {
                case .format: state.format == .all ? nil : state.format.localizedTitle
                case .time: state.time == .all ? nil : state.time.localizedTitle
                case .source: state.sourceFilterKey == nil ? nil : source.displayName
                }
            }, tagUseCount: { _ in 0 }), actions: .init(
                onSubmitSearch: {}, onFocusSearch: { searchFocused = true }, onClearAllFilters: { state.clear() },
                onOpenSettings: {}, onTogglePin: {}, onSelectFormat: { state.format = $0 },
                onSelectTime: { state.time = $0 }, onSelectSource: { state.sourceFilterKey = $0 },
                onSelectTag: { _ in }, onClearFilterGroup: { group in
                    switch group {
                    case .format: state.format = .all
                    case .time: state.time = .all
                    case .source: state.sourceFilterKey = nil
                    }
                }, onCreateTag: { _, _ in nil }, onRenameTag: { _, _ in false },
                onDeleteTag: { _ in false }, onMoveTag: { _, _ in false }), pluginActions: nil)
    }

    var body: some View {
        ClipboardPanelLayout(values: .init(position: position,
            emptyStatePresentation: .init(title: L10n.string("clipboard.hardening.state.filtered.title"),
                                          detail: nil, systemImage: "tray"),
            records: [], bottomRecordCardWidth: 270, itemFontSize: 13, sideRowHeight: 100,
            hoveredSideRowHeightResizeHandleID: nil),
            actions: .init(onBottomCardWidthChanged: { _ in }, onSideRowHeightResizeChanged: { _, _, _ in },
                           onSideRowHeightResizeEnded: { _, _, _ in }, onSideRowHeightResizeHoverChanged: { _, _ in },
                           onClearFilters: { state.clear(); query = "" }),
            header: header, bottomRecordBuilder: { _, _, _, _ in EmptyView() },
            sideRecordBuilder: { _, _, _, _ in EmptyView() })
    }
}

private struct PanelAcceptanceRecords: View {
    let bottom: Bool
    @ObservedObject var events: PanelAcceptanceEvents
    @StateObject private var tags = ClipboardTagStore(repository: nil)
    var body: some View {
        VStack {
            if bottom {
                HStack(spacing: 12) { ForEach(0..<3) { card($0) } }
            } else {
                VStack(spacing: 12) { ForEach(0..<3) { row($0) } }
            }
            Text(events.counts.keys.sorted().map { "\($0)=\(events.counts[$0]!)" }.joined(separator: ", "))
                .font(.caption.monospaced()).lineLimit(3)
        }.padding(14)
    }
    private func record(_ index: Int) -> ClipboardRecorderRecord {
        ClipboardRecorderRecord(id: "acceptance-\(index)", createdAt: Date(), changeCount: index,
            kind: index == 1 ? .image : .text,
            formatSummary: ClipboardRecorderFormatSummary(itemCount: 1, types: [index == 1 ? "public.png" : "public.utf8-plain-text"]),
            sourceApp: nil, signatureSHA256: String(repeating: "a", count: 64),
            signatureSHA256_12: String(repeating: "a", count: 12), fixtureOwned: true,
            restorable: true, summary: "Synthetic item")
    }
    private func preview(_ index: Int) -> ClipboardRecordPreview {
        ClipboardRecordPreview(title: "Synthetic \(index)", body: "Synthetic clipboard content only.", badge: "Fixture",
                               image: index == 1 ? NSImage(systemSymbolName: "photo", accessibilityDescription: nil) : nil)
    }
    private func card(_ i: Int) -> some View {
        ClipboardFloatingRecordCard(record: record(i), preview: preview(i), ocrState: .notRequired, tagStore: tags,
            isSelected: false, isFocused: false, cardWidth: 260, cardHeight: 180, bodyLineLimit: 4, itemFontSize: 13,
            quickPasteIndex: nil, accessibilitySortPriority: 0, panelSessionID: nil, pluginBadge: nil, pluginContextActions: nil,
            onPointerPress: { events.record("press") }, onSingleClick: { events.record("select") },
            onDoubleClick: { events.record("double-paste") }, onPaste: { events.record("menu-paste") },
            onTranslate: { events.record("translate") }, onRetryOCR: { events.record("ocr") },
            onToggleFavorite: { events.record("favorite"); Task { _ = await tags.toggleFavorite(recordID: record(i).id) } },
            onToggleTag: { _ in events.record("tag") }, onCreateTag: { _ in events.record("create-tag") },
            onCopyPlainText: { events.record("plain-copy") }, onRemove: { events.record("delete") })
    }
    private func row(_ i: Int) -> some View {
        ClipboardFloatingRecordRow(record: record(i), preview: preview(i), ocrState: .notRequired, tagStore: tags,
            isSelected: false, isFocused: false, rowHeight: 100, bodyLineLimit: 3, itemFontSize: 13,
            quickPasteIndex: nil, accessibilitySortPriority: 0, panelSessionID: nil, pluginBadge: nil, pluginContextActions: nil,
            onPointerPress: { events.record("press") }, onSingleClick: { events.record("select") },
            onDoubleClick: { events.record("double-paste") }, onPaste: { events.record("menu-paste") },
            onTranslate: { events.record("translate") }, onRetryOCR: { events.record("ocr") },
            onToggleFavorite: { events.record("favorite"); Task { _ = await tags.toggleFavorite(recordID: record(i).id) } },
            onToggleTag: { _ in events.record("tag") }, onCreateTag: { _ in events.record("create-tag") },
            onCopyPlainText: { events.record("plain-copy") }, onRemove: { events.record("delete") })
    }
}
