@preconcurrency import Photos
import os
@testable import PixelCurator

// MARK: - FakePHPhotoLibraryAdapter

/// Test fake that lets `AlbumManagerTests` inject deterministic Sad-Path
/// behaviour into the only async-throwing surface of the PhotoKit seam,
/// `performChanges`.
///
/// Why the fake is a class (not a struct) even though the protocol refines
/// `Sendable`: tests need to mutate `performChangesCallCount` and read it back
/// from the test body, and they need to swap `performChangesResult` between
/// records. The class is marked `@unchecked Sendable` because access is gated
/// by the test runner on a single actor (typically `@MainActor`) — there is
/// no cross-actor concurrent mutation in practice.
///
/// The fetch methods produce empty `PHFetchResult`s by calling the real
/// `PHAssetCollection.fetchAssetCollections(withLocalIdentifiers:options:)`
/// with a guaranteed-nonexistent identifier. `PHFetchResult` has no public
/// initialiser, so this is the only legal way to fabricate an empty result.
/// Because of that constraint, every fake fetch returns "no albums found" —
/// tests that exercise `findOrCreateAlbum`'s create-path benefit, since the
/// existence check always misses and the code falls through to the
/// `performChanges` creation request, which the fake controls.
///
/// The album *list* is the exception: the fake also conforms to
/// `AlbumListFetching`, the seam above the fetch results, so tests can script
/// what `AlbumManager.loadAlbums()` sees — pass the fake as `albumList:` too.
final class FakePHPhotoLibraryAdapter: PHPhotoLibraryAdapter, AlbumListFetching, @unchecked Sendable {

    // MARK: - performChanges scripting

    /// What the next `performChanges(_:)` call should do. Default: succeed
    /// (execute the closure and return).
    var performChangesResult: Result<Void, Error> = .success(())

    /// Number of `performChanges(_:)` invocations seen, lifetime of the fake.
    /// Used by the concurrent-create test to assert the dedup behaviour:
    /// two concurrent `assignAndResolve` calls to the same fresh album name
    /// should issue exactly one creation `performChanges`, not two.
    private(set) var performChangesCallCount = 0

    /// Optional artificial delay (seconds) before `performChanges` returns —
    /// used by the concurrent test to widen the race window so two callers
    /// reliably overlap inside `findOrCreateAlbum`.
    var performChangesDelay: TimeInterval = 0

    /// Whether to invoke the change block on success. Defaults to `false`
    /// because `PHAssetCollectionChangeRequest.creationRequestForAssetCollection`
    /// crashes when called outside a real PhotoKit `performChanges` context —
    /// the closure's side effects are not testable without a real photo
    /// library anyway. Tests that need to observe the closure being entered
    /// (none currently) can flip this to `true`.
    var invokesChangeBlock: Bool = false

    // MARK: - Fetch scripting (F-04)

    /// Captures the `PHFetchOptions` from the most recent title-predicate
    /// `fetchAssetCollections(with:subtype:options:)` call. F-04 tests assert
    /// on the sort descriptor / predicate combination passed to the seam to
    /// pin the deterministic-disambiguation contract.
    private(set) var lastTitlePredicateOptions: PHFetchOptions?

    /// Subtype of every `fetchAssetCollections(with:subtype:options:)` call.
    private(set) var requestedSubtypes: [PHAssetCollectionSubtype] = []

    // MARK: - Album list scripting (#103)

    /// `fetchAlbumList()` runs off the main actor while the test body drives
    /// the fake from the main actor, so this state sits behind a lock.
    private struct AlbumListState: Sendable {
        var results: [[AlbumManager.Album]] = []
        var held: Set<Int> = []
        var released: Set<Int> = []
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var fetchCount = 0
    }

    private let albumListState = OSAllocatedUnfairLock(initialState: AlbumListState())

