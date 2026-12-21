import XCTest
@preconcurrency import Photos
@testable import PixelCurator

// MARK: - PhotoControllerLibraryChangeTests (#103, A3-02)
//
// A library change must not cost a full refetch plus a probe of every asset.
// `PhotoController` folds each `PHChange` into its fetch result and hands the
// outcome to `applyAssetListChanges(_:)` as plain `AssetListChange` values;
// these tests drive that method directly, since neither `PHChange` nor a
// populated `PHFetchResult` can be fabricated.
//
// What is pinned:
//   • an incremental change edits `assets` in place and probes only the
//     assets it inserted or changed;
//   • a change that cannot be applied incrementally is reported back (the
//     controller then rebuilds from the fetch result) and leaves `assets`
//     untouched;
//   • a change arriving while a probe is running supersedes that run without
//     losing the assets it had not reached.
//
// The iCloud probe is injected: the PhotoKit probe needs real assets.

@MainActor
final class PhotoControllerLibraryChangeTests: XCTestCase {

    // MARK: - Incremental apply

    func testIncrementalChange_updatesAssetsAndProbesOnlyWhatChanged() async {
        let probe = ProbeRecorder(cloudIDs: ["inserted", "b"])
        let library = PhotoController(cloudProbe: probe.probe)
        library.assets = ids("a", "b", "c", "d")
        library.cloudOnlyAssetIDs = ["c", "d"]

        // Before: a b c d. Remove c (index 2), insert a new asset at the top,
        // and report b as changed at its index in the resulting list.
        let applied = library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(integer: 2),
                inserted: [(index: 0, asset: StubPHAsset(localIdentifier: "inserted"))],
                changed: [(index: 2, asset: StubPHAsset(localIdentifier: "b"))],
                countAfter: 4
            )
        ])
        await library.cloudProbeTask?.value

        XCTAssertTrue(applied, "An incremental change must not ask for a full reload")
        XCTAssertEqual(library.assets.map(\.localIdentifier), ["inserted", "a", "b", "d"])
        XCTAssertEqual(Set(probe.probed), ["inserted", "b"],
                       "Only the inserted and changed assets are probed, not the whole library")
        XCTAssertEqual(probe.probed.count, 2)
        XCTAssertEqual(library.cloudOnlyAssetIDs, ["inserted", "b", "d"],
                       "Removed asset dropped, untouched asset kept, probed assets merged")
        XCTAssertFalse(library.isProbingCloudStatus)
    }

    /// Changes collected during one debounce window are applied in order,
    /// each relative to the list the previous one produced.
    func testIncrementalChanges_applyInOrder() async {
        let probe = ProbeRecorder()
        let library = PhotoController(cloudProbe: probe.probe)
        library.assets = ids("a", "b")

        let applied = library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(),
                inserted: [
                    (index: 0, asset: StubPHAsset(localIdentifier: "x")),
                    (index: 1, asset: StubPHAsset(localIdentifier: "y")),
                ],
                changed: [],
                countAfter: 4
            ),
            // x was deleted again before the debounce fired.
            .incremental(removed: IndexSet(integer: 0), inserted: [], changed: [], countAfter: 3),
        ])
        await library.cloudProbeTask?.value

        XCTAssertTrue(applied)
        XCTAssertEqual(library.assets.map(\.localIdentifier), ["y", "a", "b"])
        XCTAssertEqual(probe.probed, ["y"], "An asset inserted and removed in the same window is not probed")
    }

    // MARK: - Fallback to a full reload

    func testNonIncrementalChange_asksForFullReloadAndLeavesAssetsUntouched() {
        let probe = ProbeRecorder()
        let library = PhotoController(cloudProbe: probe.probe)
        library.assets = ids("a", "b")

        let applied = library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(integer: 0), inserted: [], changed: [], countAfter: 1
            ),
            .fullReload,
        ])

        XCTAssertFalse(applied)
        XCTAssertEqual(library.assets.map(\.localIdentifier), ["a", "b"],
                       "A batch that needs a full reload must not be half-applied")
        XCTAssertNil(library.cloudProbeTask)
    }

    /// Indexes that do not fit the list mean it has drifted from the fetch
    /// result. That must end in a rebuild, never in a trap or a wrong list.
    func testInconsistentChange_asksForFullReload() {
        let probe = ProbeRecorder()
        let library = PhotoController(cloudProbe: probe.probe)
        library.assets = ids("a", "b")

        let outOfRangeRemoval = library.applyAssetListChanges([
            .incremental(removed: IndexSet(integer: 5), inserted: [], changed: [], countAfter: 1)
        ])
        let outOfRangeInsertion = library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(),
                inserted: [(index: 7, asset: StubPHAsset(localIdentifier: "x"))],
                changed: [],
                countAfter: 3
            )
        ])
        let countMismatch = library.applyAssetListChanges([
            .incremental(removed: IndexSet(integer: 0), inserted: [], changed: [], countAfter: 5)
        ])

        XCTAssertFalse(outOfRangeRemoval)
        XCTAssertFalse(outOfRangeInsertion)
        XCTAssertFalse(countMismatch)
        XCTAssertEqual(library.assets.map(\.localIdentifier), ["a", "b"])
    }

    // MARK: - Probe supersession

    /// A second change arrives while the probe for the first is suspended on
    /// its first asset. The running probe is superseded; the asset it had not
    /// reached stays queued, the asset the second change removed is never
    /// probed, and its stale result does not leak into `cloudOnlyAssetIDs`.
    func testChangeDuringProbe_supersedesItWithoutLosingTheBacklog() async {
        let probe = ProbeRecorder(cloudIDs: ["p", "q", "r"])
        probe.holdNextProbe = true
        let library = PhotoController(cloudProbe: probe.probe)
        library.assets = ids("a")

        library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(),
                inserted: [
                    (index: 0, asset: StubPHAsset(localIdentifier: "p")),
                    (index: 1, asset: StubPHAsset(localIdentifier: "q")),
                ],
                changed: [],
                countAfter: 3
            )
        ])
        let firstProbe = library.cloudProbeTask
        let isHolding = await probe.waitUntilHolding()
        XCTAssertTrue(isHolding, "The first probe never started")
        let heldAsset = probe.probed[0]
        let notYetProbed = heldAsset == "p" ? "q" : "p"

        // Second change: the asset the probe has not reached yet is deleted,
        // and a new one arrives.
        let removedIndex = notYetProbed == "p" ? 0 : 1
        library.applyAssetListChanges([
            .incremental(
                removed: IndexSet(integer: removedIndex),
                inserted: [(index: 0, asset: StubPHAsset(localIdentifier: "r"))],
                changed: [],
                countAfter: 3
            )
        ])
        XCTAssertTrue(firstProbe?.isCancelled == true, "The superseded probe must be cancelled")

        probe.release()
        await firstProbe?.value
        await library.cloudProbeTask?.value

        XCTAssertFalse(probe.probed.contains(notYetProbed), "A removed asset is never probed")
        XCTAssertEqual(Set(probe.probed), [heldAsset, "r"])
        XCTAssertEqual(library.cloudOnlyAssetIDs, [heldAsset, "r"],
                       "The interrupted asset is probed again by the new run; nothing is lost")
        XCTAssertFalse(library.isProbingCloudStatus)
    }

    // MARK: - Helpers

    private func ids(_ identifiers: String...) -> [PHAsset] {
        identifiers.map { StubPHAsset(localIdentifier: $0) }
    }
}

// MARK: - ProbeRecorder

/// Stands in for the PhotoKit iCloud probe: records which assets were probed,
/// answers from a fixed set, and can hold one probe open.
@MainActor
private final class ProbeRecorder {
    private(set) var probed: [String] = []
    var holdNextProbe = false

    private let cloudIDs: Set<String>
    private var held: CheckedContinuation<Void, Never>?

    init(cloudIDs: Set<String> = []) {
        self.cloudIDs = cloudIDs
    }

    func probe(_ asset: PHAsset) async -> Bool {
        let id = asset.localIdentifier
        probed.append(id)
        if holdNextProbe {
            holdNextProbe = false
            await withCheckedContinuation { held = $0 }
        }
        return cloudIDs.contains(id)
    }

    /// Suspends until a probe is being held. Returns `false` if that does not
    /// happen within about two seconds.
    func waitUntilHolding() async -> Bool {
        for _ in 0..<2_000 {
            if held != nil { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return held != nil
    }

    func release() {
        held?.resume()
        held = nil
    }
}
