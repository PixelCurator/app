import XCTest
@preconcurrency import Photos
import CoreGraphics
@testable import PixelCurator

/// Cancel / wait behaviour of an indexing run.
@MainActor
final class EmbeddingIndexerCancelTests: XCTestCase {

    private let assets: [PHAsset] = (1...3).map { StubPHAsset(localIdentifier: "asset-\($0)") }

    func testCancelAndWaitStopsAfterTheCurrentAsset() async throws {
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

        // Cancel while the first asset is being embedded.
        await embedder.setHook { await MainActor.run { indexer.cancelIndexing() } }
        await indexer.index(assets: assets)

        XCTAssertFalse(indexer.isIndexing)
        XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID), ["asset-1"])
        let calls = await embedder.callCount
        XCTAssertEqual(calls, 1)
    }

    func testCancelAndWaitIsSafeWhenIdle() async throws {
        let stack = try makeInMemoryStack()
        let indexer = EmbeddingIndexer(
            context: stack.context,
            embedder: HookedEmbedder(),
            modelStore: ModelStore(),
            cgImageProvider: AlwaysSyntheticCGImageProvider()
        )

        await indexer.cancelAndWait()

        XCTAssertFalse(indexer.isIndexing)
    }

    func testNewRunAfterCancelEmbedsOnlyTheRest() async throws {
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

        await embedder.setHook { await MainActor.run { indexer.cancelIndexing() } }
        await indexer.index(assets: assets)
        await embedder.setHook(nil)
        await indexer.index(assets: assets)

        XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID).count, 3)
        let calls = await embedder.callCount
        XCTAssertEqual(calls, 3, "The asset embedded before the cancel must not be embedded again")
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
