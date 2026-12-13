import XCTest
@testable import Blocks

final class DeviceGraphTests: XCTestCase {
    func testCurvesFanOutInOrderAndHaveMatchingHitAreas() {
        for n in [1, 3, 6, 8, 11] {
            for w: CGFloat in [154, 302, 440] {
                let layout = DeviceCurveLayout(count: n, size: CGSize(width: w, height: max(145, CGFloat(n) * 26)))
                XCTAssertLessThanOrEqual(layout.port(n - 1) - layout.port(0), 24.01)
                for side in [true, false] {
                    for t in stride(from: CGFloat(0), through: 1, by: 0.05) {
                        var last: CGFloat = -1
                        for i in 0..<n {
                            let p = layout.point(i, progress: t, right: side)
                            XCTAssertGreaterThan(p.y, last)
                            XCTAssertEqual(layout.hit(p), i)
                            last = p.y
                        }
                    }
                }
            }
        }
    }

    func testCatalogAndSafeDestinations() {
        XCTAssertEqual(Set(LinkMethod.allCases.map(\.id)).count, 11)
        XCTAssertEqual(Set(LinkMethod.allCases.map { $0.presentation.1 }).count, 11)
        for address in ["smb://user:secret@server/public", "https://server/share", "host", "host/../file", "host/path?param"] {
            XCTAssertNil(LinkDestination.url(method: .smb, address: address))
        }
        let share = LinkDestination.url(method: .smb, address: "server/share")!
        XCTAssertTrue(LinkDestination.matches(URL(string: "smb://user@SERVER/share/")!, configured: share))
        XCTAssertFalse(LinkDestination.matches(URL(string: "smb://server/share2")!, configured: share))
    }
}

extension DeviceGraphTests {
    @MainActor
    func testLinkOrderAndActiveStatusAreIndependentOfCapability() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("graph.json")
        let observation = DeviceObservation(kind: .airplay, name: "Test", host: "test.local.", port: 7000,
                                           model: "MacBookPro18,1", evidence: [], source: "fixture", observedAt: .now)
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(observation, nickname: nil)
        let model = DeviceManagementModel(fileURL: url)
        let id = entry.deviceID
        try model.setLink(.init(address: "test.local/share"), method: .smb, profileID: id)
        try model.setLink(.init(address: "test.local"), method: .vnc, profileID: id)
        try model.setHandoff(true, for: id)
        let before = model.connectionLines(for: model.profiles[0])
        XCTAssertEqual(before.map(\.id), [.airplay, .vnc, .smb])
        XCTAssertTrue(ConnectionSuggestions.suggested(model.profiles[0], entries: [entry]).contains(.control))
        XCTAssertFalse(before.contains { $0.phase == .connected })
        let display = AirPlayDisplay(id: UUID(), name: "Test", mode: .extended, markedAirPlay: true, active: true)
        model.airPlay.accept([display], now: .now)
        try model.airPlay.bind(display, to: entry)
        let after = model.connectionLines(for: model.profiles[0])
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.filter { $0.phase == .connected }.map(\.id), [.airplay])
        XCTAssertEqual(after[0].direction, .sending)
        XCTAssertThrowsError(try model.setLink(.init(address: "smb://u:p@host/path"), method: .smb, profileID: id))
        try model.setLink(nil, method: .vnc, profileID: id)
        let reopened = DeviceManagementModel(fileURL: url)
        XCTAssertEqual(reopened.profiles[0].linkOptions?["smb"]?.address, "test.local/share")
        XCTAssertNil(reopened.profiles[0].linkOptions?["vnc"])
        XCTAssertFalse(reopened.connectionLines(for: reopened.profiles[0]).contains { $0.phase == .connected })
    }

    func testLocalIdentityRoundTrip() throws {
        let local = LocalDeviceIdentity(name: "My Mac", appearance: .init(icon:"macmini", colorHex:"#52616D"))
        XCTAssertEqual(LocalDeviceIdentity.load(try JSONEncoder().encode(local)), local)
    }
}