    /// Scripts `fetchAlbumList()`: call `n` (0-based) returns `results[n]`,
    /// and the last entry repeats. Calls listed in `holding` suspend until
    /// `releaseAlbumListFetch(_:)` — that is how a test keeps an older reload
    /// in flight while a newer one completes.
    func scriptAlbumLists(_ results: [[AlbumManager.Album]], holding: Set<Int> = []) {
        albumListState.withLock { state in
            state.results = results
            state.held = holding
        }
    }

    /// Number of `fetchAlbumList()` calls that have started.
    var albumListFetchCount: Int {
        albumListState.withLock { $0.fetchCount }
    }

    /// Lets held call `index` return.
    func releaseAlbumListFetch(_ index: Int) {
        let waiter = albumListState.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released.insert(index)
            return state.waiters.removeValue(forKey: index)
        }
        waiter?.resume()
    }

    /// Suspends until `count` `fetchAlbumList()` calls have started. Returns
    /// `false` if that does not happen within about two seconds.
    func waitForAlbumListFetches(_ count: Int) async -> Bool {
        for _ in 0..<2_000 {
            if albumListFetchCount >= count { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return albumListFetchCount >= count
    }

    // MARK: - AlbumListFetching

    func fetchAlbumList() async -> [AlbumManager.Album] {
        let (index, result, isHeld) = albumListState.withLock { state -> (Int, [AlbumManager.Album], Bool) in
            let index = state.fetchCount
            state.fetchCount += 1
            let result = state.results.isEmpty
                ? []
                : state.results[min(index, state.results.count - 1)]
            return (index, result, state.held.contains(index))
        }
        if isHeld {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyReleased = albumListState.withLock { state -> Bool in
                    if state.released.contains(index) { return true }
                    state.waiters[index] = continuation
                    return false
                }
                if alreadyReleased { continuation.resume() }
            }
        }
        return result
    }

    // MARK: - PHPhotoLibraryAdapter

    func performChanges(_ changeBlock: @escaping () -> Void) async throws {
        performChangesCallCount += 1
        if performChangesDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(performChangesDelay * 1_000_000_000))
        }
        switch performChangesResult {
        case .success:
            if invokesChangeBlock {
                changeBlock()
            }
        case .failure(let error):
            throw error
        }
    }

    func fetchAssetCollections(
        with type: PHAssetCollectionType,
        subtype: PHAssetCollectionSubtype,
        options: PHFetchOptions?
    ) -> PHFetchResult<PHAssetCollection> {
        // Capture options whenever the call carries a predicate — that is the
        // "find album by title" code path that F-04 inspects. The top-level
        // album-list refresh issues this method with `options == nil` and
        // must not clobber the F-04 capture.
        requestedSubtypes.append(subtype)
        if options?.predicate != nil {
            lastTitlePredicateOptions = options
        }
        return Self.emptyAssetCollections()
    }

    func fetchAssetCollections(
        withLocalIdentifiers identifiers: [String],
        options: PHFetchOptions?
    ) -> PHFetchResult<PHAssetCollection> {
        Self.emptyAssetCollections()
    }

    func fetchAssets(
        in collection: PHAssetCollection,
        options: PHFetchOptions?
    ) -> PHFetchResult<PHAsset> {
        // Always empty: the F-03 guard treats an empty membership result as
        // "asset is not in this album", which is exactly the no-op-remove
        // scenario the tests pin.
        Self.emptyAssets()
    }

    // MARK: - Empty PHFetchResult fabrication

    /// `PHFetchResult` is opaque (no public init), so the only way to
    /// produce an empty one is to fetch by an identifier no album can have.
    private static func emptyAssetCollections() -> PHFetchResult<PHAssetCollection> {
        PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: ["__pixelcurator_test_nonexistent_album_id__"],
            options: nil
        )
    }

    private static func emptyAssets() -> PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(
            withLocalIdentifiers: ["__pixelcurator_test_nonexistent_asset_id__"],
            options: nil
        )
    }
}
