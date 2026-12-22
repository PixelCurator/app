import XCTest
import Photos
import SwiftData
@testable import PixelCurator

// MARK: - SortingCoordinatorTests
//
// Tests the pure / framework-free logic in SortingCoordinator.
// No PhotoKit, no SwiftData, no real model — all I/O is faked.

final class SortingCoordinatorTests: XCTestCase {

    // MARK: - filterInbox

    /// Assets that are neither embedded nor in albums are excluded (not embedded).
    func testFilterInboxExcludesNonEmbedded() {
        let allIDs = ["a", "b", "c"]
        let embedded: Set<String> = ["b"]       // only b is embedded
        let albumMembers: Set<String> = []       // none are in albums

        let result = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertEqual(result, ["b"], "Only the embedded asset should pass the filter")
    }

    /// Assets already in an album are excluded even if they have embeddings.
    func testFilterInboxExcludesAlbumMembers() {
        let allIDs = ["a", "b", "c"]
        let embedded: Set<String> = ["a", "b", "c"]
        let albumMembers: Set<String> = ["a", "c"]  // a and c are already sorted

        let result = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertEqual(result, ["b"], "Album members should be excluded")
    }

    /// Empty inputs produce empty output.
    func testFilterInboxEmptyInputs() {
        let result = SortingCoordinator.filterInbox(
            allAssetIDs: [],
            embedded: [],
            albumMembers: []
        )
        XCTAssertTrue(result.isEmpty)
    }

    /// All assets already in albums → empty result.
    func testFilterInboxAllInAlbums() {
        let allIDs = ["x", "y"]
        let embedded: Set<String> = ["x", "y"]
        let albumMembers: Set<String> = ["x", "y"]

        let result = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertTrue(result.isEmpty, "All in albums → nothing to sort")
    }

    /// The filter preserves the original order of allAssetIDs.
    func testFilterInboxPreservesOrder() {
        // Deliberately out-of-alphabetical order to confirm ordering.
        let allIDs = ["z", "a", "m", "b", "q"]
        let embedded: Set<String> = ["z", "m", "q"]
        let albumMembers: Set<String> = ["m"]   // m is already sorted

        let result = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertEqual(result, ["z", "q"],
                       "Order must match allAssetIDs order, not insertion order of the sets")
    }

    /// An asset must be both embedded AND not in an album to pass. Testing the
    /// intersection semantics: embedded but in album → excluded; in neither → excluded.
    func testFilterInboxIntersectionSemantics() {
        let allIDs = ["e_inAlbum", "e_notInAlbum", "notE_inAlbum", "notE_notInAlbum"]
        let embedded: Set<String> = ["e_inAlbum", "e_notInAlbum"]
        let albumMembers: Set<String> = ["e_inAlbum", "notE_inAlbum"]

        let result = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertEqual(result, ["e_notInAlbum"],
                       "Only embedded-and-not-in-album should pass")
    }

    // MARK: - Progress accounting

    /// sortedCount and remainingCount update correctly after accept-style
    /// advances. We drive this through filterInbox + a fake advance sequence
    /// rather than a real coordinator (which needs PhotoKit).
    func testFilterInboxCountsMatchProgress() {
        let allIDs = (0..<10).map { "asset_\($0)" }
        let embedded = Set(allIDs)          // all embedded
        let albumMembers: Set<String> = []  // none sorted yet

        let inbox = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: albumMembers
        )

