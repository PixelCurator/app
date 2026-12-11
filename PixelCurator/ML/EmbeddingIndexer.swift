@preconcurrency import Photos
import Foundation
import SwiftData
import CoreGraphics

/// Iterates over a list of `PHAsset`s, embeds each via `Embedder`, and
/// persists the result to `EmbeddingStore` — skipping assets that are
/// already indexed for the active `CLIPVariant`.
///
/// Progress is published as `indexed` / `total` so SwiftUI views can drive
/// a progress indicator without polling.
@MainActor
@Observable
final class EmbeddingIndexer {

    // MARK: - Published state

    /// Number of assets successfully embedded in the current run.
    var indexed: Int = 0

    /// Number of assets scheduled for embedding in the current run
    /// (after skipping already-indexed ones).
    var total: Int = 0

    /// `true` while an indexing run is in flight.
    var isIndexing: Bool = false

    /// `true` after the user paused indexing. `index(assets:)` does nothing
    /// until `resume()`. Not persisted: the next launch indexes again.
    private(set) var isPaused: Bool = false

    // MARK: - Private state

    private var _cancelRequested = false

    /// Tracks the in-flight `index(assets:)` work so the orchestrator can await
    /// completion before swapping the underlying `ModelContext`.
    ///
    /// Without this handle, `cancelIndexing()` only requests a stop — the await
    /// on `embedder.embed(_:)` keeps running, and the final `context.save()` +
    /// `isIndexing = false` writes can race a freshly-built replacement indexer
    /// that shares the same `ModelContext`.
    private var currentTask: Task<Void, Never>?

    // MARK: - Dependencies

    private let context: ModelContext
    private let embedder: any ImageEmbedding
    private let modelStore: ModelStore
    private let variant: CLIPVariant
    private let cgImageProvider: CGImageProviding
    private let alreadyIndexedAssetIDs: @MainActor (String) -> Set<String>

    // MARK: - Init

    /// - Parameters:
    ///   - context: A `ModelContext` bound to a container that includes `PhotoEmbedding.self`.
    ///   - embedder: Pre-loaded image-embedding actor for the chosen variant.
    ///     Production callers pass an `Embedder`; tests can substitute any
    ///     `ImageEmbedding`-conforming actor.
    ///   - modelStore: `ModelStore` instance (unused at runtime in Slice B, reserved for future variant switching).
    ///   - variant: The `CLIPVariant` whose `modelID` tags every stored embedding.
    ///   - cgImageProvider: Pixel-delivery seam. Defaults to the production
    ///     PhotoKit-backed implementation; tests inject a stub that returns a
    ///     synthetic image so the run-loop's skip-on-nil branch is bypassed.
    ///   - alreadyIndexedAssetIDs: Lookup that returns the asset IDs already
    ///     embedded for a given `modelID`. Defaults to a `FetchDescriptor`
    ///     read via `EmbeddingStore`. Some tests override this with a fixed
    ///     answer purely to keep pending-set assertions deterministic. The
    ///     default fetch does not trap: the earlier "in-memory fetch traps on
    ///     iOS 26" report was a test fixture dropping its `ModelContainer`
    ///     (#91).
    init(
        context: ModelContext,
        embedder: any ImageEmbedding,
        modelStore: ModelStore,
        variant: CLIPVariant = .bundledDefault,
        cgImageProvider: CGImageProviding = PhotoKitCGImageProvider(),
        alreadyIndexedAssetIDs: (@MainActor (String) -> Set<String>)? = nil
    ) {
        self.context = context
        self.embedder = embedder
        self.modelStore = modelStore
        self.variant = variant
        self.cgImageProvider = cgImageProvider
        // Default reads through `EmbeddingStore` so production behaviour is
        // unchanged. The closure captures `context` so the store is created
        // lazily at run-time, matching the previous in-`runIndex` allocation.
        if let alreadyIndexedAssetIDs {
            self.alreadyIndexedAssetIDs = alreadyIndexedAssetIDs
        } else {
            let capturedContext = context
            self.alreadyIndexedAssetIDs = { modelID in
                EmbeddingStore(context: capturedContext).embeddedAssetIDs(modelID: modelID)
            }
        }
    }

