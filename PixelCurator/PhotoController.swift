@preconcurrency import Photos
import SwiftUI

/// Owns photo-library authorization and asset/thumbnail access via PhotoKit.
/// This is the iOS/macOS replacement for the Python `osxphotos` + derivative-path layer.
///
/// Also registers as a `PHPhotoLibraryChangeObserver` so external mutations
/// (Photos.app deletions, iCloud Shared Library sync, the user revoking
/// limited-access permissions) update the asset list and fire a debounced
/// `onLibraryDidChange` callback that the app uses to cascade-prune stale
/// derived data (embeddings, corrections, decision history).
///
/// The asset list is kept in step with the library incrementally: the
/// `PHFetchResult` behind `assets` is retained and every `PHChange` is folded
/// into it with `changeDetails(for:)`. A full refetch happens only on the
/// first load, when access changes, or when PhotoKit cannot describe a change
/// incrementally.
@MainActor
@Observable
final class PhotoController: NSObject, PHPhotoLibraryChangeObserver {

    enum AuthState: Equatable {
        case unknown, authorized, limited, denied, restricted
    }

    var authState: AuthState = .unknown
    var assets: [PHAsset] = []

    /// Local identifiers of assets that are NOT currently available on this
    /// device — i.e. iCloud-only. Populated in the background by probing
    /// assets with a tiny `requestImage(... isNetworkAccessAllowed = false)`
    /// and reading `PHImageResultIsInCloudKey` from the info dictionary:
    /// every asset after `loadAssets()`, and only the inserted / changed ones
    /// after a library change.
    ///
    /// This is the public, App-Review-safe detection path. The alternative —
    /// `value(forKey: "locallyAvailable")` KVC on `PHAssetResource` — is
    /// faster but reaches into private state and risks rejection.
    ///
    /// Read by `isCloudOnly(_:)` (O(1) lookup on render) and by the
    /// `hideICloudPhotos` filter in `visibleAssets`.
    var cloudOnlyAssetIDs: Set<String> = []

    /// `true` while assets are still waiting for their iCloud probe.
    /// Views can use this to show a subtle loading state instead of briefly
    /// rendering iCloud-only photos un-badged.
    var isProbingCloudStatus: Bool = false

    /// `true` if iCloud-only photos should be hidden from the visible grid.
    /// Mirrors the `@AppStorage("hideICloudPhotos")` value owned by views;
    /// `PixelCuratorApp` writes through to this property so the controller can
    /// produce a pre-filtered `visibleAssets` array. `@Observable` tracks reads
    /// of this property, so flipping it invalidates any view that read
    /// `visibleAssets`.
    var hideICloudPhotos: Bool = false

    /// Assets the photo grid should render — `assets` minus iCloud-only ones
    /// when `hideICloudPhotos` is `true`. Pure derived value; `@Observable`
    /// will re-evaluate dependent views when any of `assets`,
    /// `cloudOnlyAssetIDs`, or `hideICloudPhotos` changes.
    var visibleAssets: [PHAsset] {
        guard hideICloudPhotos else { return assets }
        return assets.filter { !cloudOnlyAssetIDs.contains($0.localIdentifier) }
    }

    /// O(1) lookup for whether a given asset is iCloud-only.
    /// Use this from the thumbnail cell's badge overlay — calling
    /// `assetResources(for:)` per render frame is too slow for large grids.
    func isCloudOnly(_ asset: PHAsset) -> Bool {
        cloudOnlyAssetIDs.contains(asset.localIdentifier)
    }

    /// Invoked on the main actor after a `PHPhotoLibrary` change has been
    /// applied to `assets`. The app wires this to a cascade prune over
    /// `EmbeddingStore`, `CorrectionStore`, and `DecisionLog` so stale derived
    /// data cannot outlive the underlying `PHAsset` / `PHAssetCollection`.
    ///
    /// Set this from `PixelCuratorApp` after the stores are constructed.
    /// Optional so unit tests and previews don't need to wire it.
    var onLibraryDidChange: (@MainActor () async -> Void)?