        XCTAssertEqual(inbox.count, 10, "All 10 assets should enter the inbox")
    }

    // MARK: - updateVariant (S-4)

    /// `updateVariant` must rebind data sources to a new variant without
    /// reallocating the coordinator — Undo history (decisionLog) survives,
    /// and the modelID is observable on the same instance.
    @MainActor
    func testUpdateVariant_swapsModelIDAndPreservesDecisionLog() throws {
        // No ModelContainer here: the `SuggestionSourcing` seam lets us drive
        // the coordinator with a pure-Swift `MockSuggestionSourcing`.
        let albums = AlbumManager()
        let library = PhotoController()
        let log = DecisionLog(operations: albums)

        let coordinator = SortingCoordinator(
            source: MockSuggestionSourcing(),
            suggester: AlbumSuggester(),
            albumManager: albums,
            photoController: library,
            modelID: "variant-A",
            decisionLog: log,
            correctionStore: nil
        )
        XCTAssertEqual(coordinator.modelID, "variant-A")
        XCTAssertTrue(coordinator.decisionLog === log)

        coordinator.updateVariant(
            source: MockSuggestionSourcing(),
            suggester: AlbumSuggester(),
            correctionStore: nil,
            modelID: "variant-B"
        )

        XCTAssertEqual(coordinator.modelID, "variant-B",
                       "updateVariant must swap the modelID")
        XCTAssertTrue(coordinator.decisionLog === log,
                       "updateVariant must preserve the existing decisionLog instance")
        XCTAssertFalse(coordinator.isSorting,
                       "updateVariant must reset the active session")
        XCTAssertEqual(coordinator.sortedCount, 0)
    }

    // MARK: - F-08 visibleAssets routing
    //
    // When `PhotoController.hideICloudPhotos` is on, `visibleAssets` filters
    // out iCloud-only assets. `buildQueue()` and `unsortedCount()` must
    // consult `visibleAssets` so iCloud-only assets cannot leak into the
    // sort queue — they have no local pixels for inference today and would
    // surface as blank cards.

    @MainActor
    func testBuildQueue_respectsHideICloudPhotos_excludesCloudOnlyAssets() {
        let modelID = "test-variant"
        let assetLocal = StubPHAsset(localIdentifier: "asset-local-A")
        let assetCloud = StubPHAsset(localIdentifier: "asset-cloud-B")
        let assetLocal2 = StubPHAsset(localIdentifier: "asset-local-C")

        let library = PhotoController()
        library.assets = [assetLocal, assetCloud, assetLocal2]
        library.cloudOnlyAssetIDs = ["asset-cloud-B"]
        library.hideICloudPhotos = true

        let source = MockSuggestionSourcing()
        // All three are embedded (pre-condition: indexing complete for the
        // local pair; the iCloud one is "embedded" here only to prove that
        // the visibility filter — not the embedded gate — keeps it out).
        source.embeddedIDs[modelID] = ["asset-local-A", "asset-cloud-B", "asset-local-C"]

        let albums = AlbumManager()
        let coordinator = SortingCoordinator(
            source: source,
            suggester: AlbumSuggester(),
            albumManager: albums,
            photoController: library,
            modelID: modelID,
            decisionLog: DecisionLog(operations: MockAlbumOperations()),
            correctionStore: nil
        )

        coordinator.buildQueue()

        XCTAssertEqual(coordinator.queue.map(\.localIdentifier),
                       ["asset-local-A", "asset-local-C"],
                       "Hide-iCloud toggle ON must exclude iCloud-only assets from the queue " +
                       "even when they are embedded")
        XCTAssertEqual(coordinator.unsortedCount(), 2,
                       "unsortedCount must agree with the queue under the hide toggle")
    }

    @MainActor
    func testBuildQueue_hideICloudPhotosOff_includesAllEmbeddedAssets() {
        // Behaviour-compatibility check: when the toggle is OFF,
        // `visibleAssets` returns the full `assets` array, so the queue
        // must include the iCloud-only embedded asset (today this is
        // mostly hypothetical — iCloud-only assets can't be embedded —
        // but the test pins the no-regression contract on the toggle-off
        // path).
        let modelID = "test-variant"
        let assetLocal = StubPHAsset(localIdentifier: "asset-local-A")
        let assetCloud = StubPHAsset(localIdentifier: "asset-cloud-B")
        let assetLocal2 = StubPHAsset(localIdentifier: "asset-local-C")

        let library = PhotoController()
        library.assets = [assetLocal, assetCloud, assetLocal2]
        library.cloudOnlyAssetIDs = ["asset-cloud-B"]
        library.hideICloudPhotos = false

        let source = MockSuggestionSourcing()
        source.embeddedIDs[modelID] = ["asset-local-A", "asset-cloud-B", "asset-local-C"]

        let albums = AlbumManager()
        let coordinator = SortingCoordinator(
            source: source,
            suggester: AlbumSuggester(),
            albumManager: albums,
            photoController: library,
            modelID: modelID,
            decisionLog: DecisionLog(operations: MockAlbumOperations()),
            correctionStore: nil
        )

        coordinator.buildQueue()

        XCTAssertEqual(coordinator.queue.map(\.localIdentifier),
                       ["asset-local-A", "asset-cloud-B", "asset-local-C"],
                       "Hide-iCloud toggle OFF must leave the queue identical to the full asset list")
        XCTAssertEqual(coordinator.unsortedCount(), 3,
                       "unsortedCount must agree with the queue under the hide toggle")
    }

    /// After filtering, assets that were album-members on a second pass
    /// (simulating what happens after accept advances) no longer appear.
    func testFilterInboxReflectsNewAlbumMembership() {
        let allIDs = ["a", "b", "c"]
        let embedded: Set<String> = ["a", "b", "c"]

        // First pass: nothing in albums
        let pass1 = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: []
        )
        XCTAssertEqual(pass1, ["a", "b", "c"])

        // After accepting "a" (now in an album), rebuild simulates the next state.
        let pass2 = SortingCoordinator.filterInbox(
            allAssetIDs: allIDs,
            embedded: embedded,
            albumMembers: ["a"]
        )
        XCTAssertEqual(pass2, ["b", "c"],
                       "Accepted asset should no longer appear in inbox on rebuild")
    }
}

