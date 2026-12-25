// CarPlayReconnectResumeTests.swift
//
// Truth-table tests for beads_mobilemusic-cpr: the pure decision function
// behind the user-configurable CarPlay-reconnect resume feature.
//
// CarPlayTemplateManager.carPlayResumeDecision(...) is framework-free (no
// CarPlay/AVFoundation/ProviderManager types), so every combination of
// preference × target-resolution × already-playing × interruption and
// readiness is exercised here without a live CarPlay connection.
//
// Gated #if os(iOS) because CarPlayTemplateManager lives under CarPlay/,
// which is excluded from the tvOS target.

#if os(iOS)
import XCTest
@testable import AdagioStream

final class CarPlayReconnectResumeTests: XCTestCase {

    private typealias Decision = CarPlayTemplateManager

    // MARK: - Off: always skips regardless of every other input

    func testOffSkipsEvenWhenTargetExistsAndNothingElseBlocks() {
        let outcome = Decision.carPlayResumeDecision(
            preference: .off,
            targetExists: true,
            somethingAlreadyPlaying: false,
            interruptionInFlight: false
        )
        XCTAssertEqual(outcome, .skip)
    }

    func testOffSkipsRegardlessOfInterruptionOrPlayingState() {
        for somethingPlaying in [true, false] {
            for interrupted in [true, false] {
                let outcome = Decision.carPlayResumeDecision(
                    preference: .off,
                    targetExists: true,
                    somethingAlreadyPlaying: somethingPlaying,
                    interruptionInFlight: interrupted
                )
                XCTAssertEqual(outcome, .skip)
            }
        }
    }

    // MARK: - lastPlayed: exists / missing

    func testLastPlayedPlaysWhenTargetExistsAndNothingBlocks() {
        let outcome = Decision.carPlayResumeDecision(
            preference: .lastPlayed,
            targetExists: true,
            somethingAlreadyPlaying: false,
            interruptionInFlight: false
        )
        XCTAssertEqual(outcome, .play)
    }

    func testLastPlayedSkipsWhenTargetMissing() {
        // Acceptance criterion 4's "no error loop" applies to specific,
        // but lastPlayed must be equally silent if the last-played channel
        // disappeared (provider removed, channel deleted).
        let outcome = Decision.carPlayResumeDecision(
            preference: .lastPlayed,
            targetExists: false,
            somethingAlreadyPlaying: false,
            interruptionInFlight: false
        )
        XCTAssertEqual(outcome, .skip)
    }

    // MARK: - specific: exists / missing (acceptance criterion 4)

    func testSpecificPlaysWhenTargetExists() {
        let outcome = Decision.carPlayResumeDecision(
            preference: .specific,
            targetExists: true,
            somethingAlreadyPlaying: false,
            interruptionInFlight: false
        )
        XCTAssertEqual(outcome, .play)
    }

    func testSpecificSkipsSilentlyWhenTargetDeleted() {
        let outcome = Decision.carPlayResumeDecision(
            preference: .specific,
            targetExists: false,
            somethingAlreadyPlaying: false,
            interruptionInFlight: false
        )
        XCTAssertEqual(outcome, .skip)
    }

    // MARK: - Already playing: never stomp existing playback

    func testSkipsWhenSomethingAlreadyPlayingEvenIfTargetExists() {
        for preference: CarPlayReconnectResume in [.lastPlayed, .specific] {
            let outcome = Decision.carPlayResumeDecision(
                preference: preference,
                targetExists: true,
                somethingAlreadyPlaying: true,
                interruptionInFlight: false
            )
            XCTAssertEqual(outcome, .skip, "\(preference) should not stomp existing playback")
        }
    }

    // MARK: - Interruption gate (bug 46u): never play while interrupted

    func testSkipsWhileInterruptionInFlightEvenIfTargetExists() {
        for preference: CarPlayReconnectResume in [.lastPlayed, .specific] {
            let outcome = Decision.carPlayResumeDecision(
                preference: preference,
                targetExists: true,
                somethingAlreadyPlaying: false,
                interruptionInFlight: true
            )
            XCTAssertEqual(outcome, .skip, "\(preference) must respect the interruption gate")
        }
    }

    // MARK: - Full truth table sweep

