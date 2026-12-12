import XCTest
import SwiftData
@testable import PixelCurator

/// `AppStore.open` against real store files in a temp directory (#106): the
/// versioned schema, upgrades from unversioned stores, and the quarantine
/// path. Never touches the app's own store.
///
/// Every container is released before the next one opens the same file: two
/// live containers over one store trap inside SwiftData.
@MainActor
final class AppStoreOnDiskTests: XCTestCase {

    private let modelID = "app-store-tests"
    private let epoch = Date(timeIntervalSince1970: 0)
    private let epochQuarantineName = "test.store.quarantined-19700101T000000Z"

    // MARK: - Schema

    func testV1DescribesTheSameSchemaAsTheUnversionedModelList() {
        // How releases up to v0.1.2 described the store.
        let models: [any PersistentModel.Type] = [
            PhotoEmbedding.self, AlbumCorrection.self, UnindexableAsset.self,
        ]
        let unversioned = Schema(models)
        let versioned = AppSchema.schema

        XCTAssertEqual(AppSchemaV1.versionIdentifier, Schema.Version(1, 0, 0))
        XCTAssertEqual(versioned.version, unversioned.version)
        XCTAssertEqual(Self.shape(of: versioned), Self.shape(of: unversioned))
        XCTAssertEqual(
            Set(Self.shape(of: versioned).keys),
            ["PhotoEmbedding", "AlbumCorrection", "UnindexableAsset"]
        )
    }

    func testMigrationPlanEndsAtTheCurrentSchema() {
        XCTAssertEqual(
            AppMigrationPlan.schemas.last.map { ObjectIdentifier($0) },
            ObjectIdentifier(AppSchema.Current.self)
        )
    }

    /// Recovery renames the files at the default configuration's URL. Only
    /// computes the URL; nothing is opened.
    func testDefaultConfigurationPointsAtTheDefaultStoreFile() {
        let url = ModelConfiguration(schema: AppSchema.schema).url
        XCTAssertEqual(url.lastPathComponent, "default.store")
    }

    // MARK: - Open / reopen

    func testRowsSurviveClosingAndReopeningTheStore() throws {
        let url = try makeTempStoreURL()

        try withOpenedStore(at: url) { opened in
            XCTAssertEqual(opened.outcome, .opened)
            try seed(opened.container.mainContext)
        }
        try withOpenedStore(at: url) { opened in
            XCTAssertEqual(opened.outcome, .opened)
            try assertSeedIsIntact(opened.container.mainContext)
        }
        XCTAssertEqual(try quarantinedFileNames(nextTo: url), [])
    }

    func testTwoContextsOfOneContainerSeeEachOthersWrites() throws {
        let url = try makeTempStoreURL()

        try withOpenedStore(at: url) { opened in
            let main = opened.container.mainContext
            let second = ModelContext(opened.container)

            main.insert(AlbumCorrection(assetID: "from-main", albumName: "Beach", modelID: modelID))
            try main.save()
            XCTAssertEqual(
                try second.fetch(FetchDescriptor<AlbumCorrection>()).map(\.assetID),
                ["from-main"]
            )

            second.insert(AlbumCorrection(assetID: "from-second", albumName: "City", modelID: modelID))
            try second.save()
            XCTAssertEqual(
                Set(try main.fetch(FetchDescriptor<AlbumCorrection>()).map(\.assetID)),
                ["from-main", "from-second"]
            )
        }
    }

    // MARK: - Upgrades from unversioned stores

    func testUnversionedStoreOpensUnderTheVersionedSchemaWithDataIntact() throws {
        let url = try makeTempStoreURL()

        try autoreleasepool {
            // The container call of v0.1.1 / v0.1.2, at a temp URL.
            let legacy = try ModelContainer(
                for: PhotoEmbedding.self, AlbumCorrection.self, UnindexableAsset.self,
                configurations: ModelConfiguration(url: url)
            )
            try seed(legacy.mainContext)
            withExtendedLifetime(legacy) {}
        }

        try withOpenedStore(at: url) { opened in
            XCTAssertEqual(
                opened.outcome, .opened,
                "A v0.1.2 store must open with the migration plan; any other " +
                "outcome means V1 is not identical to the unversioned schema."
            )
            try assertSeedIsIntact(opened.container.mainContext)
        }
        XCTAssertEqual(try quarantinedFileNames(nextTo: url), [])
    }