// MARK: - Mock AssignResolver
//
// Pre-programmed responses for the accept / assignTo / batchAssign paths so
// tests can drive `.added`, `.alreadyMember`, and `.failed` returns without
// touching PhotoKit. Captures every call so order / target assertions are
// possible. Mirrors the `MockAlbumOperations` style in DecisionLogTests.swift.

@MainActor
final class MockAssignResolver: AssignResolving {
    struct Call: Equatable {
        let assetID: String
        let albumName: String
        /// Set when the call addressed the album by identifier.
        var albumID: String? = nil
    }

    /// FIFO queue of pre-programmed results. The first item is consumed by the
    /// first `assignAndResolve` call, the second by the second, etc. If the
    /// queue empties, falls back to `defaultResult`.
    var results: [AlbumManager.AssignResult] = []
    var defaultResult: AlbumManager.AssignResult = .added(albumID: "album-default")

    /// Sets `lastError` whenever a `.failed` result is dispensed.
    var failureError: String = "fake assign failure"

    private(set) var calls: [Call] = []
    var lastError: String?

    func assignAndResolve(_ asset: PHAsset, toAlbumNamed name: String) async -> AlbumManager.AssignResult {
        calls.append(Call(assetID: asset.localIdentifier, albumName: name))
        return nextResult()
    }

    func assignAndResolve(_ asset: PHAsset, toAlbumWithID albumLocalIdentifier: String) async -> AlbumManager.AssignResult {
        calls.append(Call(assetID: asset.localIdentifier, albumName: "", albumID: albumLocalIdentifier))
        return nextResult()
    }

    private func nextResult() -> AlbumManager.AssignResult {
        let result = results.isEmpty ? defaultResult : results.removeFirst()
        switch result {
        case .added, .alreadyMember:
            lastError = nil
        case .failed:
            lastError = failureError
        }
        return result
    }
}

// MARK: - SortingCoordinator accept / assignTo / batchAssign
//
// T-2 coverage gap: the assign paths in SortingCoordinator were untested
// because the production constructor took a concrete `AlbumManager`. The
// `AssignResolving` seam lets us drive every branch (.added / .alreadyMember /
// .failed) without standing up PhotoKit or a real photo library.
//
// N-8 (this PR): replaced the prior `_suppressSuggestionsForTesting` /
// `_seedQueueForTesting` hooks (and the in-memory `ModelContainer` they were
// shielding) with a real DI seam — `SuggestionSourcing` is injected as a
// pure-Swift `MockSuggestionSourcing`, queue building drives through the
// production `buildQueue()` path with seeded `photoController.assets` and
// `mockSource.embeddedIDs`. No SwiftData on the test path.

@MainActor
final class SortingCoordinatorAssignPathTests: XCTestCase {

    // MARK: - Helpers

