import SwiftData

/// Version 1 of the persistent schema: the models as shipped up to v0.1.2.
///
/// Stores written before this type existed are unversioned. They open under V1
/// without a migration because nothing Core Data compares has changed:
/// `models` lists the very same top-level classes (same entity names, same
/// properties, hence the same entity version hashes), and `versionIdentifier`
/// equals the `Schema.Version(1, 0, 0)` that `Schema([...])` assigns to an
/// unversioned schema.
///
/// When the schema changes: freeze V1 first by nesting verbatim copies of the
/// three model classes in this enum (the nested type names must stay
/// `PhotoEmbedding`, `AlbumCorrection`, `UnindexableAsset` so the entity names
/// do not change), add `AppSchemaV2` with the new models, append it to
/// `AppMigrationPlan.schemas`, add a `MigrationStage` from V1 to V2, and point
/// `AppSchema.Current` at V2. Only add a version together with a real model
/// change: two versions with identical models cannot be told apart.
enum AppSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [PhotoEmbedding.self, AlbumCorrection.self, UnindexableAsset.self]
    }
}

/// Ordered schema history, oldest first. No stages yet: V1 is the base.
enum AppMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [AppSchemaV1.self] }

    static var stages: [MigrationStage] { [] }
}

/// The single production SwiftData schema.
///
/// `AppStore` builds the app's one shared `ModelContainer` from this, and the
/// test fixtures (`TestModelStack`) build theirs from the same constant so a
/// test can never silently run against a partial schema.
enum AppSchema {
    typealias Current = AppSchemaV1

    static var models: [any PersistentModel.Type] { Current.models }

    static var schema: Schema { Schema(versionedSchema: Current.self) }
}