    /// Incremented once per debounced library change, after `assets` has been
    /// brought up to date. Views that hold their own PhotoKit snapshot (album
    /// detail) key a reload on it.
    private(set) var libraryChangeCount = 0

    private let imageManager = PHCachingImageManager()

    /// Debounce token for `photoLibraryDidChange(_:)`. Photos can deliver many
    /// change callbacks in a tight burst (e.g. iCloud Shared Library re-sync,
    /// album reorder); coalesce them into one update + prune.
    private var debounceTask: Task<Void, Never>?
    private static let debounceInterval: Duration = .milliseconds(200)

    /// The fetch result `assets` was built from, advanced to
    /// `fetchResultAfterChanges` on every `PHChange`. `nil` until the first
    /// `loadAssets()` and after access is revoked.
    @ObservationIgnored private var assetsFetchResult: PHFetchResult<PHAsset>?

    /// Changes already folded into `assetsFetchResult` but not yet applied to
    /// `assets`. Applied together at the trailing edge of the debounce so a
    /// burst of changes publishes `assets` once.
    @ObservationIgnored private var pendingAssetChanges: [AssetListChange] = []

    /// Assets still waiting for their iCloud probe, in probe order. Mutated
    /// only by `resetCloudProbe(to:)` / `updateCloudProbe(removing:adding:)`,
    /// which restart the probe, and by the running probe itself.
    @ObservationIgnored private var cloudProbeQueue: [PHAsset] = []

    /// Identifies the probe run that currently owns `cloudProbeQueue`. Bumped
    /// on every restart; a run that sees a different value stops without
    /// touching the queue.
    @ObservationIgnored private var cloudProbeGeneration = 0

    /// The running probe, if any. Internal so tests can await it.
    @ObservationIgnored private(set) var cloudProbeTask: Task<Void, Never>?

    /// Probe results are published in batches: one `cloudOnlyAssetIDs`
    /// mutation per asset would invalidate the grid once per asset.
    private static let cloudProbeBatchSize = 200

    /// Answers "is this asset iCloud-only?" for one asset.
    typealias CloudProbe = @MainActor (PHAsset) async -> Bool

    /// Replaces the PhotoKit probe. Tests only.
    private let cloudProbe: CloudProbe?

    // MARK: - Init / deinit

    /// - Parameter cloudProbe: test seam for the iCloud probe; `nil` (the
    ///   default) probes through PhotoKit.
    init(cloudProbe: CloudProbe? = nil) {
        self.cloudProbe = cloudProbe
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        // `unregisterChangeObserver` is safe to call from any thread.
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    // MARK: - Authorization

    func requestAccess() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        apply(status)
        if authState == .authorized || authState == .limited {
            loadAssets()
        }
    }

    func refreshAuthState() {
        apply(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    private func apply(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: authState = .authorized
        case .limited:    authState = .limited
        case .denied:     authState = .denied
        case .restricted: authState = .restricted
        default:          authState = .unknown
        }
    }

    // MARK: - Assets

    /// Loads image assets newest-first. `limit == 0` (the default) loads the
    /// entire library — required so that every existing-album photo is embedded
    /// and available as a labeled point for `AlbumSuggester`, and so the sorting
    /// inbox sees all unsorted photos rather than only the 500 most recent.
    ///
    /// This is the full fetch: it enumerates every asset on the main actor and
    /// queues every asset for an iCloud probe. Library changes do not come
    /// through here — see `receive(_:)`.
    func loadAssets(limit: Int = 0) {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if limit > 0 {
            options.fetchLimit = limit
        }
        let result = PHAsset.fetchAssets(with: .image, options: options)
        assetsFetchResult = result
        reloadAssets(from: result)
    }

    /// Rebuilds `assets` from `result` and queues every asset for an iCloud
    /// probe. Supersedes any change that was waiting to be applied.
    private func reloadAssets(from result: PHFetchResult<PHAsset>) {
        pendingAssetChanges.removeAll()
        var collected: [PHAsset] = []
        collected.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in collected.append(asset) }
        assets = collected
        resetCloudProbe(to: collected)
    }

