import XCTest
import SwiftData
@testable import PixelCurator

/// Smoke test for the production-shaped path: a real on-disk store built from
/// the production `AppSchema`, closed, and re-opened. Complements the
/// in-memory fixtures (#91).
@MainActor
final class OnDiskStoreSmokeTests: XCTestCase {

    func testDataSurvivesDroppingAndReopeningTheContainer() throws {
        let url = try makeTempStoreURL()
        let modelID = CLIPVariant.bundledDefault.modelID

        do {
            let first = try TestModelStack.onDisk(at: url)
            let store = EmbeddingStore(context: first.context)
            store.upsert(
                assetID: "asset-1",
                modelID: modelID,
                vector: Similarity.normalize([1, 0, 0, 0]),
                assetModificationDate: nil
            )
            store.markUnindexable(assetID: "asset-2", modelID: modelID, modificationDate: nil)
            CorrectionStore(context: first.context)
                .record(assetID: "asset-3", albumName: "Beach", modelID: modelID)
            try first.context.save()

            XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID), ["asset-1"])
            XCTAssertEqual(Set(store.unindexableRecords(modelID: modelID).keys), ["asset-2"])
            withExtendedLifetime(first) {}
        }

        // The first container is gone; open a fresh one over the same file.
        let second = try TestModelStack.onDisk(at: url)
        let store = EmbeddingStore(context: second.context)
        XCTAssertEqual(store.embeddedAssetIDs(modelID: modelID), ["asset-1"])
        XCTAssertEqual(Set(store.unindexableRecords(modelID: modelID).keys), ["asset-2"])
        let correction = try XCTUnwrap(
            CorrectionStore(context: second.context).correction(assetID: "asset-3", modelID: modelID)
        )
        XCTAssertEqual(correction.albumName, "Beach")
        withExtendedLifetime(second) {}
    }
}
