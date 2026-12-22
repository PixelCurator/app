import Photos
import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Auth-state routing

extension PhotoController.AuthState {
    var grantsLibraryAccess: Bool { self == .authorized || self == .limited }
    var showsLimitedAccessBanner: Bool { self == .limited }
}

/// The part of `PhotoController` needed to re-check authorization, so the
/// re-check can be tested with a fake status provider.
@MainActor
protocol AuthorizationRefreshing: AnyObject {
    var authState: PhotoController.AuthState { get }
    func refreshAuthState()
}

extension PhotoController: AuthorizationRefreshing {}

extension AuthorizationRefreshing {
    /// Re-reads the authorization status after the app became active again.
    ///
    /// `.unknown` is left alone: the initial request flow owns that state.
    ///
    /// - Returns: `true` if the status changed to one that grants access, so
    ///   the caller has to (re)load the library.
    func revalidateAccess() -> Bool {
        let previous = authState
        guard previous != .unknown else { return false }
        refreshAuthState()
        return authState != previous && authState.grantsLibraryAccess
    }
}

// MARK: - System Settings

enum PhotoPrivacySettings {
    @MainActor
    static func open() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}

// MARK: - Limited-access banner

/// Shown above the main UI while only a user-selected subset of the library is
/// visible. PhotoKit does not expose user albums in this mode.
struct LimitedAccessBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PixelCurator can only see the photos you selected. Albums aren't available with limited access — allow full access in Settings to sort into albums.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("limited-access-banner")
    }

    @ViewBuilder
    private var actions: some View {
        #if os(iOS)
        // The picker does not exist on macOS. `PhotoController`'s change
        // observer reloads the assets after the selection changes.
        Button("Manage selection") { presentLimitedLibraryPicker() }
            .accessibilityIdentifier("limited-access-manage-selection")
        #endif
        Button("Open Settings") { PhotoPrivacySettings.open() }
            .accessibilityIdentifier("limited-access-open-settings")
    }

    #if os(iOS)
    @MainActor
    private func presentLimitedLibraryPicker() {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var presenter = scene?.keyWindow?.rootViewController else { return }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
    }
    #endif
}
