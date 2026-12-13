import AppKit
import XCTest
@testable import Blocks

@MainActor
final class HardwareCatalogTests: XCTestCase {
    let db = HardwareCatalog.shared
    func testTwoMacIdentitiesAndNativeArt() async throws {
        let mini = try XCTUnwrap(db.product("Mac16,10"))
        let pro = try XCTUnwrap(db.product("mac16,8"))
        XCTAssertEqual(mini.family, "Mac mini")
        XCTAssertEqual(mini.year, "2024")
        XCTAssertEqual(pro.family, "MacBook Pro")
        XCTAssertTrue(pro.shortName.contains("14″"))
        XCTAssertEqual(pro.icon, "laptopcomputer")
        for model in [mini, pro] where HardwareCatalog.type(for: model.id) != nil {
            XCTAssertNotNil(HardwareArtwork.image(for: .init(source: .product, productID: model.id)))
        }
        XCTAssertNotNil(Bundle.main.url(forResource: "SOFA-LICENSE", withExtension: "txt"))
    }

    func testCatalogAndSearch() async throws {
        let all = HardwareCatalog.available
        XCTAssertGreaterThanOrEqual(all.count, 144)
        XCTAssertEqual(all.count, Set(all.map(\.id)).count)
        XCTAssertEqual(HardwareCatalog.search(all, query: "mac16,8", brand: "Apple", family: "MacBook Pro", category: .laptop).first?.id, "Mac16,8")
        XCTAssertFalse(HardwareCatalog.search(all, query: "m4 pro", brand: "Apple", family: nil, category: .laptop).isEmpty)
        XCTAssertEqual(db.product("Synology DS923+")?.category, .nas)
        XCTAssertEqual(HardwareCatalog.search(all, query: "群晖 923", brand: nil, family: nil, category: nil).first?.name, "DS923+")
        let reordered = HardwareCatalog.prioritize(all, selectedID: "Mac16,8")
        XCTAssertEqual(reordered.first?.id, "Mac16,8")
        XCTAssertEqual(reordered[1].family, "MacBook Pro")
        XCTAssertEqual(Set(reordered), Set(all))
        XCTAssertNil(db.product("Mac16,80000"))
        XCTAssertNil(db.match(["Mac16,8", "Mac16,10"]))
        XCTAssertNil(db.match(["Mac16,8","Unknown"]))
        XCTAssertEqual(db.match([" Mac16,8 ","MAC16,8"])?.id,"Mac16,8")
    }

    func testLegacyTVFallbackVersusDeliberateOverride() async throws {
        let product = try XCTUnwrap(db.product("Mac16,8"))
        var old = DeviceAppearance(icon:"tv",colorHex:"#456789")
        let resolved = DeviceCardStyle.resolve(old, product: product, legacyDefault: true)
        XCTAssertEqual(resolved.hardware?.productID, product.id)
        XCTAssertEqual(resolved.colorHex, old.colorHex)
        old.hardware = .init(source: .symbol)
        XCTAssertEqual(DeviceCardStyle.resolve(old, product: product, legacyDefault: true).icon, "tv")
        old.hardware = nil
        old.emoji = "🖥"
        XCTAssertEqual(DeviceCardStyle.resolve(old, product: product, legacyDefault: true).hardware?.source, .symbol)
    }
}

