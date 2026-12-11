import SwiftData

/// The single production SwiftData schema.
///
/// `PixelCuratorApp` builds its one shared `ModelContainer` from this, and the
/// test fixtures (`TestModelStack`) build theirs from the same constant so a
/// test can never silently run against a partial schema.
enum AppSchema {
    static var models: [any PersistentModel.Type] {
        [PhotoEmbedding.self, AlbumCorrection.self, UnindexableAsset.self]
    }

    static var schema: Schema { Schema(models) }
}
