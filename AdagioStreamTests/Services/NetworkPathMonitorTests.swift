// NetworkPathMonitorTests.swift
//
// beads_mobilemusic-aqz.1: NetworkPathMonitor owns the path state and decides
// which path updates are reconnect-worthy transitions. Driven through an
// injected path source — no real NWPathMonitor / networking.

import Network
import XCTest
@testable import AdagioStream

@MainActor
final class NetworkPathMonitorTests: XCTestCase {

    private var deliver: ((NetworkPathMonitor.Snapshot) -> Void)!
    private var transitions: [String] = []
    private var monitor: NetworkPathMonitor!

    override func setUp() {
        super.setUp()
        transitions = []
        monitor = NetworkPathMonitor(source: { [unowned self] sink in self.deliver = sink })
        monitor.onTransition = { [unowned self] reason in self.transitions.append(reason) }
        monitor.start()
    }

    private func send(_ status: NWPath.Status, _ primary: NWInterface.InterfaceType?) {
        deliver(.init(status: status, primary: primary, isExpensive: false, isConstrained: false))
    }

    func testSummaryIsUnknownBeforeFirstUpdate() {
        XCTAssertEqual(monitor.summary, "unknown")
    }

    func testFirstUpdateRecordsStateWithoutTransition() {
        send(.satisfied, .wifi)
        XCTAssertEqual(transitions, [])
        XCTAssertEqual(monitor.summary, "satisfied via wifi")
    }

    func testNetworkComingBackIsATransition() {
        send(.unsatisfied, nil)
        send(.satisfied, .cellular)
        XCTAssertEqual(transitions, ["network came back (unsatisfied -> satisfied)"])
    }

    func testPrimaryInterfaceChangeWhileSatisfiedIsATransition() {
        send(.satisfied, .wifi)
        send(.satisfied, .cellular)
        XCTAssertEqual(transitions, ["primary interface changed (wifi -> cellular)"])
    }

    func testStatusRecoveryTakesPrecedenceOverInterfaceChangeInReason() {
        send(.requiresConnection, .wifi)
        send(.satisfied, .cellular)
        XCTAssertEqual(transitions, ["network came back (requiresConnection -> satisfied)"])
    }

    func testGoingOfflineIsNotATransition() {
        send(.satisfied, .wifi)
        send(.unsatisfied, nil)
        XCTAssertEqual(transitions, [])
        XCTAssertEqual(monitor.changes, 1)
        XCTAssertEqual(monitor.summary, "unsatisfied via none")
    }

    func testSameInterfaceRepeatIsNotATransition() {
        send(.satisfied, .wifi)
        send(.satisfied, .wifi)
        XCTAssertEqual(transitions, [])
        XCTAssertEqual(monitor.changes, 0)
    }

    func testInterfaceAppearingFromNoneIsNotATransition() {
        // previousPrimary == nil must not count as an interface change.
        send(.satisfied, nil)
        send(.satisfied, .wifi)
        XCTAssertEqual(transitions, [])
    }

    func testInterfaceChangeWhileNotSatisfiedIsNotATransition() {
        send(.requiresConnection, .wifi)
        send(.requiresConnection, .cellular)
        XCTAssertEqual(transitions, [])
    }

    func testInterfaceDisappearingIsNotATransition() {
        // primary == nil must not count as an interface change.
        send(.satisfied, .wifi)
        send(.satisfied, nil)
        XCTAssertEqual(transitions, [])
    }

    func testStateUpdatesEvenWhenNotATransition() {
        send(.satisfied, .wifi)
        send(.unsatisfied, nil)
        send(.satisfied, .wifi)
        // Offline then back: the second satisfied counts as recovery, which
        // only works if the unsatisfied update was recorded.
        XCTAssertEqual(transitions, ["network came back (unsatisfied -> satisfied)"])
    }
}