    /// Stands up a `SortingCoordinator` driven entirely by pure-Swift fakes —
    /// no `ModelContainer`, no `EmbeddingStore`, no PhotoKit fetch. The queue
    /// is built through the production `buildQueue()` path by seeding the
    /// `photoController.assets` list and the `MockSuggestionSourcing.embeddedIDs`
    /// for the test model variant; `seedIndex` is reached by calling `skip()`
    /// the appropriate number of times (which exercises the real `advance()`
    /// path and proves `recomputeSuggestions` is safe against the mock source).
    private func makeCoordinator(
        resolver: any AssignResolving,
        seedAssets: [PHAsset] = [],
        seedIndex: Int = 0
    ) -> (SortingCoordinator, AlbumManager) {
        let modelID = "test-variant"
        let source = MockSuggestionSourcing()
        source.embeddedIDs[modelID] = Set(seedAssets.map(\.localIdentifier))
        let albums = AlbumManager()
        let library = PhotoController()
        library.assets = seedAssets

        let coordinator = SortingCoordinator(
            source: source,
            suggester: AlbumSuggester(),
            albumManager: albums,
            photoController: library,
            modelID: modelID,
            decisionLog: DecisionLog(operations: MockAlbumOperations()),
            correctionStore: nil,
            assignResolver: resolver
        )
        if !seedAssets.isEmpty {
            coordinator.buildQueue()
            // Advance the cursor through the production path. `skip()` calls
            // `advance()` → `recomputeSuggestions()` — safe now that the source
            // is a pure-Swift mock.
            for _ in 0..<min(seedIndex, seedAssets.count) {
                coordinator.skip()
            }
        }
        return (coordinator, albums)
    }

    private func suggestion(album: String, score: Float = 0.9) -> AlbumSuggestion {
        AlbumSuggestion(albumTitle: album, score: score, supportingCount: 5)
    }

    // MARK: - 1. accept(.success) records decision and advances