extension HardwareCatalogTests {
    func testSelectionAndFinishStaySeparateFromDiscoveryAndTint() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("devices.json")
        var directory = try DeviceDirectory(fileURL: url)
        let observation = DeviceObservation(kind: .airplay, name: "Station", host: "test.local", port: 7000,
                                            model: "Mac16,8", evidence: [], source: "test", observedAt: .now)
        let entry = try directory.saveEntry(observation, nickname: "Studio")
        let previous = try JSONDecoder().decode(DeviceAppearance.self, from: Data(##"{"icon":"tv","colorHex":"#AB6041"}"##.utf8))
        try directory.setAppearance(previous, for: entry.deviceID)
        func style(_ db: DeviceDirectory) -> DeviceAppearance {
            DeviceCardStyle.appearance(for: db.profiles[0], entries: db.entries)
        }
        XCTAssertEqual(style(directory).hardware?.productID, "Mac16,8")
        XCTAssertEqual(style(directory).colorHex, previous.colorHex)
        let manual = HardwareChoice(source: .product, productID: "Mac16,10")
        try directory.setAppearance(.init(icon:"macmini",colorHex:"#432123",hardware: manual), for: entry.deviceID)
        let restored = try DeviceDirectory(fileURL: url)
        XCTAssertEqual(DeviceCardStyle.product(style(restored))?.family, "Mac mini")
        XCTAssertEqual(restored.entries.first?.observation, observation)
        XCTAssertEqual(restored.profiles.first?.nickname, "Studio")
        let automatic = HardwareChoice(source: .automatic, productID: "Mac16,8", finish: 9)
        try directory.setAppearance(.init(icon:"tv", colorHex:"#456789", hardware: automatic), for: entry.deviceID)
        XCTAssertEqual(style(directory).hardware, automatic)
        XCTAssertNil(automatic.resolved(with: db.product("Mac16,10")).finish)
        XCTAssertNil(automatic.resolved(with: nil).productID)
    }

    func testFinishAndNoFalseSystemImage() async throws {
        let product = try XCTUnwrap(db.product("Mac16,8"))
        let finishes = HardwareArtwork.finishes(for: product)
        if HardwareCatalog.type(for: "Mac16,8@ECOLOR=9")?.identifier.hasSuffix("-space-black") == true {
            XCTAssertTrue(finishes.contains { $0.code == 9 && $0.key == "space-black" })
            XCTAssertNotNil(HardwareArtwork.image(for: .init(source: .product,productID: product.id,finish: 9)))
        }
        XCTAssertNil(HardwareArtwork.image(for: .init(source: .product, productID: "unknown-device")))
        XCTAssertNil(HardwareArtwork.image(for: .init(source: .product, productID: "synology-ds923+")))
        XCTAssertNil(HardwareArtwork.image(for: .init(source: .symbol, productID: product.id)))
        XCTAssertFalse(db.product("Mac16,8")?.shortName.isEmpty ?? true)
    }
}

extension HardwareCatalogTests {
    func testImageImportAndReopenWithoutOriginalFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("devices.json")
        let file = folder.appendingPathComponent("test.png")
        try Data("not an image".utf8).write(to: file)
        XCTAssertNil(HardwareImageImport.thumbnail(from: file))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,pixelsWide: 640,pixelsHigh: 320,
            bitsPerSample: 8, samplesPerPixel: 4,hasAlpha: true,isPlanar: false,colorSpaceName: .deviceRGB,
            bytesPerRow: 0,bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        let data = try XCTUnwrap(HardwareImageImport.thumbnail(from: file))
        XCTAssertLessThanOrEqual(data.count, HardwareImageImport.limit)
        XCTAssertLessThanOrEqual(try XCTUnwrap(NSBitmapImageRep(data: data)).pixelsWide, 384)
        let custom = HardwareChoice(source: .image, png: data)
        var directory = try DeviceDirectory(fileURL: url)
        let entry = try directory.saveEntry(.init(kind: .ssh, name: "Lab", host: "lab.local.", port: 22, model: nil,
            evidence: [.init(kind:"ssh.ssh-ed25519", value:"SHA256:example")], source:"manual",observedAt: .now), nickname:nil)
        try directory.setAppearance(.init(icon:"server.rack",colorHex:"#AB6041",hardware:custom), for:entry.deviceID)
        try FileManager.default.removeItem(at:file)
        let reopened = try DeviceDirectory(fileURL:url)
        let stored = try XCTUnwrap(reopened.profiles.first?.appearance?.hardware)
        XCTAssertEqual(custom, stored)
        XCTAssertNotNil(HardwareArtwork.image(for: stored))
    }
}