    /// v0.1.0 had no `UnindexableAsset`. Such a store matches no version in
    /// the plan; it must still open (with or without the plan) and keep rows.
    func testStoreFromBeforeUnindexableAssetOpensWithDataIntact() throws {
        let url = try makeTempStoreURL()

        try autoreleasepool {
            let legacy = try ModelContainer(
                for: PhotoEmbedding.self, AlbumCorrection.self,
                configurations: ModelConfiguration(url: url)
            )
            let context = legacy.mainContext
            context.insert(PhotoEmbedding(
                assetID: "asset-1", modelID: modelID, vector: [1, 0, 0, 0],
                dimension: 4, assetModificationDate: nil
            ))
            context.insert(AlbumCorrection(assetID: "asset-2", albumName: "Beach", modelID: modelID))
            try context.save()
            withExtendedLifetime(legacy) {}
        }

        try withOpenedStore(at: url) { opened in
            if case .recovered = opened.outcome {
                XCTFail("A pre-V1 store must be migrated, not quarantined")
            }
            let context = opened.container.mainContext
            XCTAssertEqual(try context.fetch(FetchDescriptor<PhotoEmbedding>()).map(\.assetID), ["asset-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<AlbumCorrection>()).map(\.albumName), ["Beach"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<UnindexableAsset>()).count, 0)

            context.insert(UnindexableAsset(
                modelID: modelID, assetID: "asset-3", modificationDate: nil, reason: "nilCGImage"
            ))
            try context.save()
        }
        try withOpenedStore(at: url) { opened in
            try assertSeedIsIntact(opened.container.mainContext)
        }
        XCTAssertEqual(try quarantinedFileNames(nextTo: url), [])
    }

    // MARK: - Quarantine

    func testCorruptStoreIsQuarantinedAndReplacedByAFreshStore() throws {
        let url = try makeTempStoreURL()
        let garbage = Data(repeating: 0x58, count: 8192)
        try garbage.write(to: url)

        try autoreleasepool {
            let opened = try AppStore.open(configuration: ModelConfiguration(url: url), now: epoch)
            guard case .recovered(let quarantined) = opened.outcome else {
                return XCTFail("Expected a recovered store, got \(opened.outcome)")
            }
            XCTAssertEqual(quarantined.first?.lastPathComponent, epochQuarantineName)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(quarantined.first)), garbage)

            // The replacement is a working, empty store.
            let context = opened.container.mainContext
            XCTAssertEqual(try context.fetch(FetchDescriptor<AlbumCorrection>()).count, 0)
            try seed(context)
            withExtendedLifetime(opened.container) {}
        }

        try withOpenedStore(at: url) { opened in
            XCTAssertEqual(opened.outcome, .opened)
            try assertSeedIsIntact(opened.container.mainContext)
        }
    }