    /// Forgets everything derived from the library. Used when access is
    /// revoked so views don't show ghost thumbnails for assets we can no
    /// longer fetch.
    private func clearAssets() {
        assetsFetchResult = nil
        pendingAssetChanges.removeAll()
        assets = []
        cloudOnlyAssetIDs = []
        resetCloudProbe(to: [])
    }

    // MARK: - Incremental changes

    /// Applies `changes`, in order, to `assets` and queues the inserted and
    /// changed assets for an iCloud probe.
    ///
    /// Returns `false` and leaves `assets` untouched when the changes cannot
    /// be applied incrementally — one of them is `.fullReload`, or its indexes
    /// do not fit the list. The caller then rebuilds from the fetch result.
    @discardableResult
    func applyAssetListChanges(_ changes: [AssetListChange]) -> Bool {
        guard !changes.isEmpty else { return true }
        var updated = assets
        var removedIDs: Set<String> = []
        var touched: [String: PHAsset] = [:]

        for change in changes {
            guard case let .incremental(removed, inserted, changed, countAfter) = change else {
                return false
            }
            if let last = removed.last {
                guard last < updated.count else { return false }
                for index in removed {
                    let id = updated[index].localIdentifier
                    removedIDs.insert(id)
                    touched[id] = nil
                }
                updated.remove(atOffsets: removed)
            }
            for (index, asset) in inserted {
                guard index <= updated.count else { return false }
                updated.insert(asset, at: index)
                removedIDs.remove(asset.localIdentifier)
                touched[asset.localIdentifier] = asset
            }
            for (index, asset) in changed {
                guard index < updated.count else { return false }
                updated[index] = asset
                touched[asset.localIdentifier] = asset
            }
            guard updated.count == countAfter else { return false }
        }

        assets = updated
        updateCloudProbe(removing: removedIDs, adding: Array(touched.values))
        return true
    }

    /// Brings `assets` up to date with `assetsFetchResult`: incrementally when
    /// possible, otherwise by re-enumerating the (already current) fetch result.
    private func flushPendingAssetChanges() {
        let pending = pendingAssetChanges
        pendingAssetChanges.removeAll()
        guard !applyAssetListChanges(pending), let result = assetsFetchResult else { return }
        reloadAssets(from: result)
    }

    // MARK: - iCloud-only detection

    // Detection issues a tiny, network-disabled thumbnail request per asset
    // and reads `PHImageResultIsInCloudKey` from the info dictionary.
    //
    // Why this approach over `PHAssetResource.value(forKey: "locallyAvailable")`:
    //   - Pure public API; no KVC into private state, no App Review risk.
    //   - The request never downloads — `isNetworkAccessAllowed = false`
    //     forces PhotoKit to return immediately with `info[…IsInCloudKey] = true`
    //     for assets not yet on disk.
    //   - Tradeoff: async, one PhotoKit round-trip per asset. That is why the
    //     work is a queue: a library change adds only the assets it touched,
    //     and whatever an interrupted run had not reached stays queued.

    /// Queues every asset in `assets` for a probe, replacing the backlog.
    /// Known results are kept until the fresh ones arrive, minus assets that
    /// no longer exist.
    private func resetCloudProbe(to assets: [PHAsset]) {
        cloudProbeQueue = assets
        if !cloudOnlyAssetIDs.isEmpty {
            let living = Set(assets.map(\.localIdentifier))
            let stillKnown = cloudOnlyAssetIDs.intersection(living)
            if stillKnown.count != cloudOnlyAssetIDs.count {
                cloudOnlyAssetIDs = stillKnown
            }
        }
        restartCloudProbe()
    }

    /// Drops `removedIDs` from the backlog and the known results, and queues
    /// `assets` (inserted or changed) at the front.
    private func updateCloudProbe(removing removedIDs: Set<String>, adding assets: [PHAsset]) {
        guard !removedIDs.isEmpty || !assets.isEmpty else { return }
        if !cloudProbeQueue.isEmpty {
            let superseded = removedIDs.union(assets.map(\.localIdentifier))
            cloudProbeQueue.removeAll { superseded.contains($0.localIdentifier) }
        }
        cloudProbeQueue.insert(contentsOf: assets, at: 0)
        if !cloudOnlyAssetIDs.isDisjoint(with: removedIDs) {
            cloudOnlyAssetIDs.subtract(removedIDs)
        }
        restartCloudProbe()
    }

