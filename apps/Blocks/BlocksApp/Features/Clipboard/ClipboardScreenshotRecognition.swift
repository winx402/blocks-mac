import BlocksCore
import Foundation
import ImageIO
import Vision

/// A content classification, not evidence that the user invoked Blocks' capture tool.
/// nil = no reliable decision (e.g. missing model); leave eligible for a later pass.
enum ClipboardScreenshotClassifier {
    static let minimumConfidence: Float = 0.70

    static func classify(_ data: Data) -> Bool? {
        guard !data.isEmpty, data.count <= ClipboardBrokerLimits.maxCanonicalPNGBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= ClipboardManagementLimits.maxImagePixels / height
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        if hasScreenshotMarker(properties) { return true }

        // Vision returns multiple labels (often "document" ranks above
        // "screenshot"). Never infer provenance from dimensions or the active app.
        let request = VNClassifyImageRequest()
        request.preferBackgroundProcessing = true
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            guard let label = request.results?.first(where: { $0.identifier == "screenshot" }) else { return nil }
            return label.confidence >= minimumConfidence
        } catch { return nil }
    }

    static func hasScreenshotMarker(_ properties: [CFString: Any]) -> Bool {
        let fields = [
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyPNGDescription),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyPNGComment),
            (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription)
        ]
        return fields.contains { dictionary, key in
            guard let fields = properties[dictionary] as? [CFString: Any],
                  let value = fields[key] as? String, value.utf8.count <= 64 else { return false }
            return ["screenshot", "screen shot", "screen capture", "屏幕截图", "截屏", "スクリーンショット"]
                .contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }
}

/// One bounded, low-priority consumer per store. Wakeups carry no image bytes.
/// The durable pending query covers missed wakeups and older history on startup.
@MainActor
final class ClipboardScreenshotRecognition {
    typealias Classify = @Sendable (Data) -> Bool?

    private let repository: ClipboardRepository
    private let mutations: ClipboardRepositoryMutationExecutor
    private let gate: ApplicationOperationAdmissionGate
    private let classify: Classify
    private let inferenceQueue = DispatchQueue(label: "app.blocks.clipboard.screenshot-inference", qos: .utility)
    private let onChange: @MainActor () -> Void
    private var policy: ClipboardCapturePolicy?
    private var admission: PrivacyCaptureAdmissionToken?
    private var task: Task<Void, Never>?
    private var requested = false
    private let generation = ClipboardCaptureGeneration()

    init(repository: ClipboardRepository, mutations: ClipboardRepositoryMutationExecutor,
         gate: ApplicationOperationAdmissionGate, classify: @escaping Classify,
         onChange: @escaping @MainActor () -> Void) {
        self.repository = repository
        self.mutations = mutations
        self.gate = gate
        self.classify = classify
        self.onChange = onChange
    }

    deinit {
        generation.invalidate()
        task?.cancel()
    }

    func configure(policy: ClipboardCapturePolicy?, admission: PrivacyCaptureAdmissionToken?) {
        generation.invalidate()
        task?.cancel()
        self.policy = policy
        self.admission = admission
        requested = false
        schedule()
    }

    func schedule() {
        guard let policy, let admission, gate.isAcceptingOperations else { return }
        if task != nil { requested = true; return }
        requested = false
        let epoch = generation.capture()
        task = Task.detached(priority: .utility) { [weak self, repository, mutations, gate, classify, generation, inferenceQueue] in
            let tags = ClipboardTagRepository(repository: repository)
            var cursor: ClipboardRecorderRecord?
            var prioritizeNew = false
            var needsCatchUp = false
            let batchSize = 4
            var lastPublication: ContinuousClock.Instant?
            while !Task.isCancelled {
                guard let batch = try? Self.withLease(gate, {
                    try tags.pendingScreenshotImages(limit: batchSize, before: prioritizeNew ? nil : cursor)
                }) else { break }
                var changed = false
                for record in batch {
                    guard !Task.isCancelled, gate.isAcceptingOperations else { break }
                    guard policy.privacySnapshot.match(sourceApp: record.sourceApp).decision == .allow,
                          admission.withAuthorizedAdmission({ true }) == true,
                          let data = try? Self.withLease(gate, { try repository.readImageData(recordID: record.id) }),
                          !Task.isCancelled else { continue }
                    // No SQLite statement, paste/commit permit, privacy lock,
                    // mutation queue or update lease is held while Vision runs.
                    let verdict: Bool? = await withCheckedContinuation { continuation in
                        inferenceQueue.async {
                            guard generation.isCurrent(epoch),
                                  admission.withAuthorizedAdmission({ true }) == true else {
                                continuation.resume(returning: nil)
                                return
                            }
                            continuation.resume(returning: autoreleasepool { classify(data) })
                        }
                    }
                    guard !Task.isCancelled, let verdict else { continue }
                    let id = record.id
                    let signature = record.signatureSHA256
                    let didChange: Bool = await withCheckedContinuation { continuation in
                        mutations.enqueue {
                            guard generation.isCurrent(epoch), let lease = gate.begin() else {
                                continuation.resume(returning: false)
                                return
                            }
                            defer { lease.release() }
                            let didUpdate = try? admission.withAuthorizedAdmission {
                                try ClipboardTagRepository(repository: repository).setScreenshotClassification(
                                    recordID: id, signature: signature, isScreenshot: verdict, manual: false
                                )?.affectedRecordIDs.isEmpty == false
                            }
                            continuation.resume(returning: didUpdate == true)
                        }
                    }
                    changed = changed || didChange
                    if changed, !Task.isCancelled,
                       lastPublication.map({ $0.duration(to: .now) >= .milliseconds(400) }) ?? true {
                        await self?.publishIfCurrent(epoch)
                        lastPublication = .now
                        changed = false
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if changed, !Task.isCancelled { await self?.publishIfCurrent(epoch) }
                guard !Task.isCancelled, gate.isAcceptingOperations else { break }
                // Alternate a fresh page and the next historical page. Never
                // lose the old cursor when new images arrive during backfill.
                if prioritizeNew {
                    needsCatchUp = needsCatchUp || batch.count == batchSize
                    prioritizeNew = false
                } else if batch.count == batchSize {
                    cursor = batch.last
                    prioritizeNew = await self?.takeRequest(epoch) == true
                } else if needsCatchUp {
                    cursor = nil
                    needsCatchUp = false
                } else { break }
            }
            await self?.finished()
        }
    }

    private func publishIfCurrent(_ epoch: UInt64) {
        if gate.isAcceptingOperations, generation.isCurrent(epoch) { onChange() }
    }

    private func takeRequest(_ epoch: UInt64) -> Bool {
        guard generation.isCurrent(epoch) else { return false }
        defer { requested = false }
        return requested
    }

    private func finished() {
        task = nil
        if requested { schedule() }
    }

    #if DEBUG
    func waitForIdle() async {
        while let task { await task.value }
    }
    #endif

    private nonisolated static func withLease<T>(
        _ gate: ApplicationOperationAdmissionGate, _ body: () throws -> T
    ) throws -> T {
        let lease = try gate.requireLease()
        defer { lease.release() }
        return try body()
    }
}