    /// Every combination of the four axes. `.play` is the outcome for exactly
    /// one row per non-off preference: target exists, nothing already playing,
    /// no interruption. Every other combination must be `.skip`. The one
    /// attempt per connection is the caller's latch, made before any of this
    /// is known, so it is no input here (beads_mobilemusic-6f2p).
    func testFullTruthTable() {
        for preference: CarPlayReconnectResume in CarPlayReconnectResume.allCases {
            for targetExists in [true, false] {
                for somethingAlreadyPlaying in [true, false] {
                    for interruptionInFlight in [true, false] {
                        let outcome = Decision.carPlayResumeDecision(
                            preference: preference,
                            targetExists: targetExists,
                            somethingAlreadyPlaying: somethingAlreadyPlaying,
                            interruptionInFlight: interruptionInFlight
                        )
                        let expectedPlay = preference != .off
                            && targetExists
                            && !somethingAlreadyPlaying
                            && !interruptionInFlight
                        XCTAssertEqual(
                            outcome,
                            expectedPlay ? .play : .skip,
                            "preference=\(preference) targetExists=\(targetExists) "
                                + "somethingAlreadyPlaying=\(somethingAlreadyPlaying) "
                                + "interruptionInFlight=\(interruptionInFlight)"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Soon or not at all (beads_mobilemusic-6f2p, as Android wkco)

    func testABookEpisodeOrTrackWaitsOnlyForTheAccounts() {
        let records: [LastPlayedItem] = [
            .audiobook(id: "b"),
            .podcastEpisode(showId: "s", episodeId: "e"),
            .libraryTrack(id: "t", albumId: "a"),
        ]
        for record in records {
            let needsChannels = Decision.carPlayResumeNeedsChannels(
                preference: .lastPlayed, lastPlayed: record, hasStartupStation: false
            )
            XCTAssertFalse(needsChannels, "\(record)")
            XCTAssertEqual(
                Decision.carPlayResumeReadiness(
                    needsChannels: needsChannels, accountsLoaded: true, channelsLoaded: false, waited: .zero
                ),
                .ready,
                "\(record): the IPTV provider that never answers doesn't hold it up"
            )
            XCTAssertEqual(
                Decision.carPlayResumeReadiness(
                    needsChannels: needsChannels, accountsLoaded: false, channelsLoaded: true, waited: .zero
                ),
                .wait,
                "\(record): not before the accounts are read"
            )
        }
    }

    func testAChannelStillWaitsForTheChannels() {
        let channelTargets: [(CarPlayReconnectResume, LastPlayedItem?, Bool)] = [
            (.lastPlayed, .channel(id: "c", providerName: nil), false),
            (.lastPlayed, nil, false), // the old channel-only record
            (.specific, .audiobook(id: "b"), false),
            (.lastPlayed, .audiobook(id: "b"), true), // the startup station goes first
        ]
        for (preference, record, startup) in channelTargets {
            let needsChannels = Decision.carPlayResumeNeedsChannels(
                preference: preference, lastPlayed: record, hasStartupStation: startup
            )
            XCTAssertTrue(needsChannels, "\(preference) \(String(describing: record)) startup=\(startup)")
            XCTAssertEqual(
                Decision.carPlayResumeReadiness(
                    needsChannels: needsChannels, accountsLoaded: true, channelsLoaded: false, waited: .zero
                ),
                .wait
            )
            XCTAssertEqual(
                Decision.carPlayResumeReadiness(
                    needsChannels: needsChannels, accountsLoaded: true, channelsLoaded: true, waited: .seconds(19)
                ),
                .ready
            )
        }
    }

    func testNothingIsResumedFrom20SecondsOn() {
        let justInTime = Decision.carPlayResumeLimit - .milliseconds(1)
        for needsChannels in [true, false] {
            XCTAssertEqual(
                Decision.carPlayResumeReadiness(
                    needsChannels: needsChannels, accountsLoaded: true, channelsLoaded: true, waited: justInTime
                ),
                .ready
            )
            for loaded in [true, false] {
                XCTAssertEqual(
                    Decision.carPlayResumeReadiness(
                        needsChannels: needsChannels, accountsLoaded: loaded, channelsLoaded: loaded,
                        waited: Decision.carPlayResumeLimit
                    ),
                    .tooLate,
                    "needsChannels=\(needsChannels) loaded=\(loaded)"
                )
            }
        }
        XCTAssertEqual(Decision.carPlayResumeLimit, .seconds(20))
        XCTAssertTrue(Decision.isInCarPlayResumeTime(waited: justInTime))
        XCTAssertFalse(Decision.isInCarPlayResumeTime(waited: Decision.carPlayResumeLimit), "a late book or track lookup starts nothing")
    }

    // MARK: - At the decision and after the fetch (beads_mobilemusic-nr54)

    func testAChoicePauseOrStopDuringTheFetchStartsNothing() {
        // The listener's own book is still opening (nothing playing yet), or they
        // paused or stopped: the generation moved, so the resume starts nothing.
        XCTAssertFalse(Decision.carPlayResumeMayStart(
            generationBefore: 7, generationNow: 8,
            somethingPlaying: false, interrupted: false, connected: true, waited: .zero
        ))
    }

    func testAChoicePauseOrStopWhileWaitingForTheAccountsStartsNothing() {
        // generationBefore is the one at connect: a book picked during the wait
        // (still opening, so nothing plays yet) or a pause or stop then changed it.
        // Checked at the decision, so a channel, which needs no fetch, can't play over it.
        let atConnect = 3
        XCTAssertFalse(Decision.carPlayResumeMayStart(
            generationBefore: atConnect, generationNow: atConnect + 1,
            somethingPlaying: false, interrupted: false, connected: true, waited: .seconds(12)
        ))
        XCTAssertTrue(Decision.carPlayResumeMayStart(
            generationBefore: atConnect, generationNow: atConnect,
            somethingPlaying: false, interrupted: false, connected: true, waited: .seconds(12)
        ), "nobody did anything: the normal resume still starts")
    }

    func testTheResumeStartsOnlyIfNothingChangedDuringTheFetch() {
        func mayStart(playing: Bool = false, interrupted: Bool = false, connected: Bool = true,
                      waited: Duration = .zero) -> Bool {
            Decision.carPlayResumeMayStart(
                generationBefore: 7, generationNow: 7, somethingPlaying: playing,
                interrupted: interrupted, connected: connected, waited: waited
            )
        }
        XCTAssertTrue(mayStart())
        XCTAssertFalse(mayStart(playing: true))
        XCTAssertFalse(mayStart(interrupted: true), "a call that started during the fetch")
        XCTAssertFalse(mayStart(connected: false), "the car disconnected during the fetch")
        XCTAssertFalse(mayStart(waited: Decision.carPlayResumeLimit))
    }

    // MARK: - The startup station (parity-ejz, as Android #148)

    func testTheStartupStationDoesNotStartDuringACallOrRingtone() {
        XCTAssertFalse(Decision.startupStationMayStart(interrupted: true))
    }

    func testTheStartupStationStartsWhenNoCallIsOn() {
        XCTAssertTrue(Decision.startupStationMayStart(interrupted: false))
    }
}
#endif