    /// Cancels the running probe and starts one over the current backlog.
    private func restartCloudProbe() {
        cloudProbeTask?.cancel()
        cloudProbeGeneration += 1
        guard !cloudProbeQueue.isEmpty else {
            cloudProbeTask = nil
            if isProbingCloudStatus { isProbingCloudStatus = false }
            return
        }
        if !isProbingCloudStatus { isProbingCloudStatus = true }
        let generation = cloudProbeGeneration
        cloudProbeTask = Task { [weak self] in
            await self?.drainCloudProbeQueue(generation: generation)
        }
    }

    /// Probes the backlog batch by batch until it is empty or a newer run
    /// takes over. A batch leaves the queue only once its results are
    /// published, so an interrupted run loses at most one unpublished batch
    /// of probes, never the assets themselves.
    private func drainCloudProbeQueue(generation: Int) async {
        while generation == cloudProbeGeneration, !cloudProbeQueue.isEmpty {
            let batch = Array(cloudProbeQueue.prefix(Self.cloudProbeBatchSize))
            var inCloud: Set<String> = []
            var local: Set<String> = []
            for asset in batch {
                let isInCloud = await probeCloudStatus(asset)
                // Every queue mutation bumps the generation, so an unchanged
                // generation also means `batch` is still the queue's head.
                guard generation == cloudProbeGeneration else { return }
                if isInCloud {
                    inCloud.insert(asset.localIdentifier)
                } else {
                    local.insert(asset.localIdentifier)
                }
            }
            cloudProbeQueue.removeFirst(batch.count)
            let updated = cloudOnlyAssetIDs.union(inCloud).subtracting(local)
            if updated != cloudOnlyAssetIDs {
                cloudOnlyAssetIDs = updated
            }
        }
        guard generation == cloudProbeGeneration else { return }
        isProbingCloudStatus = false
    }

    private func probeCloudStatus(_ asset: PHAsset) async -> Bool {
        if let cloudProbe {
            return await cloudProbe(asset)
        }
        return await isAssetInCloud(asset)
    }

