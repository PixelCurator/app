import Foundation
import Photos
import SwiftData
import SwiftUI

// MARK: - SortingCoordinator

/// Manages a single inbox-review session: builds a queue of unsorted, embedded
/// photos, exposes the current photo + suggestions, and records accept/skip
/// decisions that advance through the queue.
///
/// **DESIGN DEFAULT — queue definition:** the queue contains photos that (a)
/// have an embedding for the active modelID AND (b) are not already a member of
/// any album. Flag for Yves: "unsorted + embedded" may be too narrow on first
/// run before the indexer completes. Consider a fallback that shows
/// non-embedded photos with a "needs indexing" placeholder.
///
/// **DESIGN DEFAULT — single-card flow:** one photo is shown at a time (not a
/// swipe stack or batch mode). This keeps decision overhead low but means long
/// queues require many taps. Flag for review.
@MainActor
@Observable
final class SortingCoordinator {

    // MARK: - Dependencies

    /// Data source for embedded photos and suggestion vectors. Production wires
    /// the live `EmbeddingStore` (which conforms via `SuggestionSourcing.swift`);
    /// tests inject a pure-Swift mock so the assign-path tests no longer touch
    /// SwiftData (backlog N-8 closes the prior `_suppressSuggestionsForTesting`
    /// workaround that masked the iOS 26 SIGTRAP in `EmbeddingStore` fetches).
    private var source: any SuggestionSourcing
    private var suggester: AlbumSuggester
    let albumManager: AlbumManager
    /// Testable seam for the accept / assignTo / batchAssign paths. Defaults to
    /// `albumManager` (which conforms to `AssignResolving`); tests inject a mock
    /// to drive `.added`, `.alreadyMember`, and `.failed` returns without
    /// touching PhotoKit. Kept separate from `albumManager` because the view
    /// layer (`SortingInboxView`) still reads `coordinator.albumManager.albums`,
    /// which is not part of any protocol surface.
    private let assignResolver: any AssignResolving
    private let photoController: PhotoController
    /// `modelID` is mutable because `updateVariant(...)` rebinds the coordinator
    /// to a new variant's data sources without throwing away `decisionLog`
    /// (Undo history must survive a variant switch).
    private(set) var modelID: String
    let decisionLog: DecisionLog
    private var correctionStore: CorrectionStore?

    // MARK: - State

    /// Ordered asset IDs eligible for sorting (unsorted + embedded).
    private(set) var queue: [PHAsset] = []

    /// Index into `queue` for the currently displayed photo.
    private(set) var currentIndex: Int = 0

    /// Whether a sorting session is active (queue built, not yet exhausted).
    private(set) var isSorting: Bool = false

    /// Suggestions for the current photo, ranked best-first.
    private(set) var currentSuggestions: [AlbumSuggestion] = []

    /// Number of photos actioned (accepted or assigned) in this session.
    private(set) var sortedCount: Int = 0

    /// Error from the most recent assign operation, or nil. Cleared on the next
    /// successful assign. Do NOT observe this alone to surface errors: a retry
    /// that fails with the same message leaves the value unchanged, so
    /// `onChange` never fires. Observe `assignFailureCount` instead.
    var lastAssignError: String?

    /// Monotonic counter bumped once for every failed assign (single or per
    /// failed asset in a batch). Views observe this as an error token so the
    /// same message twice in a row is still observable twice (A1-02).
    private(set) var assignFailureCount: Int = 0

    /// `true` while an assign (single or batch) is awaiting PhotoKit. Re-entrant
    /// `accept` / `assignTo` / `batchAssign` calls are ignored while set, so a
    /// double-tap cannot assign, advance and record undo twice (A1-06).
    private(set) var isAssigning: Bool = false

    /// Result of a single-photo assign (`accept` / `assignTo`). Callers toast
    /// success only for `.assigned`.
    enum AssignOutcome: Equatable {
        /// The photo is in the album (newly added or already a member).
        case assigned
        /// The write failed; the photo stays current. See `lastAssignError`.
        case failed
        /// Nothing happened: no current photo, or another assign is in flight.
        case ignored
    }

    // MARK: - Computed

    var current: PHAsset? {
        guard currentIndex < queue.count else { return nil }
        return queue[currentIndex]
    }

    var remainingCount: Int {
        max(0, queue.count - currentIndex)
    }

    var totalCount: Int { queue.count }

    var isExhausted: Bool { currentIndex >= queue.count }

    // MARK: - Init