    // MARK: - Indexing

    /// Embeds all `assets` that do not yet have a stored embedding for `variant`.
    ///
    /// Sets `isIndexing = true` for the duration and resets it on completion
    /// or cancellation. Batch-saves every 20 embeddings to bound memory usage.
    ///
    /// The work is wrapped in a stored `Task` so the orchestrator can call
    /// `cancelIndexing()` followed by `waitForCompletion()` (or the combined
    /// `cancelAndWait()`) before constructing a replacement indexer over the
    /// same `ModelContext`.
    func index(assets: [PHAsset]) async {
        // Defensive re-entry guard. PR #26 fixed cross-instance races via
        // `cancelAndWait()`, but the *same* indexer can still be re-entered
        // when `PhotoGridView.task(id: library.assets.count)` refires during
        // a pending variant switch (see also `\.isSwitchingVariant` in
        // `PixelCuratorApp`). If a prior run is still in flight, await it
        // instead of starting a second one in parallel — `currentTask` is
        // serializable but two concurrent runs would race the `indexed` /
        // `total` counters.
        //
        // F-07: previously this returned after awaiting the in-flight task,
        // which silently dropped any newly-added assets in `assets` that
        // weren't part of the original `pending` set. If the user added
        // photos to Photos.app while indexing was already running, those new
        // photos waited for the next library-change tick to be embedded.
        // Now: after the in-flight run completes, recurse with the current
        // `assets` so the skip-set logic in `runIndex` picks up exactly the
        // delta and re-embeds nothing. The skip-set fetch is cheap
        // (`embeddedAssetIDs` already returns O(rows-in-variant)).
        guard !isPaused else { return }
        if let inFlight = currentTask, !inFlight.isCancelled, isIndexing {
            await inFlight.value
            await index(assets: assets)
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runIndex(assets: assets)
        }
        currentTask = task
        await task.value
    }

    /// Signals the in-flight `index(assets:)` call to stop after the current asset.
    ///
    /// This only requests a stop — it does NOT block until the loop exits. Use
    /// `cancelAndWait()` (or pair this with `waitForCompletion()`) when the
    /// caller is about to reuse or replace the shared `ModelContext`, otherwise
    /// the prior indexer's trailing `context.save()` and `isIndexing = false`
    /// writes will race the replacement.
    func cancelIndexing() {
        _cancelRequested = true
    }

    /// Stops after the current asset and keeps later `index(assets:)` calls
    /// from restarting. Embeddings stored so far are kept.
    func pause() {
        isPaused = true
        cancelIndexing()
    }

    /// Lifts the pause. The caller starts the run with `index(assets:)`, which
    /// skips what is already indexed.
    func resume() {
        isPaused = false
    }

    /// Awaits the in-flight `index(assets:)` task, if any. Returns immediately
    /// if no indexing is in progress.
    func waitForCompletion() async {
        await currentTask?.value
    }

    /// Convenience: requests cancellation and awaits the in-flight task. Safe to
    /// call when no indexing is in progress.
    func cancelAndWait() async {
        _cancelRequested = true
        await currentTask?.value
    }

    // MARK: - Indexing body