    /// One-shot probe for a single asset. Requests an 8×8 thumbnail with
    /// network access disabled — PhotoKit answers immediately with the info
    /// dictionary, setting `PHImageResultIsInCloudKey = true` if the image
    /// would have required a download.
    ///
    /// `.highQualityFormat` (not `.opportunistic`) is load-bearing — the
    /// opportunistic mode invokes the completion handler more than once,
    /// which would trap inside `withCheckedContinuation`'s resume-once rule.
    private func isAssetInCloud(_ asset: PHAsset) async -> Bool {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false
            imageManager.requestImage(
                for: asset,
                targetSize: CGSize(width: 8, height: 8),
                contentMode: .aspectFill,
                options: options
            ) { _, info in
                let isInCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                continuation.resume(returning: isInCloud)
            }
        }
    }

    // MARK: - Thumbnails

    /// Loads a single thumbnail. Uses .highQualityFormat so the completion
    /// handler fires exactly once (opportunistic mode fires multiple times,
    /// which is incompatible with a single continuation resume).
    func thumbnail(for asset: PHAsset, size: CGSize) async -> PlatformImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            imageManager.requestImage(
                for: asset,
                targetSize: size,
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    // MARK: - CGImage (for ML inference)

    /// Returns a CGImage for `asset` at the given `targetSize`, or `nil` on failure.
    ///
    /// Uses `.highQualityFormat` so the completion fires exactly once.
    /// Network access is disabled — inference works on locally available copies.
    func requestCGImage(for asset: PHAsset, targetSize: CGSize) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false
            imageManager.requestImage(
                for: asset,
                targetSize: targetSize,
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

    // MARK: - PHPhotoLibraryChangeObserver

    /// Apple delivers this on an unspecified background queue. The change is
    /// handed to the main queue, which preserves delivery order: each
    /// `PHChange` has to be folded into the fetch result the previous one
    /// produced.
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.receive(changeInstance)
            }
        }
    }

    /// Folds one change into `assetsFetchResult` right away and leaves the
    /// rest — applying it to `assets`, re-deriving `authState`, the cascade —
    /// to the debounced `handleLibraryChange()`.
    ///
    /// `changeDetails(for:)` returns `nil` when the change did not touch the
    /// asset fetch result, which is the case for the app's own album writes:
    /// those cost neither a refetch nor a probe.
    private func receive(_ change: PHChange) {
        if let fetchResult = assetsFetchResult,
           let details = change.changeDetails(for: fetchResult) {
            assetsFetchResult = details.fetchResultAfterChanges
            pendingAssetChanges.append(AssetListChange(details))
        }
        scheduleLibraryReload()
    }

    /// Coalesces a burst of `photoLibraryDidChange` notifications into one
    /// update at the trailing edge of `debounceInterval`. Cancels the
    /// in-flight debounce task each time so only the last call wins.
    private func scheduleLibraryReload() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.debounceInterval)
            guard !Task.isCancelled, let self else { return }
            await self.handleLibraryChange()
        }
    }

    /// The debounced response to a library change:
    ///   1. Re-derive `authState` — the user may have changed limited-library
    ///      selections or revoked access entirely.
    ///   2. Bring `assets` up to date: apply the pending incremental changes,
    ///      or refetch when there is no fetch result yet or the access level
    ///      changed (the visible set may be a different one).
    ///   3. Invoke `onLibraryDidChange` so the app can cascade-prune derived
    ///      data against the current asset / album sets.
    private func handleLibraryChange() async {
        let previousAuthState = authState
        refreshAuthState()
        guard authState == .authorized || authState == .limited else {
            clearAssets()
            libraryChangeCount += 1
            await onLibraryDidChange?()
            return
        }
        if assetsFetchResult == nil || authState != previousAuthState {
            loadAssets()
        } else {
            flushPendingAssetChanges()
        }
        libraryChangeCount += 1
        await onLibraryDidChange?()
    }
}

// MARK: - AssetListChange

/// One `PHFetchResultChangeDetails`, reduced to the plain values
/// `PhotoController.applyAssetListChanges(_:)` needs. Built as soon as the
/// change arrives, so only the inserted and changed assets are materialised.
enum AssetListChange {
    /// PhotoKit could not describe the change incrementally
    /// (`hasIncrementalChanges == false`), or it contains moves; the list has
    /// to be rebuilt from the fetch result.
    case fullReload

    /// - `removed`: indexes relative to the list before the change.
    /// - `inserted`: ascending; indexes relative to the list after the
    ///   removals, applied in order.
    /// - `changed`: indexes relative to the list after the change.
    /// - `countAfter`: size of the fetch result after the change, checked
    ///   against the list once the change is applied.
    case incremental(
        removed: IndexSet,
        inserted: [(index: Int, asset: PHAsset)],
        changed: [(index: Int, asset: PHAsset)],
        countAfter: Int
    )

    init(_ details: PHFetchResultChangeDetails<PHAsset>) {
        // Moves are relative to the list after removals and insertions; they
        // only occur when an asset's creation date is edited, so a rebuild is
        // simpler than replaying them.
        guard details.hasIncrementalChanges, !details.hasMoves else {
            self = .fullReload
            return
        }
        let after = details.fetchResultAfterChanges
        let inserted = details.insertedIndexes ?? IndexSet()
        let changed = details.changedIndexes ?? IndexSet()
        // `objects(at:)` raises on an out-of-range index.
        guard (inserted.last ?? -1) < after.count, (changed.last ?? -1) < after.count else {
            self = .fullReload
            return
        }
        // Without moves, "after removals and insertions" is the after state,
        // so both index sets address `fetchResultAfterChanges`.
        self = .incremental(
            removed: details.removedIndexes ?? IndexSet(),
            inserted: zip(inserted, after.objects(at: inserted)).map { (index: $0, asset: $1) },
            changed: zip(changed, after.objects(at: changed)).map { (index: $0, asset: $1) },
            countAfter: after.count
        )
    }
}