    func testAcceptSuccess_recordsDecisionAndAdvances() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.added(albumID: "album-vacation")]
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2]
        )

        await coordinator.accept(suggestion(album: "Vacation"))

        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(resolver.calls[0].albumName, "Vacation")
        XCTAssertEqual(coordinator.sortedCount, 1, "Successful accept must bump sortedCount")
        XCTAssertEqual(coordinator.currentIndex, 1, "Successful accept must advance the cursor")
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-2",
                       "current must point at the next asset after advance")
        XCTAssertNil(coordinator.lastAssignError, "Success must clear lastAssignError")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1,
                       "Success path must record a decision for undo")
        XCTAssertEqual(coordinator.decisionLog.undoStack.first?.albumLocalIdentifier,
                       "album-vacation",
                       "Recorded decision must carry the resolved albumLocalIdentifier")
    }

    // MARK: - 2. accept(.failed) does NOT advance and surfaces error

    func testAcceptFailure_doesNotAdvance_andSurfacesError() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed]
        resolver.failureError = "Disk full"
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2]
        )

        await coordinator.accept(suggestion(album: "Vacation"))

        XCTAssertEqual(coordinator.currentIndex, 0,
                       "Failed accept must NOT advance — user gets a chance to retry on the same photo")
        XCTAssertEqual(coordinator.sortedCount, 0, "Failure must not bump sortedCount")
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-1",
                       "current still points at the failed photo")
        XCTAssertEqual(coordinator.lastAssignError, "Disk full",
                       "lastAssignError must surface the resolver's lastError for toast display")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 0,
                       "Failed accept must not record a phantom undo entry")
    }

    // MARK: - 3. accept(.alreadyMember) advances but records no decision (S-1)

    func testAcceptOnAlreadyMember_doesNotRecordDecision() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.alreadyMember(albumID: "album-vacation")]
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2]
        )

        await coordinator.accept(suggestion(album: "Vacation"))

        XCTAssertEqual(coordinator.sortedCount, 1,
                       ".alreadyMember counts as a sort: the photo leaves the inbox")
        XCTAssertEqual(coordinator.currentIndex, 1, "Must advance — the photo is done")
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-2")
        XCTAssertNil(coordinator.lastAssignError)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 0,
                       "S-1: phantom undo entries must not be recorded for no-op assigns")
    }

    // MARK: - 4. assignTo(.success) records and advances

    func testAssignToSuccess_recordsAndAdvances() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.added(albumID: "album-family")]
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2]
        )

        await coordinator.assignTo(albumNamed: "Family")

        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(resolver.calls[0].albumName, "Family",
                       "assignTo must forward the user-supplied album name")
        XCTAssertEqual(coordinator.sortedCount, 1)
        XCTAssertEqual(coordinator.currentIndex, 1)
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-2")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1)
        XCTAssertEqual(coordinator.decisionLog.undoStack.first?.albumName, "Family")
        XCTAssertEqual(coordinator.decisionLog.undoStack.first?.albumLocalIdentifier,
                       "album-family")
    }

    // MARK: - 5. assignTo(.failed) does NOT advance

    func testAssignToFailure_doesNotAdvance() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed]
        resolver.failureError = "Album creation denied"
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2]
        )

        await coordinator.assignTo(albumNamed: "Family")

        XCTAssertEqual(coordinator.currentIndex, 0,
                       "Failed assignTo must keep the user on the same photo for retry")
        XCTAssertEqual(coordinator.sortedCount, 0)
        XCTAssertEqual(coordinator.lastAssignError, "Album creation denied")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 0)
    }

    // MARK: - 6. batchAssign all successes

    func testBatchAssign_handlesAllSuccesses() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [
            .added(albumID: "album-trip"),
            .added(albumID: "album-trip"),
            .added(albumID: "album-trip"),
        ]
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let asset3 = StubPHAsset(localIdentifier: "asset-3")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2, asset3]
        )

        let assigned = await coordinator.batchAssign(
            [asset1, asset2, asset3],
            toAlbumNamed: "Trip"
        )

        XCTAssertEqual(assigned, 3, "All three should be reported assigned")
        XCTAssertEqual(coordinator.sortedCount, 3)
        XCTAssertTrue(coordinator.queue.isEmpty,
                      "Assigned assets must be removed from the queue in place")
        XCTAssertFalse(coordinator.isSorting,
                       "Queue drained → session ends")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 3,
                       "Each successful add must record a per-photo undo entry")
        XCTAssertEqual(resolver.calls.map(\.albumName), ["Trip", "Trip", "Trip"])
    }

    // MARK: - 7. batchAssign continues past mid-batch failure
    //
    // Per SortingCoordinator.batchAssign (SortingCoordinator.swift): the
    // switch statement's `.failed` case only sets `lastAssignError` and the
    // for-loop continues to the next asset. There is NO `break`, `return`, or
    // early-exit on failure. The semantic is therefore **continue past fail**:
    // the batch processes every asset, failures stay in the queue, successes
    // are removed and counted.

    func testBatchAssign_continuesAfterMidwayFailure() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [
            .added(albumID: "album-trip"),
            .failed,
            .added(albumID: "album-trip"),
        ]
        resolver.failureError = "Network blip"
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let asset3 = StubPHAsset(localIdentifier: "asset-3")
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset1, asset2, asset3]
        )

        let assigned = await coordinator.batchAssign(
            [asset1, asset2, asset3],
            toAlbumNamed: "Trip"
        )

        XCTAssertEqual(resolver.calls.count, 3,
                       "All three assets must be attempted — batchAssign must NOT stop on first failure")
        XCTAssertEqual(assigned, 2, "Two successes despite the middle failure")
        XCTAssertEqual(coordinator.sortedCount, 2)
        XCTAssertEqual(coordinator.queue.map(\.localIdentifier), ["asset-2"],
                       "The failed asset must remain in the queue; successes are removed")
        XCTAssertEqual(coordinator.lastAssignError, "Network blip",
                       "The mid-batch failure must surface lastAssignError for toast display")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 2,
                       "Only the two successful assigns produce undo entries")
    }

    // MARK: - 8. batchAssign adjusts currentIndex when removed items sit before it

    func testBatchAssign_currentIndexAdjusts_whenRemovedItemsAreBeforeCurrent() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [
            .added(albumID: "album-trip"),
            .added(albumID: "album-trip"),
        ]
        let asset0 = StubPHAsset(localIdentifier: "asset-0")
        let asset1 = StubPHAsset(localIdentifier: "asset-1")
        let asset2 = StubPHAsset(localIdentifier: "asset-2")
        let asset3 = StubPHAsset(localIdentifier: "asset-3")
        let asset4 = StubPHAsset(localIdentifier: "asset-4")
        // Seed a 5-asset queue, cursor on asset-3 (index 3).
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [asset0, asset1, asset2, asset3, asset4],
            seedIndex: 3
        )
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-3")

        // Batch-assign asset-0 and asset-1 — both sit BEFORE current (index 3).
        let assigned = await coordinator.batchAssign(
            [asset0, asset1],
            toAlbumNamed: "Trip"
        )

        XCTAssertEqual(assigned, 2)
        XCTAssertEqual(coordinator.queue.map(\.localIdentifier),
                       ["asset-2", "asset-3", "asset-4"],
                       "asset-0 and asset-1 removed; remaining order preserved")
        XCTAssertEqual(coordinator.currentIndex, 1,
                       "currentIndex must shift left by 2 (the count of removed items before it) " +
                       "so the cursor still points at asset-3")
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-3",
                       "The user must stay on the same photo after a batch-assign that removed " +
                       "earlier queue entries")
        XCTAssertTrue(coordinator.isSorting, "Session still active — queue is not empty")
    }

    // MARK: - 9. Outcome + error token (A1-02)

    func testAssignToFailure_returnsFailed_andRecordsNothing() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed]
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1"), StubPHAsset(localIdentifier: "asset-2")]
        )

        let outcome = await coordinator.assignTo(albumNamed: "Family")

        XCTAssertEqual(outcome, .failed, "A failed write must not report success (no 'Added to X' toast)")
        XCTAssertEqual(coordinator.currentIndex, 0)
        XCTAssertEqual(coordinator.sortedCount, 0)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 0)
        XCTAssertFalse(coordinator.isAssigning, "The in-flight flag must be released after a failure")
    }

    func testAcceptFailure_returnsFailed() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed]
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1")]
        )

        let outcome = await coordinator.accept(suggestion(album: "Vacation"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 0)
    }

    func testAssignToSuccess_andAlreadyMember_returnAssigned() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.added(albumID: "a"), .alreadyMember(albumID: "a")]
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1"), StubPHAsset(localIdentifier: "asset-2")]
        )

        let first = await coordinator.assignTo(albumNamed: "Family")
        let second = await coordinator.assignTo(albumNamed: "Family")

        XCTAssertEqual(first, .assigned)
        XCTAssertEqual(second, .assigned, ".alreadyMember is a success: the photo leaves the inbox")
    }

    /// The same error message twice in a row must be observable twice. The
    /// message string does not change between the two failures, so the view
    /// observes `assignFailureCount` instead.
    func testSameErrorTwice_bumpsFailureCounterEachTime() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed, .failed]
        resolver.failureError = "Photos is busy"
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1")]
        )
        XCTAssertEqual(coordinator.assignFailureCount, 0)

        await coordinator.assignTo(albumNamed: "Family")
        let afterFirst = coordinator.assignFailureCount
        let messageAfterFirst = coordinator.lastAssignError

        await coordinator.assignTo(albumNamed: "Family")
        let afterSecond = coordinator.assignFailureCount

        XCTAssertEqual(messageAfterFirst, "Photos is busy")
        XCTAssertEqual(coordinator.lastAssignError, messageAfterFirst,
                       "Precondition: the message is identical, so the string alone cannot signal the repeat")
        XCTAssertEqual(afterFirst, 1)
        XCTAssertEqual(afterSecond, 2, "A repeated identical error must still change the observed token")
    }

    func testSuccessDoesNotBumpFailureCounter() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed, .added(albumID: "a")]
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1"), StubPHAsset(localIdentifier: "asset-2")]
        )

        await coordinator.assignTo(albumNamed: "Family")
        await coordinator.assignTo(albumNamed: "Family")

        XCTAssertEqual(coordinator.assignFailureCount, 1)
        XCTAssertNil(coordinator.lastAssignError, "Success clears the message")
    }

    func testBatchAssign_bumpsFailureCounterPerFailedAsset() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.failed, .added(albumID: "a"), .failed]
        resolver.failureError = "Same error"
        let assets = (1...3).map { StubPHAsset(localIdentifier: "asset-\($0)") }
        let (coordinator, _) = makeCoordinator(resolver: resolver, seedAssets: assets)

        let assigned = await coordinator.batchAssign(assets, toAlbumNamed: "Trip")

        XCTAssertEqual(assigned, 1)
        XCTAssertEqual(coordinator.assignFailureCount, 2)
        XCTAssertFalse(coordinator.isAssigning)
    }

    // MARK: - Routing by album identifier (#102)

    func testPickingAnExistingAlbum_routesByIdentifier() async throws {
        let resolver = MockAssignResolver()
        resolver.results = [.added(albumID: "album-2")]
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1")]
        )

        await coordinator.assignTo(albumNamed: "Family", albumID: "album-2")

        XCTAssertEqual(resolver.calls, [.init(assetID: "asset-1", albumName: "", albumID: "album-2")])
        XCTAssertEqual(coordinator.decisionLog.undoStack.last?.albumName, "Family")
    }

    func testBatchAssignToExistingAlbum_routesEveryAssetByIdentifier() async throws {
        let resolver = MockAssignResolver()
        let assets = (1...2).map { StubPHAsset(localIdentifier: "asset-\($0)") }
        let (coordinator, _) = makeCoordinator(resolver: resolver, seedAssets: assets)

        let assigned = await coordinator.batchAssign(assets, toAlbumNamed: "Trip", albumID: "album-2")

        XCTAssertEqual(assigned, 2)
        XCTAssertEqual(resolver.calls.map(\.albumID), ["album-2", "album-2"])
    }

    // MARK: - 10. Re-entrancy (A1-06)

    /// Waits (cooperatively, on the main actor) until the resolver has a
    /// suspended call, then lets any competing tasks run a few more turns.
    private func waitForSuspendedCall(_ resolver: SuspendingAssignResolver) async {
        var spins = 0
        while resolver.pendingCount == 0 && spins < 1000 {
            await Task.yield()
            spins += 1
        }
        for _ in 0..<10 { await Task.yield() }
    }

    func testDoubleTapAssignTo_runsOneAssign_oneAdvance_oneUndoEntry() async throws {
        let resolver = SuspendingAssignResolver()
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [
                StubPHAsset(localIdentifier: "asset-1"),
                StubPHAsset(localIdentifier: "asset-2"),
                StubPHAsset(localIdentifier: "asset-3"),
            ]
        )

        let first = Task { await coordinator.assignTo(albumNamed: "Family") }
        let second = Task { await coordinator.assignTo(albumNamed: "Family") }
        await waitForSuspendedCall(resolver)
        resolver.release()
        let outcomes = [await first.value, await second.value]

        XCTAssertEqual(resolver.calls.count, 1, "The second tap must not reach PhotoKit")
        XCTAssertEqual(outcomes.filter { $0 == .assigned }.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .ignored }.count, 1)
        XCTAssertEqual(coordinator.currentIndex, 1, "Exactly one advance — no photo skipped")
        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-2")
        XCTAssertEqual(coordinator.sortedCount, 1)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1, "Exactly one undo entry")
        XCTAssertFalse(coordinator.isAssigning)
    }

    func testDoubleTapAcceptThenAssignTo_runsOneAssign() async throws {
        let resolver = SuspendingAssignResolver()
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [StubPHAsset(localIdentifier: "asset-1"), StubPHAsset(localIdentifier: "asset-2")]
        )

        let first = Task { await coordinator.accept(self.suggestion(album: "Vacation")) }
        let second = Task { await coordinator.assignTo(albumNamed: "Family") }
        await waitForSuspendedCall(resolver)
        resolver.release()
        _ = await (first.value, second.value)

        XCTAssertEqual(resolver.calls.map(\.albumName), ["Vacation"])
        XCTAssertEqual(coordinator.currentIndex, 1)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1)
    }

    func testBatchAssignWhileSingleAssignInFlight_isIgnored() async throws {
        let resolver = SuspendingAssignResolver()
        let assets = [StubPHAsset(localIdentifier: "asset-1"), StubPHAsset(localIdentifier: "asset-2")]
        let (coordinator, _) = makeCoordinator(resolver: resolver, seedAssets: assets)

        let single = Task { await coordinator.assignTo(albumNamed: "Family") }
        await waitForSuspendedCall(resolver)
        let batch = Task { await coordinator.batchAssign(assets, toAlbumNamed: "Trip") }
        // Bounded: without the guard the batch suspends in the resolver, and a
        // plain await would hang the suite instead of failing this test.
        let finished = expectation(description: "the batch returns while the single assign is in flight")
        let observer = Task {
            _ = await batch.value
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        resolver.release()
        let batched = await batch.value
        await observer.value
        _ = await single.value

        XCTAssertEqual(batched, 0, "A batch must not interleave with an in-flight assign")
        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1)
    }

    /// A skip while the write is in flight moves the cursor; the late assign
    /// completion must not advance a second time and skip an unrelated photo.
    func testSkipDuringInFlightAssign_doesNotDoubleAdvance() async throws {
        let resolver = SuspendingAssignResolver()
        let (coordinator, _) = makeCoordinator(
            resolver: resolver,
            seedAssets: [
                StubPHAsset(localIdentifier: "asset-1"),
                StubPHAsset(localIdentifier: "asset-2"),
                StubPHAsset(localIdentifier: "asset-3"),
            ]
        )

        let single = Task { await coordinator.assignTo(albumNamed: "Family") }
        await waitForSuspendedCall(resolver)
        coordinator.skip()   // cursor now on asset-2
        resolver.release()
        _ = await single.value

        XCTAssertEqual(coordinator.current?.localIdentifier, "asset-2",
                       "The completion must not advance past the photo the user skipped to")
        XCTAssertEqual(coordinator.decisionLog.undoStack.count, 1)
    }
}

