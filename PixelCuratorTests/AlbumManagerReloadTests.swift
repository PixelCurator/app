import XCTest
import SwiftData
@preconcurrency import Photos
@testable import PixelCurator

// MARK: - AlbumManagerReloadTests (#103)
//
// `AlbumManager.loadAlbums()` runs its PhotoKit read off the main actor, and
// loads overlap: every write starts one, and so does every library change.
// These tests pin the two guarantees callers rely on:
//
//   1. An older snapshot never overwrites a newer one (A3-08).
//   2. When `await loadAlbums()` returns, `albums` holds a snapshot taken
//      after the call started — the cascade prune reads the album list right
//      after it, and a list that misses a just-created album would prune that
//      album's corrections and undo history (A3-04).
//
// The album snapshots come from `FakePHPhotoLibraryAdapter`'s
// `AlbumListFetching` conformance; a real `PHFetchResult` cannot be
// fabricated with content.

@MainActor
final class AlbumManagerReloadTests: XCTestCase {

    private let old = AlbumManager.Album(id: "album-old", title: "Old", count: 3)
    private let new = AlbumManager.Album(id: "album-new", title: "New", count: 1)

    // MARK: - A3-08: overlapping loads

    /// The first load is still in flight (its snapshot predates the "New"
    /// album) when a second load starts and finishes. When the first one
    /// finally completes it must not replace the newer list.
    func testLoadAlbums_overlappingLoads_resolveToTheNewest() async {
        let fake = FakePHPhotoLibraryAdapter()
        fake.scriptAlbumLists([[old], [old, new]], holding: [0])
        let manager = AlbumManager(adapter: fake, albumList: fake)

        let olderLoad = Task { await manager.loadAlbums() }
        let olderStarted = await fake.waitForAlbumListFetches(1)
        XCTAssertTrue(olderStarted, "The first load never reached the album fetch")

        await manager.loadAlbums()
        XCTAssertEqual(manager.albums, [new, old], "The newer load publishes its (title-sorted) snapshot")

        fake.releaseAlbumListFetch(0)
        await olderLoad.value

        XCTAssertEqual(manager.albums, [new, old],
                       "A load that started earlier must not overwrite a newer snapshot")
    }

    /// Loads that do not overlap keep publishing, each replacing the last.
    func testLoadAlbums_sequentialLoads_eachPublish() async {
        let fake = FakePHPhotoLibraryAdapter()
        fake.scriptAlbumLists([[old, new], [old]])
        let manager = AlbumManager(adapter: fake, albumList: fake)

        await manager.loadAlbums()
        XCTAssertEqual(manager.albums, [new, old])

        await manager.loadAlbums()
        XCTAssertEqual(manager.albums, [old], "A later load may shrink the list — e.g. an album was deleted")
    }

    // MARK: - A3-04: prune after creating an album

    /// The cascade's sequence — reload albums, then prune by album name / id —
    /// run while a reload from before the album existed is still in flight.
    /// The corrections and the undo entry of the just-created album survive.
    func testPruneAfterCreatingAlbum_keepsItsCorrectionsAndDecisions() async throws {
        let fake = FakePHPhotoLibraryAdapter()
        fake.scriptAlbumLists([[old], [old, new]], holding: [0])
        let manager = AlbumManager(adapter: fake, albumList: fake)

        // A reload that started before "New" was created.
        let staleLoad = Task { await manager.loadAlbums() }
        let staleStarted = await fake.waitForAlbumListFetches(1)
        XCTAssertTrue(staleStarted, "The stale load never reached the album fetch")

        // "New" is created and the photo is assigned to it.
        let stack = try makeInMemoryStack()
        let corrections = CorrectionStore(context: stack.context)
        corrections.record(assetID: "asset-1", albumName: new.title, modelID: "mobileclip_s0")
        let log = DecisionLog(operations: MockAlbumOperations())
        log.record(
            asset: StubPHAsset(localIdentifier: "asset-1"),
            albumName: new.title,
            albumLocalIdentifier: new.id
        )

        // The cascade: wait for the fresh album list, then prune against it.
        await manager.loadAlbums()
        let pruned = corrections.prune(
            keepingAssetIDs: ["asset-1"],
            livingAlbumNames: Set(manager.albums.map(\.title))
        )
        let dropped = log.prune(
            keepingAssets: ["asset-1"],
            livingAlbumIDs: Set(manager.albums.map(\.id))
        )

        XCTAssertEqual(pruned, 0, "The new album's correction must not be pruned")
        XCTAssertEqual(
            corrections.correction(assetID: "asset-1", modelID: "mobileclip_s0")?.albumName,
            new.title
        )
        XCTAssertEqual(dropped, 0, "The new album's undo entry must not be dropped")
        XCTAssertTrue(log.canUndo)

        // The stale load finishing late must not bring the old list back for
        // the next prune.
        fake.releaseAlbumListFetch(0)
        await staleLoad.value
        XCTAssertEqual(Set(manager.albums.map(\.id)), [old.id, new.id])
    }
}
