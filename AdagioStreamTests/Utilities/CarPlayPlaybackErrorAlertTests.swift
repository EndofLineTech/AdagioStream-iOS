// evf: decision logic for the CarPlay playback-error alert.
#if os(iOS)
import Combine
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

    // MARK: - Pipeline (removeDuplicates / dropFirst / debounce)

    private let subject = CurrentValueSubject<String?, Never>(nil)
    private let scheduler = VirtualScheduler()
    private var received: [String?] = []
    private var cancellable: AnyCancellable?

    override func setUp() {
        cancellable = CarPlayTemplateManager.playbackErrorPipeline(subject, scheduler: scheduler)
            .sink { [unowned self] in self.received.append($0) }
    }

    func testReplayedInitialValueIsSkipped() {
        let stale = CurrentValueSubject<String?, Never>("Stale error")
        var out: [String?] = []
        let c = CarPlayTemplateManager.playbackErrorPipeline(stale, scheduler: scheduler).sink { out.append($0) }
        // VLC sitting in .error re-sets the same stale string every state tick.
        for _ in 0..<3 {
            stale.send("Stale error")
            scheduler.advance(by: 1)
        }
        scheduler.advance(by: 10)
        XCTAssertEqual(out, [])
        c.cancel()
    }

    func testQuickErrorThenClearInsideWindowNeverEmitsTheError() {
        subject.send("Stream playback error")
        scheduler.advance(by: 1.5)
        subject.send(nil)          // NetworkPathMonitor reconnect
        scheduler.advance(by: 10)
        XCTAssertFalse(received.contains("Stream playback error"))
        XCTAssertEqual(received, [nil])
    }

    func testSustainedErrorEmitsOnce() {
        subject.send("Stream playback error")
        scheduler.advance(by: 1)
        subject.send("Stream playback error")  // re-set: no timer restart
        scheduler.advance(by: 1.6)
        XCTAssertEqual(received, ["Stream playback error"])
        scheduler.advance(by: 10)
        XCTAssertEqual(received, ["Stream playback error"])
    }

    func testRepeatFailureAfterClearReEmits() {
        // finding 4: X, (OK tapped), retry → nil then X again must reach the sink.
        subject.send("Offline")
        scheduler.advance(by: 3)
        subject.send(nil)
        subject.send("Offline")
        scheduler.advance(by: 3)
        XCTAssertEqual(received, ["Offline", "Offline"])
    }
}

/// Minimal virtual-time scheduler (no CombineSchedulers dependency): actions run
/// only when `advance(by:)` moves `now` past their due time.
final class VirtualScheduler: Scheduler {
    typealias SchedulerTimeType = DispatchQueue.SchedulerTimeType
    typealias SchedulerOptions = Never

    private(set) var now = SchedulerTimeType(DispatchTime(uptimeNanoseconds: 1))
    let minimumTolerance: SchedulerTimeType.Stride = .zero
    private var pending: [(due: SchedulerTimeType, seq: Int, action: () -> Void)] = []
    private var seq = 0

    func schedule(options: Never?, _ action: @escaping () -> Void) {
        schedule(after: now, tolerance: .zero, options: nil, action)
    }

    func schedule(after date: SchedulerTimeType, tolerance: SchedulerTimeType.Stride,
                  options: Never?, _ action: @escaping () -> Void) {
        seq += 1
        pending.append((date, seq, action))
    }

    func schedule(after date: SchedulerTimeType, interval: SchedulerTimeType.Stride,
                  tolerance: SchedulerTimeType.Stride, options: Never?,
                  _ action: @escaping () -> Void) -> Cancellable {
        schedule(after: date, tolerance: tolerance, options: nil, action)
        return AnyCancellable {}  // ponytail: repeating timers unused by these tests
    }

    func advance(by seconds: Double) {
        let target = now.advanced(by: .seconds(seconds))
        while let next = pending.filter({ $0.due <= target }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) {
            pending.removeAll { $0.seq == next.seq }
            now = next.due
            next.action()
        }
        now = target
    }
}
#endif