    private func runIndex(assets: [PHAsset]) async {
        isIndexing = true
        _cancelRequested = false

        // Route the "already indexed" lookup through the injected closure so
        // tests can substitute a deterministic answer for timing-sensitive
        // assertions. The production default reads via
        // `EmbeddingStore(context:).embeddedAssetIDs(modelID:)`. It was once
        // believed to trap on OS 26 / macOS; that was a fixture bug (#91).
        let alreadyIndexed = alreadyIndexedAssetIDs(variant.modelID)
        let store = EmbeddingStore(context: context)

        // F-22: load the persisted unindexable set for this variant. The
        // skip predicate is "either embedded already" OR "previously failed
        // and the PHAsset's modificationDate has not advanced past the
        // recorded one". A `nil` recorded `modificationDate` requires the
        // asset to now have a non-nil date to re-trigger.
        let unindexable = store.unindexableRecords(modelID: variant.modelID)
        let pending = assets.filter { asset in
            if alreadyIndexed.contains(asset.localIdentifier) {
                return false
            }
            if let record = unindexable[asset.localIdentifier] {
                return Self.shouldRetryUnindexable(
                    record: record,
                    currentModificationDate: asset.modificationDate
                )
            }
            return true
        }

        total = pending.count
        indexed = 0

        for asset in pending {
            // Respect both explicit cancellation and Swift structured-concurrency cancellation.
            if _cancelRequested || isPaused || Task.isCancelled { break }

            guard let cgImage = await cgImageProvider.cgImage(for: asset) else {
                // F-22: record the failure so the next run's `pending` filter
                // skips this asset until its modificationDate advances. We
                // also avoid the print noise that previously fired on every
                // library-change tick for the same dead assets.
                store.markUnindexable(
                    assetID: asset.localIdentifier,
                    modelID: variant.modelID,
                    modificationDate: asset.modificationDate,
                    replacing: unindexable[asset.localIdentifier]
                )
                continue
            }

            do {
                let vector = try await embedder.embed(cgImage)
                store.upsert(
                    assetID: asset.localIdentifier,
                    modelID: variant.modelID,
                    vector: vector,
                    assetModificationDate: asset.modificationDate,
                    // `pending` excludes every already-embedded asset, so no
                    // row exists yet: skip the per-asset lookup (#100).
                    knownAbsent: true
                )
                // Successful re-attempt clears the prior failure record.
                if let record = unindexable[asset.localIdentifier] {
                    store.clearUnindexable(record)
                }
                indexed += 1

                if indexed % 20 == 0 {
                    try? context.save()
                }
            } catch {
                print("EmbeddingIndexer: embed failed for \(asset.localIdentifier): \(error)")
            }
        }

        try? context.save()
        isIndexing = false
    }

    /// Retry predicate for the F-22 unindexable cache. Returns `true` when
    /// the asset's current `modificationDate` is strictly later than the
    /// recorded one, indicating user activity in Photos.app (re-upload,
    /// edit, finished iCloud download).
    ///
    /// Edge cases:
    /// - Recorded `nil`, current non-nil → retry (asset acquired metadata).
    /// - Recorded non-nil, current `nil` → no retry (regression suggests
    ///   the asset is being mid-mutated; wait for stability).
    /// - Both `nil` → no retry (nothing has changed).
    /// - Both non-nil, current ≤ recorded → no retry.
    static func shouldRetryUnindexable(
        record: UnindexableAsset,
        currentModificationDate: Date?
    ) -> Bool {
        switch (record.modificationDate, currentModificationDate) {
        case (nil, .some):
            return true
        case (.some(let recorded), .some(let current)):
            return current > recorded
        default:
            return false
        }
    }

}

// MARK: - CGImage delivery seam

/// Source of `CGImage`s for indexing.
///
/// Production uses `PhotoKitCGImageProvider`, which wraps `PHImageManager`.
/// Tests inject a stub that synthesises pixels so the indexer's run-loop runs
/// without touching the asset library.
protocol CGImageProviding: Sendable {
    func cgImage(for asset: PHAsset) async -> CGImage?
}

/// PhotoKit-backed `CGImageProviding`.
///
/// Fetches a `CGImage` for `asset` at 384×384 using a one-shot high-quality
/// request. Network access is disabled — inference runs on locally cached
/// copies only.
struct PhotoKitCGImageProvider: CGImageProviding {
    func cgImage(for asset: PHAsset) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false

            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 384, height: 384),
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
#if canImport(UIKit)
                continuation.resume(returning: image?.cgImage)
#else
                continuation.resume(returning: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
#endif
            }
        }
    }
}
