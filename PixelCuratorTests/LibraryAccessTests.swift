import XCTest
@testable import PixelCurator

@MainActor
final class LibraryAccessTests: XCTestCase {

    private final class FakeStatusProvider: AuthorizationRefreshing {
        private(set) var authState: PhotoController.AuthState
        var systemStatus: PhotoController.AuthState
        private(set) var refreshCount = 0

        init(_ state: PhotoController.AuthState, systemStatus: PhotoController.AuthState) {
            self.authState = state
            self.systemStatus = systemStatus
        }

        func refreshAuthState() {
            refreshCount += 1
            authState = systemStatus
        }
    }

    func testBannerIsShownOnlyForLimitedAccess() {
        XCTAssertTrue(PhotoController.AuthState.limited.showsLimitedAccessBanner)
        for state: PhotoController.AuthState in [.unknown, .authorized, .denied, .restricted] {
            XCTAssertFalse(state.showsLimitedAccessBanner, "\(state)")
        }
    }

    func testActivationFlipsDeniedToAuthorizedAndRequestsReload() {
        let provider = FakeStatusProvider(.denied, systemStatus: .authorized)
        XCTAssertTrue(provider.revalidateAccess())
        XCTAssertEqual(provider.authState, .authorized)
    }

    func testUpgradeFromLimitedRequestsReload() {
        let provider = FakeStatusProvider(.limited, systemStatus: .authorized)
        XCTAssertTrue(provider.revalidateAccess())
    }

    func testUnchangedStatusDoesNotReload() {
        let provider = FakeStatusProvider(.authorized, systemStatus: .authorized)
        XCTAssertFalse(provider.revalidateAccess())
    }

    func testRevokedAccessUpdatesStateWithoutReload() {
        let provider = FakeStatusProvider(.authorized, systemStatus: .denied)
        XCTAssertFalse(provider.revalidateAccess())
        XCTAssertEqual(provider.authState, .denied)
    }

    func testUnknownStateIsLeftToTheInitialRequest() {
        let provider = FakeStatusProvider(.unknown, systemStatus: .authorized)
        XCTAssertFalse(provider.revalidateAccess())
        XCTAssertEqual(provider.refreshCount, 0)
    }
}
