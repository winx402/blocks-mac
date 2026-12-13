import AppKit
import SwiftUI
import XCTest
@testable import Blocks

@MainActor
final class SettingsSheetTerminationTests: XCTestCase {
    private final class Fields: ObservableObject {
        @Published var name = ""
        @Published var busy = false
    }

    private struct Form: View {
        @ObservedObject var fields: Fields

        var body: some View {
            VStack {
                TextField("Name", text: $fields.name).protectsSheetWork(!fields.name.isEmpty)
                Text("Operation").protectsSheetWork(fields.busy)
            }
            .padding()
            .allowsQuitWhenIdle()
        }
    }

    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 650, height: 695),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        return window
    }

    private func check(_ expected: Bool, sheet: NSWindow, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<80 {
            if sheet.preventsApplicationTerminationWhenModal == expected { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sheet.isSheet, file: file, line: line)
        XCTAssertEqual(sheet.preventsApplicationTerminationWhenModal, expected, file: file, line: line)
        XCTAssertEqual(AppTerminationCoordinator.hasBlockingModal(windows: [sheet], modal: nil),
                       expected, file: file, line: line)
    }

    func testAttachedEditorsProtectOnlyPendingWorkAndNeverChangeOrdinaryWindows() async {
        let parent = window(), child = window()
        let fields = Fields()
        parent.contentView = NSHostingView(rootView: Text("Main").allowsQuitWhenIdle())
        child.contentView = NSHostingView(rootView: Form(fields: fields))
        parent.orderFront(nil)
        parent.beginSheet(child, completionHandler: nil)
        defer { parent.endSheet(child); child.close(); parent.close() }
        await check(false, sheet: child)
        XCTAssertTrue(parent.preventsApplicationTerminationWhenModal)
        fields.name = "draft"
        await check(true, sheet: child)
        fields.busy = true
        fields.name = ""
        try? await Task.sleep(for: .milliseconds(80))
        await check(true, sheet: child)
        fields.busy = false
        await check(false, sheet: child)
        XCTAssertTrue(AppTerminationCoordinator.hasBlockingModal(windows: [], modal: parent))
        XCTAssertFalse(AppTerminationCoordinator.hasBlockingModal(windows: [parent], modal: nil))
    }

    func testDeviceProfileInSwiftUISheetIsIdleWhileBrowsing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = DeviceManagementModel(fileURL: directory.appendingPathComponent("devices.json"))
        let id = try model.addCustomDevice(name: "Studio", methods: [])
        let parent = window()
        parent.contentView = NSHostingView(rootView: Text("Devices").sheet(isPresented: .constant(true)) {
            DeviceDetailsSheet(model: model, profileID: .constant(id)).allowsQuitWhenIdle()
        })
        parent.orderFront(nil)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.contentView = nil
            parent.close()
        }
        for _ in 0..<100 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
        let sheet = try XCTUnwrap(parent.attachedSheet)
        await check(false, sheet: sheet)
        XCTAssertTrue(parent.preventsApplicationTerminationWhenModal)
    }
}
