// CI-only seeding hook for the upgrade regression check
// (.github/workflows/upgrade-test.yml, ci_scripts/upgrade_test.sh).
//
// This file is NOT part of any app target: the workflow copies it into a
// throwaway checkout of the v0.1.2 tag, next to PixelCuratorApp.swift, and
// patches one call into that checkout's `init()`. Nothing here ships.
//
// It uses v0.1.2's own model classes (`PhotoEmbedding`, `AlbumCorrection`,
// `UnindexableAsset`), v0.1.2's own `CorrectionStore`, and the container that
// v0.1.2's `PixelCuratorApp.init()` already built — it never constructs a
// second `ModelContainer` (two containers over one store trap in SwiftData).
//
// Triggered by the launch argument `-UpgradeSeed`; without it this is a no-op.
// The marker file in Documents is written only after `save()` returned, so the
// harness can tell "rows are committed" from "app merely started".

import Foundation
import SwiftData

enum UpgradeSeed {
    static let launchArgument = "-UpgradeSeed"
    static let markerName = "upgrade-seed.done"

    static func runIfRequested(_ container: ModelContainer) {
        guard ProcessInfo.processInfo.arguments.contains(launchArgument) else { return }

        let context = ModelContext(container)
        let modelID = "upgrade-test-model"

        // "Decisions": DecisionLog is in-memory only, so the persisted trace of
        // a user decision is the correction row. Two rows, one with non-ASCII
        // text, so the comparison covers more than a single happy-path value.
        let corrections = CorrectionStore(context: context)
        corrections.record(assetID: "upgrade-asset-1", albumName: "Urlaub K\u{00F6}ln", modelID: modelID)
        corrections.record(assetID: "upgrade-asset-2", albumName: "Receipts", modelID: modelID)

        context.insert(PhotoEmbedding(
            assetID: "upgrade-asset-1",
            modelID: modelID,
            vector: [0.25, -0.5, 1.0, 0.125],
            dimension: 4,
            assetModificationDate: Date(timeIntervalSinceReferenceDate: 700_000_000)
        ))
        context.insert(UnindexableAsset(
            modelID: modelID,
            assetID: "upgrade-asset-3",
            modificationDate: Date(timeIntervalSinceReferenceDate: 700_000_001),
            reason: "nilCGImage"
        ))

        do {
            try context.save()
            let marker = URL.documentsDirectory.appending(path: markerName)
            try Data("ok".utf8).write(to: marker)
        } catch {
            fatalError("UpgradeSeed: could not persist the seed rows: \(error)")
        }
    }
}
