import AppKit
import BlocksCore
import CryptoKit
import ImageIO
import XCTest
@testable import Blocks

@MainActor
final class ClipboardScreenshotRecognitionTests: XCTestCase {
    private func fixture() throws -> ClipboardRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = try AppDatabase.open(environment: StorageEnvironment(rootDirectory: root))
        addTeardownBlock {
            database.close()
            try? FileManager.default.removeItem(at: root)
        }
        return ClipboardRepository(database: database)
    }

    private func image(_ id: String, data: Data, source: String = "sample.app") -> ClipboardLiveCaptureSnapshot {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let record = ClipboardRecorderRecord(
            id: id, createdAt: Date(), changeCount: 1, kind: .image,
            formatSummary: .init(itemCount: 1, types: ["public.png"], byteCount: data.count),
            sourceApp: .init(bundleIdentifier: source, localizedName: "Example", sourceAppIsCandidate: true),
            signatureSHA256: digest, signatureSHA256_12: String(digest.prefix(12)),
            fixtureOwned: true, restorable: true, summary: "Image")
        return .init(record: record, payload: .init(recordID: id, kind: .image, pngData: data))
    }

    private func start(_ store: ClipboardStore, privacy: PrivacyPolicySnapshot = .init()) async throws -> PrivacyCaptureAdmissionGate {
        let gate = PrivacyCaptureAdmissionGate()
        gate.open(generation: 0)
        store.configureScreenshotRecognition(privacy: privacy, admission: gate.token(generation: 0))
        XCTAssertTrue(store.loadRepositoryState(limit: 100))
        try await waitUntil { store.tagStore.screenshotTag != nil }
        return gate
    }

    private func waitUntil(_ predicate: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try !predicate() {
            guard ContinuousClock.now < deadline else { throw TestFailure.timedOut }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private enum TestFailure: Error { case timedOut }

    func testSlowClassificationDoesNotBlockCaptureOrSearchAndPublishesToActiveFilter() async throws {
        let repository = try fixture()
        let started = expectation(description: "classifier entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = ClipboardStore(repository: repository, screenshotClassifier: { _ in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { XCTFail("classifier blocked capture"); return nil }
            return true
        })
        _ = try await start(store)
        let input = image("live", data: Data([1, 2, 3]))
        let result = await store.ingestLiveCaptureAsync(input, capturePolicy: .init(), cleanupMode: .count,
            retentionPolicy: .forever, maxItems: 100, preserveFavorite: true)
        XCTAssertTrue(result.durablyCommitted)
        await fulfillment(of: [started], timeout: 2)
        try await waitUntil { store.currentSearchResult.records.map(\.id) == ["live"] }
        XCTAssertEqual(try repository.readImageData(recordID: "live"), Data([1, 2, 3]))
        let text = try XCTUnwrap(ClipboardExplicitTextSnapshotFactory.make(text: "another item", recordID: "text", changeCount: 2))
        let next = await store.ingestLiveCaptureAsync(text, capturePolicy: .init(), cleanupMode: .count,
            retentionPolicy: .forever, maxItems: 100, preserveFavorite: true)
        XCTAssertTrue(next.durablyCommitted)
        store.setTagFilter(ClipboardTagRepository.screenshotTagID)
        try await waitUntil { store.currentSearchResult.records.isEmpty }
        release.signal()
        try await waitUntil { store.currentSearchResult.records.map(\.id) == ["live"] }
        XCTAssertEqual(try repository.loadRecord(recordID: "live")?.origin, .clipboard)
        let removed = await store.tagStore.setScreenshotClassification(for: input.record, isScreenshot: false)
        XCTAssertTrue(removed)
        try await waitUntil { store.currentSearchResult.records.isEmpty }
        store.clearFilters()
        store.setFormatFilter(.image)
        try await waitUntil { store.currentSearchResult.records.map(\.id) == ["live"] }
    }

    func testBackfillSkipsExcludedSourcesAndBadDataWithoutStarvingOlderPages() async throws {
        let repository = try fixture()
        let tags = ClipboardTagRepository(repository: repository)
        for number in 1...8 {
            let item = image("history-\(number)", data: Data([UInt8(number)]),
                             source: number == 6 ? "private.app" : "other.app")
            _ = try repository.insert(record: item.record, payload: item.payload)
        }
        let store = ClipboardStore(repository: repository, screenshotClassifier: { data in
            XCTAssertNotEqual(data.first, 6)
            return data.first == 8 ? nil : data.first == 1
        })
        store.recorderPaused = true
        _ = try await start(store, privacy: .init(restrictedBundleIDs: ["private.app"]))
        XCTAssertEqual(try tags.pendingScreenshotImages(limit: 10).count, 8)
        store.recorderPaused = false
        try await waitUntil { store.tagStore.isTagged(recordID: "history-1", tagID: ClipboardTagRepository.screenshotTagID) }
        XCTAssertEqual(Set(try tags.pendingScreenshotImages(limit: 10).map(\.id)), ["history-6", "history-8"])
    }

    func testManualCorrectionBeatsRunningVisionAndDoesNotChangeOrigin() async throws {
        let repository = try fixture()
        let item = image("manual", data: Data([4]))
        _ = try repository.insert(record: item.record, payload: item.payload)
        let started = expectation(description: "recognition in flight")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = ClipboardStore(repository: repository, screenshotClassifier: { _ in
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return false
        })
        _ = try await start(store)
        await fulfillment(of: [started], timeout: 2)
        let marked = await store.tagStore.setScreenshotClassification(for: item.record, isScreenshot: true)
        XCTAssertTrue(marked)
        release.signal()
        await store.waitForScreenshotRecognition()
        let tags = ClipboardTagRepository(repository: repository)
        XCTAssertTrue(try tags.loadRecordTags(recordIDs: ["manual"])["manual", default: []].contains(where: \.isScreenshot))
        XCTAssertEqual(try repository.loadRecord(recordID: "manual")?.origin, .clipboard)
    }

    func testRevocationDeletionOrDisableDuringInferenceDropsLateResult() async throws {
        for scenario in ["privacy", "delete", "disabled", "update"] {
            let repository = try fixture()
            let input = image("late", data: Data([3]))
            _ = try repository.insert(record: input.record, payload: input.payload)
            // OCR has its own independent update lease, including its startup
            // delay. This test isolates whether classification blocks an update.
            let document = try XCTUnwrap(repository.loadSearchDocument(recordID: input.record.id))
            XCTAssertTrue(try repository.updateOCRResult(recordID: input.record.id,
                revision: document.revision, text: nil, state: .notRequired))
            let started = expectation(description: "waiting: \(scenario)")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let store = ClipboardStore(repository: repository, screenshotClassifier: { _ in
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return true
            })
            let privacy = try await start(store)
            await fulfillment(of: [started], timeout: 2)
            switch scenario {
            case "privacy": privacy.invalidate(generation: 1)
            case "delete": _ = try repository.delete(recordID: input.record.id)
            case "disabled":
                let disabled = await store.tagStore.setScreenshotTagEnabled(false)
                XCTAssertTrue(disabled)
            default:
                XCTAssertEqual(store.applicationUpdateGate.activeOperationCount, 0)
                try store.pauseForApplicationUpdate()
            }
            release.signal()
            await store.waitForScreenshotRecognition()
            let tags = ClipboardTagRepository(repository: repository)
            if scenario == "disabled" { _ = try tags.setScreenshotTagEnabled(true) }
            XCTAssertEqual(try tags.pendingScreenshotImages(limit: 1).count, scenario == "delete" ? 0 : 1)
            XCTAssertFalse(try tags.loadRecordTags(recordIDs: ["late"])["late", default: []].contains(where: \.isScreenshot))
        }
    }

    func testExplicitMetadataIsExactAndMalformedInputFailsSoftly() {
        let marker: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Screenshot"]]
        XCTAssertTrue(ClipboardScreenshotClassifier.hasScreenshotMarker(marker))
        XCTAssertFalse(ClipboardScreenshotClassifier.hasScreenshotMarker([
            kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "Not a screenshot"]]))
        XCTAssertNil(ClipboardScreenshotClassifier.classify(Data([1, 2, 3])))
    }

    func testRealVisionBackfillsBrowserCaptureButNotAppIconWithoutSourceAllowlist() async throws {
        let repo = try fixture()
        let captureURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "frame-0000", withExtension: "png", subdirectory: "Fixtures/Scrolling"))
        let capture = try Data(contentsOf: captureURL)
        let iconURL = try XCTUnwrap(Bundle.main.url(forResource: "AppIcon", withExtension: "icns"))
        let iconTIFF = try XCTUnwrap(NSImage(contentsOf: iconURL)?.tiffRepresentation)
        let icon = try XCTUnwrap(NSBitmapImageRep(data: iconTIFF)?.representation(using: .png, properties: [:]))
        for item in [image("browser", data: capture), image("icon", data: icon)] {
            _ = try repo.insert(record: item.record, payload: item.payload)
        }
        let store = ClipboardStore(repository: repo)
        _ = try await start(store)
        await store.waitForScreenshotRecognition()
        let tags = ClipboardTagRepository(repository: repo)
        let classified = try tags.loadRecordTags(recordIDs: ["browser", "icon"])
        XCTAssertTrue(classified["browser", default: []].contains(where: \.isScreenshot))
        XCTAssertFalse(classified["icon", default: []].contains(where: \.isScreenshot))
        XCTAssertTrue(try tags.pendingScreenshotImages(limit: 2).isEmpty)
    }
}
