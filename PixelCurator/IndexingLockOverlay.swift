import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - IndexingLockOverlay

/// Full-screen overlay that appears while `EmbeddingIndexer.isIndexing == true`.
///
/// Wired from `PixelCuratorApp.body` as a `.fullScreenCover` (iOS) or `.sheet`
/// (macOS) bound to `indexer.isIndexing` — it cannot be dismissed by swiping or
/// tapping outside. The "Pause indexing" button stops the run and closes it.
///
/// Design:
///   - Blurred backdrop (`.ultraThinMaterial` + dark overlay) so content peeks
///     through subtly while clearly communicating the lock state. Falls back
///     to a solid color when `accessibilityReduceTransparency` is on.
///   - Centered progress card: icon, title, linear progress bar, ETA caption,
///     accessibility-friendly subtitle.
///   - Pulsing icon animation, fully cancelled when `reduceMotion` is on.
///   - VoiceOver: progress card is a single contained element with a heading
///     trait; an announcement posts when the lock appears, and progress updates
///     are spoken at most every 10 assets.
///
/// All ETA estimation is driven by `.onChange(of: indexer.indexed)` here —
/// `EmbeddingIndexer` itself is not touched.
struct IndexingLockOverlay: View {

    /// The live indexer — non-optional because the overlay is only shown when
    /// an indexer exists and `isIndexing` is true.
    let indexer: EmbeddingIndexer

    // MARK: - State

    @State private var eta = IndexingETAEstimator()
    @State private var lastAnnounced: Int = -1
    @State private var iconScale: Double = 1.0

    /// B-4 / F-14. Defense-in-depth complement to the honest copy: if iOS
    /// suspended the process while the user was away (longer than the
    /// `beginBackgroundTask(...)` budget allowed), we briefly show a
    /// "resuming…" hint when the overlay reappears so the user understands
    /// why progress sat still. Threshold > 10 s of inter-tick gap.
    @State private var showResumeNote: Bool = false

    // MARK: - Environment

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // MARK: - Body

