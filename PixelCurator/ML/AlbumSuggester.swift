import Foundation
import OSLog

// MARK: - AlbumSuggestion

/// A ranked album suggestion from cosine k-NN voting over stored CLIP
/// embeddings.
struct AlbumSuggestion: Identifiable, Hashable {

    /// Display name of the candidate album.
    let albumTitle: String

    /// Confidence in [0, 1], shown to the user: how close the query is to this
    /// album's neighbors in absolute terms. See `AlbumSuggester.confidence`.
    /// It does not depend on the other albums or on how large the album is.
    let score: Float

    /// Number of the k nearest neighbors above the similarity floor that belong
    /// to this album.
    let supportingCount: Int

    /// The album's share of the cosine mass of those neighbors. Orders the
    /// suggestions; not a confidence (a single candidate always has 1).
    var voteShare: Float = 0

    var id: String { albumTitle }
}

// MARK: - AlbumSuggester

/// Suggests which album a photo belongs to using cosine k-NN voting over
/// on-device CLIP embeddings.
///
/// Two entry points are provided:
///
/// 1. `rank(query:labeledPoints:k:)` — **pure, static** function with no
///    framework dependencies. Drive this from unit tests or wherever you
///    already have normalized vectors.
///
/// 2. `suggestions(for:modelID:store:albumManager:k:)` — higher-level
///    convenience that assembles `labeledPoints` from SwiftData + PhotoKit
///    and delegates to `rank`.
@MainActor
final class AlbumSuggester {

    /// OSLog signposter for measuring main-thread time inside the
    /// `suggestions(for:...)` hot path. View in Instruments.app → "Logging"
    /// template (filter on subsystem `yves.vogl.pixelcurator`,
    /// category `AlbumSuggester`).
    static let signposter = OSSignposter(subsystem: "yves.vogl.pixelcurator", category: "AlbumSuggester")

    // MARK: - Pure ranking (testable)

    /// Neighbors at or below this cosine neither vote nor support a suggestion.
    ///
    /// This and `fullConfidenceSimilarity` are heuristics, not measured on a
    /// labeled photo set.
    nonisolated static let similarityFloor: Float = 0.4

    /// Mean cosine at which the confidence reaches 1.
    nonisolated static let fullConfidenceSimilarity: Float = 0.9

    /// Maps a mean cosine linearly from
    /// `similarityFloor ... fullConfidenceSimilarity` to 0 ... 1.
    nonisolated static func confidence(meanSimilarity: Float) -> Float {
        let scaled = (meanSimilarity - similarityFloor) / (fullConfidenceSimilarity - similarityFloor)
        return min(1, max(0, scaled))
    }

    /// Returns album suggestions ranked by weighted cosine vote.
    ///
    /// 1. Take the k nearest `labeledPoints` to `query` (dot product, so the
    ///    vectors must be L2-normalised) and drop those at or below
    ///    `similarityFloor`.
    /// 2. `voteShare` = the album's summed cosine / the summed cosine of all
    ///    remaining neighbors. Suggestions are sorted by it.
    /// 3. `score` = `confidence` of the album's mean cosine.
    ///
    /// - Parameters:
    ///   - query: L2-normalised query vector.
    ///   - labeledPoints: Each element pairs an album title with an
    ///     L2-normalised embedding.
    ///   - k: Number of nearest neighbors to consider (default 15).
    /// - Returns: Ranked suggestions; empty if nothing is similar enough.
    nonisolated static func rank(
        query: [Float],
        labeledPoints: [(album: String, vector: [Float])],
        k: Int = 15
    ) -> [AlbumSuggestion] {
        guard !query.isEmpty, !labeledPoints.isEmpty else { return [] }

        // Index strings let us recover the album label after the top-k search.
        let indexed: [(id: String, vector: [Float])] = labeledPoints
            .enumerated()
            .map { (id: "\($0.offset)", vector: $0.element.vector) }

        let topK = Similarity.cosineTopK(query: query, candidates: indexed, k: k)

        var albumSums: [String: Float] = [:]
        var albumCounts: [String: Int] = [:]
        for neighbor in topK where neighbor.score > similarityFloor {
            guard let idx = Int(neighbor.id), idx < labeledPoints.count else { continue }
            let album = labeledPoints[idx].album
            albumSums[album, default: 0] += neighbor.score
            albumCounts[album, default: 0] += 1
        }

        let totalMass = albumSums.values.reduce(0, +)
        return albumSums
            .map { album, sum in
                let count = albumCounts[album, default: 1]
                return AlbumSuggestion(
                    albumTitle: album,
                    score: confidence(meanSimilarity: sum / Float(count)),
                    supportingCount: count,
                    voteShare: sum / totalMass
                )
            }
            .sorted { ($0.voteShare, $0.score) > ($1.voteShare, $1.score) }
    }

