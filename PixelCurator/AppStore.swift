import Foundation
import SwiftData
import os

private let storeLog = Logger(subsystem: "yves.vogl.pixelcurator", category: "AppStore")

/// Opens the app's single SwiftData store.
///
/// `PixelCuratorApp` calls `open()` once and shares the returned container with
/// every service. Nothing else may build a `ModelContainer` over the app store:
/// two containers over one store trap inside SwiftData.
///
/// `open` never leaves the store location worse than it found it. It tries, in
/// order:
///
///   1. the current versioned schema with `AppMigrationPlan`;
///   2. the same schema without the plan. A store that matches no version in
///      the plan (written before `UnindexableAsset` joined the schema) fails
///      step 1 but opens here through SwiftData's inferred lightweight
///      migration. Revisit this step when the plan gains a custom stage, which
///      it would skip;
///   3. quarantine: the store files are renamed (never deleted) and a fresh
///      store is created. If the fresh store cannot be created either, the
///      renamed files are moved back and the error is thrown.
///
/// Quarantine loses the stored rows. Embeddings and unindexable markers are
/// derived and get rebuilt; `AlbumCorrection` rows are user data and are NOT
/// carried over (they stay in the quarantined files).
enum AppStore {

    enum Outcome: Equatable {
        case opened
        case openedWithoutMigrationPlan
        /// The previous store was unusable; `quarantined` lists where its
        /// files were moved.
        case recovered(quarantined: [URL])
    }

    struct Opened {
        let container: ModelContainer
        let outcome: Outcome
    }

    /// `configuration == nil` means the framework default (what the app uses).
    typealias ContainerFactory = (
        _ configuration: ModelConfiguration?,
        _ usesMigrationPlan: Bool
    ) throws -> ModelContainer

    // MARK: - Opening

    /// - Parameters:
    ///   - configuration: `nil` (production) passes no configuration, so
    ///     SwiftData resolves the default store exactly as releases up to
    ///     v0.1.2 did. Tests pass a temp-directory configuration.
    ///   - now: timestamp used for the quarantine suffix.
    ///   - makeContainer: seam for tests to simulate open failures.
    static func open(
        configuration: ModelConfiguration? = nil,
        now: Date = Date(),
        makeContainer: ContainerFactory = AppStore.makeContainer
    ) throws -> Opened {
        do {
            return Opened(container: try makeContainer(configuration, true), outcome: .opened)
        } catch {
            storeLog.error("Opening the store with the migration plan failed, retrying without it: \(String(describing: error), privacy: .public)")
        }

        let openError: Error
        do {
            let container = try makeContainer(configuration, false)
            storeLog.notice("Opened the store without the migration plan")
            return Opened(container: container, outcome: .openedWithoutMigrationPlan)
        } catch {
            openError = error
        }

        guard configuration?.isStoredInMemoryOnly != true else { throw openError }

        // Only used to find the files to rename; opening always goes through
        // `configuration` so the store location cannot drift.
        let storeURL = (configuration ?? ModelConfiguration(schema: AppSchema.schema)).url

        // A missing store cannot be fixed by renaming it, and an unreadable
        // one (device still locked, permissions) is not known to be broken.
        // Leave the files alone in both cases.
        guard canReadFile(at: storeURL) else {
            storeLog.fault("Store at \(storeURL.path, privacy: .public) is missing or unreadable, not quarantining: \(String(describing: openError), privacy: .public)")
            throw openError
        }

        let moves: [Move]
        do {
            moves = try quarantine(storeAt: storeURL, now: now)
        } catch {
            storeLog.fault("Could not quarantine the store at \(storeURL.path, privacy: .public): \(String(describing: error), privacy: .public)")
            throw openError
        }

        do {
            let container = try makeContainer(configuration, true)
            let quarantined = moves.map(\.to)
            storeLog.fault("Store could not be opened (\(String(describing: openError), privacy: .public)). Moved it to \(quarantined.map(\.lastPathComponent).joined(separator: ", "), privacy: .public) and created a fresh store. Album corrections in the quarantined store are lost.")
            return Opened(container: container, outcome: .recovered(quarantined: quarantined))
        } catch {
            storeLog.fault("A fresh store could not be created either, restoring the original files: \(String(describing: error), privacy: .public)")
            restore(moves, clearingStoreAt: storeURL)
            throw error
        }
    }

    /// Builds a container over the production schema. The only place that
    /// calls `ModelContainer.init` for the app store.
    static func makeContainer(
        configuration: ModelConfiguration?,
        usesMigrationPlan: Bool
    ) throws -> ModelContainer {
        let configurations: [ModelConfiguration] = configuration.map { [$0] } ?? []
        return try ModelContainer(
            for: AppSchema.schema,
            migrationPlan: usesMigrationPlan ? AppMigrationPlan.self : nil,
            configurations: configurations
        )
    }

    // MARK: - Quarantine

    /// The SQLite main file followed by its sidecars.
    static let storeFileSuffixes = ["", "-wal", "-shm"]

    private struct Move {
        let from: URL
        let to: URL
    }

    /// Renames the store and its sidecars to
    /// `<store>.quarantined-<timestamp>[-wal|-shm]`. The sidecar suffix stays
    /// last so SQLite still pairs the three files.
    private static func quarantine(storeAt storeURL: URL, now: Date) throws -> [Move] {
        let fileManager = FileManager.default
        let basePath = unusedQuarantinePath(for: storeURL, now: now)
        var moves: [Move] = []
        do {
            for suffix in storeFileSuffixes
            where fileManager.fileExists(atPath: storeURL.path + suffix) {
                let move = Move(
                    from: URL(fileURLWithPath: storeURL.path + suffix),
                    to: URL(fileURLWithPath: basePath + suffix)
                )
                try fileManager.moveItem(at: move.from, to: move.to)
                moves.append(move)
            }
        } catch {
            // Partial rename: the files not yet moved are still originals, so
            // only move back what was moved.
            restore(moves, clearingStoreAt: nil)
            throw error
        }
        return moves
    }

    /// Undoes `quarantine`.
    ///
    /// - Parameter storeURL: pass the store location only after a complete
    ///   quarantine. Whatever a failed open then left there is removed first:
    ///   the originals are safe under their quarantine names, and a stray
    ///   sidecar must not end up next to the restored store.
    private static func restore(_ moves: [Move], clearingStoreAt storeURL: URL?) {
        let fileManager = FileManager.default
        if let storeURL {
            for suffix in storeFileSuffixes {
                try? fileManager.removeItem(atPath: storeURL.path + suffix)
            }
        }
        for move in moves {
            do {
                try fileManager.moveItem(at: move.to, to: move.from)
            } catch {
                storeLog.fault("Could not restore \(move.to.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    private static func unusedQuarantinePath(for storeURL: URL, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let base = storeURL.path + ".quarantined-" + formatter.string(from: now)

        let fileManager = FileManager.default
        func isUnused(_ path: String) -> Bool {
            storeFileSuffixes.allSatisfy { !fileManager.fileExists(atPath: path + $0) }
        }
        var candidate = base
        var attempt = 2
        while !isUnused(candidate) {
            candidate = "\(base)-\(attempt)"
            attempt += 1
        }
        return candidate
    }

    private static func canReadFile(at url: URL) -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 1)
            return true
        } catch {
            return false
        }
    }
}