    var body: some View {
        ZStack {
            backdrop
                .ignoresSafeArea()
                .accessibilityHidden(true)

            cardContainer
                .padding(.horizontal, 32)
                .frame(maxWidth: 360)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("indexing-lock-overlay")
        }
        .onAppear {
            // B-4. Detect a long backgrounding gap. If the overlay is being
            // re-shown after iOS suspended us — i.e. the prior tick is older
            // than the gap threshold — surface a transient "paused while
            // away — resuming…" note + VoiceOver announcement so the user
            // understands the silent stretch. We do NOT reset the ETA in
            // that case: the existing rolling-window estimator self-corrects
            // once new ticks arrive. We only reset on a fresh run (no prior
            // ticks at all).
            let now = Date()
            let resumed: Bool
            if let lastTick = eta.lastTickAt, now.timeIntervalSince(lastTick) > 10 {
                resumed = true
            } else {
                resumed = false
                eta.reset()
            }

            lastAnnounced = -1
            if !reduceMotion { startPulse() }
            announceOverlayPresented()

            if resumed {
                showResumeNote = true
                if voiceOverActive {
                    AccessibilityNotification.Announcement(
                        String(localized: "Indexing paused while away — resuming…")
                    ).post()
                }
                // Auto-hide the inline note after a few seconds; the live
                // counter and progress bar already convey ongoing state.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        showResumeNote = false
                    }
                }
            }
        }
        // Tick the ETA estimator on every successfully indexed asset.
        .onChange(of: indexer.indexed) { _, newValue in
            eta.recordTick()
            announceProgressIfNeeded(indexed: newValue)
        }
        // Start or hard-cancel the pulse when reduceMotion preference changes
        // mid-run. Without the cancel branch the icon would stay frozen at
        // 1.06 (the in-flight `repeatForever` keeps running silently).
        .onChange(of: reduceMotion) { _, nowReduced in
            if nowReduced {
                withAnimation(nil) { iconScale = 1.0 }
            } else {
                startPulse()
            }
        }
        // Appear/disappear transition: scale + opacity, or plain opacity when
        // the user prefers reduced motion.
        .transition(
            reduceMotion
                ? .opacity
                : .opacity.combined(with: .scale(scale: 1.02))
        )
    }

    // MARK: - Card container

    /// At standard Dynamic Type sizes the card fits comfortably on every
    /// device. At accessibility sizes (AX1+) the title + subtitle + caption
    /// can push the card taller than an iPhone SE screen — wrap the card in
    /// a ScrollView so users can still read everything. ScrollView is
    /// transparent at standard sizes (no scroll bars, no behavior change)
    /// because the content fits inside its frame.
    @ViewBuilder
    private var cardContainer: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollView(.vertical, showsIndicators: false) {
                progressCard
            }
        } else {
            progressCard
        }
    }

    // MARK: - Backdrop

    /// Backdrop: dark-tinted ultra-thin material so the app content is visible
    /// but clearly unreachable. Falls back to an opaque background color when
    /// `accessibilityReduceTransparency` is on — text legibility on glass is
    /// the whole reason that setting exists.
    @ViewBuilder
    private var backdrop: some View {
        if reduceTransparency {
            opaqueBackdropColor
        } else {
            Color.black.opacity(0.75)
                .background(.ultraThinMaterial)
        }
    }

    private var opaqueBackdropColor: Color {
        #if canImport(UIKit)
        return Color(UIColor.systemBackground).opacity(0.96)
        #else
        return Color(NSColor.windowBackgroundColor).opacity(0.96)
        #endif
    }

    // MARK: - Progress card

    private var progressCard: some View {
        VStack(spacing: 20) {
            // Icon
            Image(systemName: "wand.and.stars")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
                .scaleEffect(iconScale)
                .accessibilityHidden(true)

            // Title — heading trait so the rotor lands here first.
            Text("Rebuilding your index")
                .font(.title2.bold())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            // Progress bar
            let progress = progressFraction
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
                .accessibilityValue(progressAccessibilityValue)

            // Counter + ETA caption — marked as frequently-updating so VO
            // users swiping through the card know it changes live.
            captionText
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.updatesFrequently)

            // Subtitle. B-4 / F-14: the previous copy promised "a few
            // minutes" of background time, which iOS does not guarantee
            // (`beginBackgroundTask(...)` is best-effort, typically ~30 s).
            // Honest framing now: if the user switches apps, indexing pauses
            // — and resumes on re-foreground.
            Text("Keep PixelCurator open. Indexing pauses if you switch apps.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)

            // The only way out of the overlay before the run finishes.
            Button("Pause indexing") { indexer.pause() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("indexing-pause-button")

            // B-4 / F-14 resume note. Only visible when the overlay reappears
            // after a long suspension gap; auto-hides after a few seconds.
            if showResumeNote {
                Text("Indexing paused while away — resuming…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("indexing-resume-note")
            }
        }
        .padding(28)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: shadowColor, radius: 24, x: 0, y: 8)
    }

    /// Card background — opaque under Reduce Transparency, glass otherwise.
    private var cardBackground: AnyShapeStyle {
        if reduceTransparency {
            return AnyShapeStyle(opaqueCardColor)
        } else {
            return AnyShapeStyle(.regularMaterial)
        }
    }

    private var opaqueCardColor: Color {
        #if canImport(UIKit)
        return Color(UIColor.secondarySystemBackground)
        #else
        return Color(NSColor.controlBackgroundColor)
        #endif
    }

    /// Drop-shadow is meaningful only when the card floats on glass; on the
    /// opaque fallback it would just be visual noise.
    private var shadowColor: Color {
        reduceTransparency ? .clear : .black.opacity(0.3)
    }

    // MARK: - Caption

    @ViewBuilder
    private var captionText: some View {
        let indexed = indexer.indexed
        let total = max(1, indexer.total)
        let remaining = max(0, total - indexed)

        if let seconds = eta.estimatedSecondsRemaining(remaining: remaining) {
            let minutes = max(1, Int((seconds / 60).rounded(.up)))
            // Two-branch literal so the runtime `LocalizedStringKey` matches one
            // of the two catalog entries verbatim. The previous form
            // `…about %lld minute\(minutes == 1 ? "" : "s") left` produced the
            // key `…about %lld minute%@ left` (the ternary becomes a `%@`
            // placeholder), which matched neither catalog entry — so German
            // devices silently rendered English.
            if minutes == 1 {
                Text("Photo \(indexed) of \(total) · about \(minutes) minute left")
            } else {
                Text("Photo \(indexed) of \(total) · about \(minutes) minutes left")
            }
        } else {
            Text("Photo \(indexed) of \(total)")
        }
    }

    // MARK: - Progress fraction

    private var progressFraction: Double {
        let total = max(1, indexer.total)
        return Double(indexer.indexed) / Double(total)
    }

    // MARK: - Accessibility

    private var progressAccessibilityValue: String {
        "\(indexer.indexed) of \(indexer.total)"
    }

    /// Posts the modal-lock arrival announcement when the overlay first
    /// appears. Without this, VoiceOver users get no signal that the app
    /// became modal — they just lose responsiveness and don't know why.
    private func announceOverlayPresented() {
        guard voiceOverActive else { return }
        AccessibilityNotification.Announcement(
            "Rebuilding your photo index. This may take several minutes."
        ).post()
    }

    /// Announces progress via VoiceOver on iOS / macOS, scaled so the user
    /// hears roughly 20–30 progress beats regardless of library size.
    ///
    /// A fixed 10-asset step worked for 50k-asset libraries but went silent
    /// for minutes on small ones (30 photos → only 3 announcements over the
    /// whole run; for a 30k library → 3000 announcements would spam VO). The
    /// step now scales with total: `max(1, total / 30)` — a 30-photo run
    /// announces every photo; a 30000-photo run announces every 1000.
    ///
    /// The cross-platform `AccessibilityNotification.Announcement(_:).post()`
    /// API is available on both iOS 17+ and macOS 14+.
    private func announceProgressIfNeeded(indexed: Int) {
        let total = max(1, indexer.total)
        let step = max(1, total / 30)
        let milestone = (indexed / step) * step
        guard milestone > 0, milestone != lastAnnounced else { return }
        lastAnnounced = milestone

        guard voiceOverActive else { return }

        let message = "Indexed \(indexed) of \(total) photos."
        AccessibilityNotification.Announcement(message).post()
    }

    /// Cross-platform "is VoiceOver currently listening" check.
    private var voiceOverActive: Bool {
        #if canImport(UIKit)
        return UIAccessibility.isVoiceOverRunning
        #elseif canImport(AppKit)
        return NSWorkspace.shared.isVoiceOverEnabled
        #else
        return false
        #endif
    }

    // MARK: - Icon pulse animation

    private func startPulse() {
        guard !reduceMotion else { return }
        withAnimation(
            .easeInOut(duration: 1.2)
            .repeatForever(autoreverses: true)
        ) {
            iconScale = 1.06
        }
    }
}

// MARK: - Preview stub (preview only, not in production)

private actor PreviewStubEmbedder: ImageEmbedding {
    nonisolated var embeddingDimension: Int { 512 }
    func embed(_ cgImage: CGImage) async throws -> [Float] { [] }
}