    init(
        source: any SuggestionSourcing,
        suggester: AlbumSuggester,
        albumManager: AlbumManager,
        photoController: PhotoController,
        modelID: String = CLIPVariant.bundledDefault.modelID,
        decisionLog: DecisionLog? = nil,
        correctionStore: CorrectionStore? = nil,
        assignResolver: (any AssignResolving)? = nil
    ) {
        self.source = source
        self.suggester = suggester
        self.albumManager = albumManager
        // Default to the same AlbumManager instance — production wires both
        // from one object. Tests pass a mock to drive AssignResult returns.
        self.assignResolver = assignResolver ?? albumManager
        self.photoController = photoController
        self.modelID = modelID
        // If no DecisionLog is provided, create one backed by the shared albumManager.
        self.decisionLog = decisionLog ?? DecisionLog(operations: albumManager)
        self.correctionStore = correctionStore
    }

    // MARK: - Variant switch

    /// Rebinds the coordinator to a new variant's data sources without
    /// reallocating the coordinator itself.
    ///
    /// Preserves `decisionLog` (and therefore Undo history) across variant
    /// switches — reallocating a `SortingCoordinator` per switch would silently
    /// wipe the user's undo stack. The active session, if any, is also reset:
    /// the queue is rebuilt against the new variant's embedded set.
    ///
    /// Called by `PixelCuratorApp.bootIndexer(variant:)` after the prior
    /// indexer has been awaited to completion (see `EmbeddingIndexer.cancelAndWait`).
    func updateVariant(
        source newSource: any SuggestionSourcing,
        suggester newSuggester: AlbumSuggester,
        correctionStore newCorrectionStore: CorrectionStore?,
        modelID newModelID: String
    ) {
        self.source = newSource
        self.suggester = newSuggester
        self.correctionStore = newCorrectionStore
        self.modelID = newModelID
        // Clear the active session; the queue is variant-specific (embedded set
        // is keyed by modelID). The caller will rebuild before presenting.
        queue = []
        currentIndex = 0
        sortedCount = 0
        isSorting = false
        currentSuggestions = []
        lastAssignError = nil
    }

    // MARK: - Queue building

    /// Builds (or rebuilds) the review queue. Must be called before presenting
    /// `SortingInboxView`. Safe to call again mid-session to refresh.
    ///
    /// F-08: the queue source is `photoController.visibleAssets`, NOT
    /// `photoController.assets`. When the "Hide iCloud photos" toggle is on,
    /// iCloud-only assets are filtered out of the visible set — they have no
    /// local pixels available for inference today and would surface in the
    /// inbox as blank cards if they leaked through. When the toggle is off,
    /// `visibleAssets` returns the full `assets` array, so this code path is
    /// behaviour-compatible with the pre-F-08 default.
    func buildQueue() {
        // Compute the set of all album members across all known albums.
        let albumMembers: Set<String> = albumManager.albums.reduce(into: Set()) { result, album in
            result.formUnion(albumManager.memberAssetIDs(of: album.id))
        }

        let embeddedIDs = source.embeddedAssetIDs(modelID: modelID)
        let sourceAssets = photoController.visibleAssets

        let filteredIDs = SortingCoordinator.filterInbox(
            allAssetIDs: sourceAssets.map(\.localIdentifier),
            embedded: embeddedIDs,
            albumMembers: albumMembers
        )

        // Map filtered IDs back to PHAsset objects, preserving filtered order.
        let assetByID: [String: PHAsset] = Dictionary(
            uniqueKeysWithValues: sourceAssets.map { ($0.localIdentifier, $0) }
        )
        queue = filteredIDs.compactMap { assetByID[$0] }
        currentIndex = 0
        sortedCount = 0
        isSorting = !queue.isEmpty
        recomputeSuggestions()
    }

    // MARK: - Pure inbox filter (testable without PhotoKit)

    /// Returns the ordered subset of `allAssetIDs` that are both embedded and
    /// not already placed in an album. Order is preserved.
    ///
    /// This is a **pure function** — no PhotoKit or SwiftData I/O. Call it
    /// from unit tests by passing synthetic IDs.
    nonisolated static func filterInbox(
        allAssetIDs: [String],
        embedded: Set<String>,
        albumMembers: Set<String>
    ) -> [String] {
        allAssetIDs.filter { id in
            embedded.contains(id) && !albumMembers.contains(id)
        }
    }

    // MARK: - Actions

