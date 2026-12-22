import SwiftUI
import Photos
#if canImport(AppKit)
import AppKit
#endif

struct ContentView: View {
    @Environment(PhotoController.self) private var library
    @Environment(AlbumManager.self) private var albums
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch library.authState {
            case .unknown:
                ProgressView("Checking photo access…")
                    .transition(.opacity)
                    .task {
                        library.refreshAuthState()
                        if library.authState == .unknown {
                            await library.requestAccess()
                        } else if library.authState == .authorized || library.authState == .limited {
                            library.loadAssets()
                            albums.loadAlbums()
                        }
                    }

            case .authorized, .limited:
                // The VStack is unconditional so RootTabView keeps its
                // identity when the status moves between limited and full.
                VStack(spacing: 0) {
                    if library.authState.showsLimitedAccessBanner {
                        LimitedAccessBanner()
                    }
                    RootTabView()
                }
                .transition(.opacity)
                .task { albums.loadAlbums() }

            case .denied, .restricted:
                AccessDeniedView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: library.authState == .authorized || library.authState == .limited)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revalidateAccess() }
        }
        #if os(macOS)
        // Returning from System Settings activates the app; `scenePhase`
        // alone does not reliably report that on macOS.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            revalidateAccess()
        }
        #endif
    }

    /// Picks up a permission change made in Settings without an app restart.
    private func revalidateAccess() {
        guard library.revalidateAccess() else { return }
        library.loadAssets()
        albums.loadAlbums()
    }
}

private struct AccessDeniedView: View {
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Photo Access Needed")
                .font(.title2.bold())
            Text("PixelCurator needs access to your photo library to suggest and apply album assignments. Enable it in Settings → Privacy → Photos.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button {
                PhotoPrivacySettings.open()
            } label: {
                Text("Open Settings")
                    .frame(maxWidth: 240, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("access-denied-open-settings")
        }
        .padding()
    }
}
