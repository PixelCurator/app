import XCTest
@preconcurrency import Photos
import CoreGraphics
@testable import PixelCurator

/// Pause / resume of an indexing run (#99).
@MainActor
final class EmbeddingIndexerPauseTests: XCTestCase {

    private let assets: [PHAsset] = (1...3).map { StubPHAsset(localIdentifier: "asset-\($0)") }

    func testPauseStopsRun_andResumeEmbedsOnlyTheRest() async throws {
        let stack = try makeInMemoryStack()
        let embedder = HookedEmbedder()
        let indexer = EmbeddingIndexer(
            context: stack.context,
            embedder: embedder,
            modelStore: ModelStore(),
            cgImageProvider: AlwaysSyntheticCGImageProvider()
        )
        let store = EmbeddingStore(context: stack.context)
        let modelID = CLIPVariant.bundledDefault.modelID

        // Pause while the first asset is being embedded.
        await embedder.setHook { await MainActor.run { indexer.pause() } }
        await indexer.index(assets: assets)

        XCTAssertTrue(indexer.isPaused)
        XCTAssertFalse(indexer.isIndexing)
        XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID), ["asset-1"])

        // A library change must not restart a paused run.
        await embedder.setHook(nil)
        await indexer.index(assets: assets)
        var calls = await embedder.callCount
        XCTAssertEqual(calls, 1)

        indexer.resume()
        await indexer.index(assets: assets)

        XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID).count, 3)
        calls = await embedder.callCount
        XCTAssertEqual(calls, 3, "The indexed asset must not be embedded again")
    }
}

private actor HookedEmbedder: ImageEmbedding {
    nonisolated var embeddingDimension: Int { 4 }
    private(set) var callCount = 0
    private var hook: (@Sendable () async -> Void)?

    func setHook(_ hook: (@Sendable () async -> Void)?) { self.hook = hook }

    func embed(_ cgImage: CGImage) async throws -> [Float] {
        callCount += 1
        await hook?()
        return [0.5, 0.5, 0.5, 0.5]
    }
}