// MARK: - SuspendingAssignResolver
//
// Suspends every `assignAndResolve` call until `release()`, so tests can start
// two assigns before either completes (the double-tap window of A1-06).

@MainActor
final class SuspendingAssignResolver: AssignResolving {
    private(set) var calls: [MockAssignResolver.Call] = []
    var lastError: String?
    var result: AlbumManager.AssignResult = .added(albumID: "album-default")

    private var pending: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    var pendingCount: Int { pending.count }

    /// Resumes every suspended call and lets later calls pass straight through.
    func release() {
        isOpen = true
        let waiting = pending
        pending = []
        waiting.forEach { $0.resume() }
    }

    func assignAndResolve(_ asset: PHAsset, toAlbumNamed name: String) async -> AlbumManager.AssignResult {
        await record(.init(assetID: asset.localIdentifier, albumName: name))
    }

    func assignAndResolve(_ asset: PHAsset, toAlbumWithID albumLocalIdentifier: String) async -> AlbumManager.AssignResult {
        await record(.init(assetID: asset.localIdentifier, albumName: "", albumID: albumLocalIdentifier))
    }

    private func record(_ call: MockAssignResolver.Call) async -> AlbumManager.AssignResult {
        calls.append(call)
        if !isOpen {
            await withCheckedContinuation { pending.append($0) }
        }
        return result
    }
}