    // MARK: - Higher-level convenience (PhotoKit + SwiftData)

    /// Returns album suggestions for a photo already indexed in `store`.
    ///
    /// Assembles `labeledPoints` by enumerating every known album's members via
    /// `albumManager`, looking up each member's embedding in `store`, then
    /// calling `rank(query:labeledPoints:k:)`. The query asset is excluded from
    /// its own labeled points to avoid self-matching.
    ///
    /// - Parameters:
    ///   - queryAssetID: `PHAsset.localIdentifier` of the photo to classify.
    ///   - modelID: `CLIPVariant.modelID` that produced the stored embeddings.
    ///   - store: `SuggestionSourcing` data source. Production passes the live
    ///     `EmbeddingStore` (which conforms via an extension); tests inject a
    ///     pure-Swift mock that vends `EmbeddingSnapshot`s without touching
    ///     SwiftData (see backlog N-7 / N-8 for why the seam exists).
    ///   - albumManager: Live `AlbumManager` with already-loaded albums.
    ///   - k: Neighborhood size (default 15).
    /// - Returns: Ranked `AlbumSuggestion` array, empty if the query has no
    ///   stored embedding or no labeled points are available.
    func suggestions(
        for queryAssetID: String,
        modelID: String,
        store: any SuggestionSourcing,
        albumManager: AlbumManager,
        corrections: CorrectionStore? = nil,
        k: Int = 15
    ) -> [AlbumSuggestion] {
        let signpostID = AlbumSuggester.signposter.makeSignpostID()
        let state = AlbumSuggester.signposter.beginInterval("suggestions", id: signpostID)
        defer { AlbumSuggester.signposter.endInterval("suggestions", state) }

        // Step 1: batch-load every embedding for this variant in ONE SwiftData
        // fetch and index it by assetID. Pre-PR-this, this method called
        // `store.embedding(assetID:modelID:)` once per album member, and each
        // such call ran a `context.fetch(FetchDescriptor<PhotoEmbedding>())`
        // over the entire table (an iOS 26 SwiftData #Predicate workaround —
        // see EmbeddingStore.swift). For N embedded photos, M total album
        // memberships and A albums, that was ~N*M Swift-side iterations per
        // suggestion request. On a 5 000-photo / 50-album library that
        // produced multi-second freezes when tapping a thumbnail.
        //
        // The fix is structural: hydrate once, then do O(1) dictionary
        // lookups. The behavioural contract (which embeddings vote, how
        // they're weighted, the corrections fold-in) is unchanged.
        let rows = store.allEmbeddingSnapshots(modelID: modelID)
        var embeddingByID: [String: [Float]] = [:]
        embeddingByID.reserveCapacity(rows.count)
        for row in rows {
            embeddingByID[row.assetID] = row.vector
        }

        // Step 2: resolve query embedding from the in-memory dictionary.
        guard let queryVector = embeddingByID[queryAssetID] else {
            return []
        }

        // Step 3: build labeled corpus from album membership using O(1) lookups.
        var labeledPoints: [(album: String, vector: [Float])] = []
        for album in albumManager.albums {
            let memberIDs = albumManager.memberAssetIDs(of: album.id)
            for memberID in memberIDs {
                // Exclude the query asset itself.
                guard memberID != queryAssetID else { continue }
                guard let memberVector = embeddingByID[memberID] else { continue }
                labeledPoints.append((album: album.title, vector: memberVector))
            }
        }

        // Step 3b: fold in user corrections as additional labeled points (equal
        // weight). A correction "asset X → album A" means X is an example of A;
        // this is the lightweight on-device "retrain" — past overrides nudge
        // future suggestions toward what the user actually chose.
        if let corrections {
            for correction in corrections.corrections(modelID: modelID) {
                guard correction.assetID != queryAssetID else { continue }
                guard let memberVector = embeddingByID[correction.assetID] else { continue }
                labeledPoints.append((album: correction.albumName, vector: memberVector))
            }
        }

        // Step 4: rank.
        return AlbumSuggester.rank(query: queryVector, labeledPoints: labeledPoints, k: k)
    }
}