    /// Accepts a suggestion: assigns the current photo to the suggested album,
    /// then advances to the next photo.
    ///
    /// - Parameter suggestion: The top-ranked suggestion accepted by the user.
    ///   `isSuggestionAccept` is `true` here, which M3-D can use to distinguish
    ///   corrections (user picks a *non-top* album) from confirmations.
    /// - Returns: the outcome; show a success toast only for `.assigned`.
    @discardableResult
    func accept(_ suggestion: AlbumSuggestion) async -> AssignOutcome {
        await performAssign(albumNamed: suggestion.albumTitle, albumID: nil)
    }

    /// Assigns the current photo to an explicitly chosen album name (the
    /// "pick other" path), then advances.
    ///
    /// - Note for M3-D: this path is invoked when the user overrides suggestions
    ///   or picks from the full album list. Comparing `name` against
    ///   `currentSuggestions.first?.albumTitle` before `advance()` would let
    ///   M3-D distinguish a correction from a confirmation.
    /// - Parameter albumID: pass it whenever the album already exists, so that
    ///   two albums with the same title cannot be confused. `nil` finds the
    ///   album by title and creates it if missing.
    /// - Returns: the outcome; show a success toast only for `.assigned`.
    @discardableResult
    func assignTo(albumNamed name: String, albumID: String? = nil) async -> AssignOutcome {
        await performAssign(albumNamed: name, albumID: albumID)
    }

    /// Skips the current photo without assigning it to any album.
    func skip() {
        advance()
    }

    // MARK: - Batch assign

    /// Assigns several queued photos to one album in a single action.
    ///
    /// Each successful assignment is recorded in the decision log (so Undo works
    /// per photo) and as a correction (the user explicitly chose the album — a
    /// label for future suggestions). Assigned photos are removed from the queue
    /// in place, preserving the session's `sortedCount` and the current position
    /// (unlike a full `buildQueue()`, which resets the counters).
    ///
    /// - Returns: the number of photos successfully assigned.
    @discardableResult
    func batchAssign(_ assets: [PHAsset], toAlbumNamed name: String, albumID targetID: String? = nil) async -> Int {
        // Share the single-assign re-entrancy guard so a batch cannot interleave
        // with an in-flight accept/assignTo on the same photo (and vice versa).
        guard !isAssigning else { return 0 }
        isAssigning = true
        defer { isAssigning = false }
        var assignedIDs = Set<String>()
        for asset in assets {
            let result = await resolveAssign(asset, albumName: name, albumID: targetID)
            switch result {
            case .added(let albumID):
                assignedIDs.insert(asset.localIdentifier)
                decisionLog.record(asset: asset, albumName: name, albumLocalIdentifier: albumID)
                correctionStore?.record(assetID: asset.localIdentifier, albumName: name, modelID: modelID)
            case .alreadyMember:
                // Asset is already a member — count it as removed-from-queue
                // (so it leaves the inbox) but do NOT record a phantom undo
                // entry (S-1). Skip correction recording too: the user did not
                // re-make a choice the suggester needs to learn from.
                assignedIDs.insert(asset.localIdentifier)
            case .failed:
                // Continue past failure: keep processing the rest of the batch
                // so a single broken asset doesn't strand the others. Failed
                // assets stay in the queue; the surfaced error gives the user
                // a chance to retry them individually.
                lastAssignError = assignResolver.lastError
                assignFailureCount += 1
            }
        }
        guard !assignedIDs.isEmpty else { return 0 }

        // Remove the assigned photos from the queue in place. Adjust the current
        // index by however many removed photos sat before it so the user stays
        // on (or near) the same spot.
        let removedBeforeCurrent = queue[..<min(currentIndex, queue.count)]
            .filter { assignedIDs.contains($0.localIdentifier) }
            .count
        queue.removeAll { assignedIDs.contains($0.localIdentifier) }
        currentIndex = max(0, currentIndex - removedBeforeCurrent)
        if currentIndex >= queue.count { isSorting = false }
        sortedCount += assignedIDs.count
        recomputeSuggestions()
        return assignedIDs.count
    }

    // MARK: - Cheap count for discoverability

    /// Cheap count of photos eligible for sorting (embedded AND not in any
    /// album), without building the full queue. Drives the grid's "N to sort"
    /// affordance. Safe to call on the main actor whenever the library or index
    /// changes.
    ///
    /// F-08: reads `photoController.visibleAssets` so the count agrees with
    /// `buildQueue()` — flipping the "Hide iCloud photos" toggle must change
    /// the affordance in lockstep with what the queue will actually contain.
    func unsortedCount() -> Int {
        let albumMembers = albumManager.albums.reduce(into: Set<String>()) { set, album in
            set.formUnion(albumManager.memberAssetIDs(of: album.id))
        }
        let embedded = source.embeddedAssetIDs(modelID: modelID)
        return SortingCoordinator.filterInbox(
            allAssetIDs: photoController.visibleAssets.map(\.localIdentifier),
            embedded: embedded,
            albumMembers: albumMembers
        ).count
    }

