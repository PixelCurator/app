import Foundation
import SwiftData
import XCTest
@testable import PixelCurator

/// Owns a `ModelContainer` *and* hands out its `mainContext`.
///
/// `ModelContext` does not keep its container alive. A fixture that builds a
/// container, keeps only `mainContext` and lets the container deallocate traps
/// or crashes on the next save/fetch (#91). Store an instance of this class
/// for the whole test (a property on the test case, or a local that outlives
/// every use of `context`). Always built from the production `AppSchema`.
@MainActor
final class TestModelStack {
    let container: ModelContainer
    /// `nil` for in-memory stacks.
    let storeURL: URL?

    var context: ModelContext { container.mainContext }

    private init(container: ModelContainer, storeURL: URL?) {
        self.container = container
        self.storeURL = storeURL
    }

    static func inMemory() throws -> TestModelStack {
        let container = try ModelContainer(
            for: AppSchema.schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return TestModelStack(container: container, storeURL: nil)
    }

    /// On-disk store at `url`, built by the production factory (versioned
    /// schema + migration plan). Does not delete anything; use
    /// `XCTestCase.makeOnDiskStack()` for a unique, auto-cleaned location.
    static func onDisk(at url: URL) throws -> TestModelStack {
        let container = try AppStore.makeContainer(
            configuration: ModelConfiguration(url: url),
            usesMigrationPlan: true
        )
        return TestModelStack(container: container, storeURL: url)
    }
}

extension XCTestCase {
    /// In-memory stack that is guaranteed to outlive the test body. Swift may
    /// release a local after its last use, which would reintroduce the #91
    /// container-dropped-while-context-in-use bug; the teardown block pins it.
    @MainActor
    func makeInMemoryStack() throws -> TestModelStack {
        let stack = try TestModelStack.inMemory()
        addTeardownBlock { @MainActor in withExtendedLifetime(stack) {} }
        return stack
    }

    /// Unique temp directory, removed in teardown.
    @MainActor
    func makeTempStoreURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PixelCuratorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("test.store")
    }

    /// On-disk stack at a unique temp URL that is deleted in teardown.
    @MainActor
    func makeOnDiskStack() throws -> TestModelStack {
        let stack = try TestModelStack.onDisk(at: try makeTempStoreURL())
        addTeardownBlock { @MainActor in withExtendedLifetime(stack) {} }
        return stack
    }
}