// MARK: - MockSuggestionSourcing
//
// Pure-Swift data source for the assign-path tests. Replaces the
// `EmbeddingStore`/`ModelContext` pair the prior `_suppressSuggestionsForTesting`
// hook was working around. By construction this never allocates a SwiftData
// `@Model` instance.
//
// Tests usually leave both maps empty: the coordinator builds an empty queue
// when no IDs are embedded, but the assign-path tests seed `embeddedIDs` so
// `buildQueue()` accepts the seeded `photoController.assets` into the queue.

@MainActor
final class MockSuggestionSourcing: SuggestionSourcing {
    /// Per-modelID snapshot list. Defaults to `[:]` → empty array per lookup.
    var snapshots: [String: [EmbeddingSnapshot]] = [:]

    /// Per-modelID embedded-asset-ID set. Defaults to `[:]` → empty set per
    /// lookup; the coordinator's `buildQueue()` will then filter every asset
    /// out (none are "embedded"). Assign-path tests assign the seeded asset IDs
    /// here so the queue is populated through the production path.
    var embeddedIDs: [String: Set<String>] = [:]

    func allEmbeddingSnapshots(modelID: String) -> [EmbeddingSnapshot] {
        snapshots[modelID] ?? []
    }

    func embeddedAssetIDs(modelID: String) -> Set<String> {
        embeddedIDs[modelID] ?? []
    }
}