    // MARK: - Grid tap-to-sort

    /// Album suggestions for an arbitrary asset (the grid's tap-to-sort flow),
    /// independent of the inbox queue. Returns [] if the asset has no stored
    /// embedding yet (e.g. indexing still running).
    func suggestions(for asset: PHAsset) -> [AlbumSuggestion] {
        suggester.suggestions(
            for: asset.localIdentifier,
            modelID: modelID,
            store: source,
            albumManager: albumManager,
            corrections: correctionStore
        )
    }

    // MARK: - Private

    /// Shared body of `accept` / `assignTo`.
    ///
    /// The asset, its top suggestion and the re-entrancy flag are all captured
    /// BEFORE the first `await`: the coordinator is `@MainActor` but suspends
    /// across the PhotoKit write, so a second tap would otherwise re-read
    /// `current`, assign the same photo again, advance twice (skipping a photo)
    /// and record a second undo entry (A1-06).
    private func performAssign(albumNamed name: String, albumID targetID: String?) async -> AssignOutcome {
        guard !isAssigning, let asset = current else { return .ignored }
        isAssigning = true
        defer { isAssigning = false }
        let assetID = asset.localIdentifier
        let topSuggestion = currentSuggestions.first?.albumTitle

        let result = await resolveAssign(asset, albumName: name, albumID: targetID)
        switch result {
        case .added(let albumID):
            sortedCount += 1
            lastAssignError = nil
            decisionLog.record(asset: asset, albumName: name, albumLocalIdentifier: albumID)
            recordCorrectionIfNeeded(assetID: assetID, albumName: name, topSuggestion: topSuggestion)
            advanceIfStillCurrent(assetID)
            return .assigned
        case .alreadyMember:
            // The asset is already in the target album — treat as success but
            // do NOT record a phantom decision (S-1: assign idempotency).
            sortedCount += 1
            lastAssignError = nil
            recordCorrectionIfNeeded(assetID: assetID, albumName: name, topSuggestion: topSuggestion)
            advanceIfStillCurrent(assetID)
            return .assigned
        case .failed:
            // Stay on the current photo so a failed assign can be retried
            // instead of silently skipping the photo out of the session.
            lastAssignError = assignResolver.lastError
            assignFailureCount += 1
            return .failed
        }
    }

    private func resolveAssign(_ asset: PHAsset, albumName: String, albumID: String?) async -> AlbumManager.AssignResult {
        if let albumID {
            return await assignResolver.assignAndResolve(asset, toAlbumWithID: albumID)
        }
        return await assignResolver.assignAndResolve(asset, toAlbumNamed: albumName)
    }

    /// Advances only if the cursor is still on the photo that was assigned. If
    /// the user skipped (or the queue was rebuilt) while the write was in
    /// flight, advancing again would skip an unrelated photo.
    private func advanceIfStillCurrent(_ assetID: String) {
        guard current?.localIdentifier == assetID else { return }
        advance()
    }

    /// Records a correction when the chosen album differs from the top suggestion
    /// (or there was no suggestion). Corrections feed back into future rankings
    /// via `AlbumSuggester`. `topSuggestion` is captured before the assign
    /// suspends, since `currentSuggestions` may change while it is in flight.
    private func recordCorrectionIfNeeded(assetID: String, albumName: String, topSuggestion: String?) {
        guard let correctionStore else { return }
        if albumName != topSuggestion {
            correctionStore.record(assetID: assetID, albumName: albumName, modelID: modelID)
        }
    }

    private func advance() {
        currentIndex += 1
        if currentIndex >= queue.count {
            isSorting = false
        }
        recomputeSuggestions()
    }

    private func recomputeSuggestions() {
        guard let asset = current else {
            currentSuggestions = []
            return
        }
        currentSuggestions = suggester.suggestions(
            for: asset.localIdentifier,
            modelID: modelID,
            store: source,
            albumManager: albumManager,
            corrections: correctionStore
        )
    }
}

// MARK: - Environment key

private struct SortingCoordinatorKey: EnvironmentKey {
    static let defaultValue: SortingCoordinator? = nil
}

extension EnvironmentValues {
    var sortingCoordinator: SortingCoordinator? {
        get { self[SortingCoordinatorKey.self] }
        set { self[SortingCoordinatorKey.self] = newValue }
    }
}
