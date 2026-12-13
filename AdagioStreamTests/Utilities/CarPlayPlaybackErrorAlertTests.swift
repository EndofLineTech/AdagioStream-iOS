// evf: decision logic for the CarPlay playback-error alert.
#if os(iOS)
import XCTest
@testable import AdagioStream

final class CarPlayPlaybackErrorAlertTests: XCTestCase {
    private func action(_ shown: String?, _ new: String?) -> CarPlayTemplateManager.PlaybackErrorAlertAction {
        CarPlayTemplateManager.playbackErrorAlertAction(shownError: shown, newError: new)
    }

    func testNewErrorWithNoAlertPresents() {
        XCTAssertEqual(action(nil, "Stream playback error"), .present("Stream playback error"))
    }

    func testSameErrorWhileShownDoesNotStack() {
        XCTAssertEqual(action("Stream playback error", "Stream playback error"), .none)
    }

    func testDifferentErrorWhileShownReplaces() {
        XCTAssertEqual(action("Stream playback error", "This stream couldn't be played."),
                       .present("This stream couldn't be played."))
    }

    func testErrorClearedWhileShownDismisses() {
        // AudioPlayerService clears `error` on every play start.
        XCTAssertEqual(action("Stream playback error", nil), .dismiss)
    }

    func testNoErrorNoAlertDoesNothing() {
        XCTAssertEqual(action(nil, nil), .none)
    }
}
#endif