    func testQuarantineMovesTheStoreAndBothSidecarsUnderOneSuffix() throws {
        let url = try makeTempStoreURL()
        // Placeholder files: the injected failures never read them.
        for suffix in AppStore.storeFileSuffixes {
            try Data("original\(suffix)".utf8).write(to: URL(fileURLWithPath: url.path + suffix))
        }

        try autoreleasepool {
            let opened = try AppStore.open(
                configuration: ModelConfiguration(url: url),
                now: epoch,
                makeContainer: Self.failingFactory(failures: 2)
            )
            guard case .recovered(let quarantined) = opened.outcome else {
                return XCTFail("Expected a recovered store, got \(opened.outcome)")
            }
            XCTAssertEqual(
                quarantined.map(\.lastPathComponent),
                AppStore.storeFileSuffixes.map { epochQuarantineName + $0 }
            )
            for (file, suffix) in zip(quarantined, AppStore.storeFileSuffixes) {
                XCTAssertEqual(try Data(contentsOf: file), Data("original\(suffix)".utf8))
            }
            try seed(opened.container.mainContext)
            withExtendedLifetime(opened.container) {}
        }

        // A second quarantine in the same second must not overwrite the first.
        try autoreleasepool {
            let opened = try AppStore.open(
                configuration: ModelConfiguration(url: url),
                now: epoch,
                makeContainer: Self.failingFactory(failures: 2)
            )
            guard case .recovered(let quarantined) = opened.outcome else {
                return XCTFail("Expected a recovered store, got \(opened.outcome)")
            }
            XCTAssertEqual(quarantined.first?.lastPathComponent, epochQuarantineName + "-2")
            withExtendedLifetime(opened.container) {}
        }
        XCTAssertEqual(
            try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent(epochQuarantineName)),
            Data("original".utf8)
        )
    }

    func testQuarantineIsRolledBackWhenAFreshStoreCannotBeCreated() throws {
        let url = try makeTempStoreURL()
        try withOpenedStore(at: url) { opened in
            try seed(opened.container.mainContext)
        }
        let namesBefore = try fileNames(nextTo: url)

        XCTAssertThrowsError(
            try AppStore.open(
                configuration: ModelConfiguration(url: url),
                now: epoch,
                makeContainer: Self.failingFactory(failures: .max)
            )
        ) { error in
            XCTAssertTrue(error is InjectedOpenFailure, "\(error)")
        }

        XCTAssertEqual(try fileNames(nextTo: url), namesBefore)
        try withOpenedStore(at: url) { opened in
            XCTAssertEqual(opened.outcome, .opened)
            try assertSeedIsIntact(opened.container.mainContext)
        }
    }

    func testFailureWithoutAStoreFileQuarantinesNothing() throws {
        let url = try makeTempStoreURL()

        XCTAssertThrowsError(
            try AppStore.open(
                configuration: ModelConfiguration(url: url),
                makeContainer: Self.failingFactory(failures: .max)
            )
        )
        XCTAssertEqual(try fileNames(nextTo: url), [])
    }

    /// An unreadable store (e.g. device still locked) is not known to be
    /// broken and must stay where it is.
    func testUnreadableStoreIsNotQuarantined() throws {
        let url = try makeTempStoreURL()
        try Data("original".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        XCTAssertThrowsError(
            try AppStore.open(
                configuration: ModelConfiguration(url: url),
                makeContainer: Self.failingFactory(failures: .max)
            )
        )
        XCTAssertEqual(try fileNames(nextTo: url), ["test.store"])
    }

    // MARK: - Helpers

    /// Opens the store through the production path, runs `body`, and releases
    /// the container before returning.
    private func withOpenedStore(
        at url: URL,
        _ body: (AppStore.Opened) throws -> Void
    ) throws {
        try autoreleasepool {
            let opened = try AppStore.open(configuration: ModelConfiguration(url: url))
            try body(opened)
            withExtendedLifetime(opened.container) {}
        }
    }

    /// One row per model.
    private func seed(_ context: ModelContext) throws {
        context.insert(PhotoEmbedding(
            assetID: "asset-1", modelID: modelID, vector: [1, 0, 0, 0],
            dimension: 4, assetModificationDate: nil
        ))
        context.insert(AlbumCorrection(assetID: "asset-2", albumName: "Beach", modelID: modelID))
        context.insert(UnindexableAsset(
            modelID: modelID, assetID: "asset-3", modificationDate: nil, reason: "nilCGImage"
        ))
        try context.save()
    }

    private func assertSeedIsIntact(
        _ context: ModelContext,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let embeddings = try context.fetch(FetchDescriptor<PhotoEmbedding>())
        XCTAssertEqual(embeddings.map(\.key), ["asset-1|\(modelID)"], file: file, line: line)
        XCTAssertEqual(embeddings.first?.floats, [1, 0, 0, 0], file: file, line: line)

        let corrections = try context.fetch(FetchDescriptor<AlbumCorrection>())
        XCTAssertEqual(corrections.map(\.key), ["asset-2|\(modelID)"], file: file, line: line)
        XCTAssertEqual(corrections.first?.albumName, "Beach", file: file, line: line)

        let unindexable = try context.fetch(FetchDescriptor<UnindexableAsset>())
        XCTAssertEqual(unindexable.map(\.key), ["\(modelID)|asset-3"], file: file, line: line)
    }

    private func fileNames(nextTo storeURL: URL) throws -> [String] {
        try FileManager.default
            .contentsOfDirectory(atPath: storeURL.deletingLastPathComponent().path)
            .sorted()
    }

    private func quarantinedFileNames(nextTo storeURL: URL) throws -> [String] {
        try fileNames(nextTo: storeURL).filter { $0.contains(".quarantined-") }
    }

    private static func shape(of schema: Schema) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: schema.entities.map { entity in
            (entity.name, Set(entity.attributesByName.keys))
        })
    }

    /// Throws for the first `failures` calls, then uses the production factory.
    private nonisolated static func failingFactory(failures: Int) -> AppStore.ContainerFactory {
        var remaining = failures
        return { configuration, usesMigrationPlan in
            if remaining > 0 {
                remaining -= 1
                throw InjectedOpenFailure()
            }
            return try AppStore.makeContainer(
                configuration: configuration,
                usesMigrationPlan: usesMigrationPlan
            )
        }
    }
}

private struct InjectedOpenFailure: Error {}
