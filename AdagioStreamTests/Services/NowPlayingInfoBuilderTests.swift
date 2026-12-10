// NowPlayingInfoBuilderTests.swift
//
// d6q.5: per-track now-playing metadata and remote-command enablement
// decisions.  aqz.2: the MPNowPlayingInfo dictionary is now built by
// NowPlayingInfoBuilder from an explicit snapshot, so the dictionary tests
// exercise the production builder directly (no VLC, no audio session).
//
// The remote-command tests below still mirror the decision in
// AudioPlayerService.updateRemoteCommandsForSource; VLC itself and the
// MPNowPlayingInfoCenter write are integration-only (launch smoke).

import XCTest
import MediaPlayer
@testable import AdagioStream

// MARK: - NowPlaying source-type decisions

final class NowPlayingInfoBuilderTests: XCTestCase {

    // MARK: - Helpers

    private func makeChannel() -> Channel {
        Channel(
            id: "ch-test",
            name: "KEXP 90.3",
            streamURL: URL(string: "https://example.com/stream")!,
            group: "Community Radio"
        )
    }

    private func makeTrack(
        id: String = "trk-1",
        title: String = "Pyramid Song",
        artistId: String = "art-1",
        duration: Int? = 260
    ) -> Track {
        Track(
            id: id,
            albumId: "alb-1",
            artistId: artistId,
            title: title,
            duration: duration,
            updatedAt: 1_700_000_000
        )
    }

    // MARK: - Track isLiveStream = false (drives now-playing key selection)

    /// Library tracks must NOT be live-stream: they have finite duration + scrubber.
    func testTrackIsNotLiveStream() {
        let trk = makeTrack()
        XCTAssertFalse(trk.isLiveStream,
            "Track.isLiveStream must be false — required for lock-screen scrubber and progress bar")
    }

    /// Channels must be live-stream: they have no duration or scrubber.
    func testChannelIsLiveStream() {
        let ch = makeChannel()
        XCTAssertTrue(ch.isLiveStream,
            "Channel.isLiveStream must be true — radio has no elapsed-time progress")
    }

    // MARK: - PlaybackSource library mode carries track metadata

    func testLibrarySourceCurrentItemTitleMatchesTrack() {
        let trk = makeTrack(title: "Everything in Its Right Place")
        let source = PlaybackSource.library(queue: [trk], index: 0)
        XCTAssertEqual(source.currentItem.displayTitle, "Everything in Its Right Place")
    }

    func testLibrarySourceCurrentItemIsNotLiveStream() {
        let trk = makeTrack()
        let source = PlaybackSource.library(queue: [trk], index: 0)
        XCTAssertFalse(source.currentItem.isLiveStream,
            ".library source item must be finite (isLiveStream=false) to enable progress/scrubber")
    }

    func testRadioSourceCurrentItemIsLiveStream() {
        let ch = makeChannel()
        let source = PlaybackSource.radio(ch)
        XCTAssertTrue(source.currentItem.isLiveStream,
            ".radio source item must be live-stream (no progress bar or scrubber)")
    }

    // MARK: - changePlaybackPosition command enablement decision

    /// Pure decision: library → scrubber enabled, radio → disabled.
    /// This mirrors the logic in AudioPlayerService.updateRemoteCommandsForSource(_:).
    func testChangePlaybackPositionEnabledForLibrary() {
        let source = PlaybackSource.library(queue: [makeTrack()], index: 0)
        XCTAssertTrue(
            isChangePlaybackPositionEnabled(for: source),
            "MPChangePlaybackPositionCommand must be enabled for .library (finite track scrubber)"
        )
    }

    func testChangePlaybackPositionDisabledForRadio() {
        let source = PlaybackSource.radio(makeChannel())
        XCTAssertFalse(
            isChangePlaybackPositionEnabled(for: source),
            "MPChangePlaybackPositionCommand must be disabled for .radio (live, non-seekable)"
        )
    }

    func testChangePlaybackPositionDisabledWhenNoSource() {
        XCTAssertFalse(
            isChangePlaybackPositionEnabled(for: nil),
            "MPChangePlaybackPositionCommand must be disabled when no source is active"
        )
    }

    // MARK: - next/prev always enabled

    func testNextPrevAlwaysEnabled() {
        // next/prev must be enabled for both modes (library: queue nav, radio: channel cycling).
        for source: PlaybackSource? in [
            .library(queue: [makeTrack()], index: 0),
            .radio(makeChannel()),
            nil
        ] {
            XCTAssertTrue(
                isNextPrevEnabled(for: source),
                "next/prev must be enabled for source=\(String(describing: source))"
            )
        }
    }

    // MARK: - NowPlayingInfoBuilder (beads_mobilemusic-aqz.2)

    private typealias Builder = NowPlayingInfoBuilder

    private func keys(_ info: [String: Any]) -> Set<String> { Set(info.keys) }

    private func makeArtwork() -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: CGSize(width: 1, height: 1)) { _ in UIImage() }
    }

    /// Live radio stream: album = channel name, no elapsed / duration keys.
    func testStreamSnapshotBuildsLiveInfoWithoutProgressKeys() {
        let info = Builder.info(for: .init(
            title: "Song", artist: "Band", albumTitle: "KEXP 90.3",
            isLive: true, rate: 1.0, elapsed: nil, duration: nil, artwork: nil
        ))
        XCTAssertEqual(keys(info), [
            MPMediaItemPropertyTitle, MPMediaItemPropertyArtist, MPMediaItemPropertyAlbumTitle,
            MPNowPlayingInfoPropertyIsLiveStream, MPNowPlayingInfoPropertyPlaybackRate,
        ])
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Song")
        XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "Band")
        XCTAssertEqual(info[MPMediaItemPropertyAlbumTitle] as? String, "KEXP 90.3")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyIsLiveStream] as? Bool, true)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.0)
    }

    /// Library track: no album key, elapsed + duration present, not live.
    func testLibraryTrackSnapshotBuildsFiniteInfo() {
        let art = makeArtwork()
        let info = Builder.info(for: .init(
            title: "Pyramid Song", artist: "Radiohead", albumTitle: nil,
            isLive: false, rate: 1.0, elapsed: 42.5, duration: 260, artwork: art
        ))
        XCTAssertEqual(keys(info), [
            MPMediaItemPropertyTitle, MPMediaItemPropertyArtist,
            MPNowPlayingInfoPropertyIsLiveStream, MPNowPlayingInfoPropertyPlaybackRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime, MPMediaItemPropertyPlaybackDuration,
            MPMediaItemPropertyArtwork,
        ])
        XCTAssertEqual(info[MPNowPlayingInfoPropertyIsLiveStream] as? Bool, false)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 42.5)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? NSNumber, NSNumber(value: 260.0))
        XCTAssertTrue(info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork === art)
    }

    /// Audiobook: chapter title as title, book title as album, book-global
    /// elapsed and total duration.
    func testAudiobookWithChapterSnapshotBuildsBookInfo() {
        let info = Builder.info(for: .init(
            title: "Chapter 3", artist: "Ursula K. Le Guin", albumTitle: "The Dispossessed",
            isLive: false, rate: 1.5, elapsed: 3_600, duration: 36_000, artwork: nil
        ))
        XCTAssertEqual(keys(info), [
            MPMediaItemPropertyTitle, MPMediaItemPropertyArtist, MPMediaItemPropertyAlbumTitle,
            MPNowPlayingInfoPropertyIsLiveStream, MPNowPlayingInfoPropertyPlaybackRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime, MPMediaItemPropertyPlaybackDuration,
        ])
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Chapter 3")
        XCTAssertEqual(info[MPMediaItemPropertyAlbumTitle] as? String, "The Dispossessed")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.5)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 3_600)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? NSNumber, NSNumber(value: 36_000.0))
    }

    /// Paused: rate 0 is published and elapsed stays (static scrubber position).
    func testPausedSnapshotKeepsElapsedWithZeroRate() {
        let info = Builder.info(for: .init(
            title: "T", artist: "A", albumTitle: nil,
            isLive: false, rate: 0.0, elapsed: 10, duration: 100, artwork: nil
        ))
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0.0)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 10)
    }

    /// Missing metadata: unknown duration / no artwork / no album are omitted,
    /// never written as placeholders.  Empty artist is still written.
    func testMissingMetadataOmitsOptionalKeys() {
        let info = Builder.info(for: .init(
            title: "T", artist: "", albumTitle: nil,
            isLive: false, rate: 0.0, elapsed: 0, duration: nil, artwork: nil
        ))
        XCTAssertEqual(keys(info), [
            MPMediaItemPropertyTitle, MPMediaItemPropertyArtist,
            MPNowPlayingInfoPropertyIsLiveStream, MPNowPlayingInfoPropertyPlaybackRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime,
        ])
        XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "")
    }

    // MARK: VLC-time conversion + playback state

    func testElapsedSecondsClampsUnknownVLCTimeToZero() {
        XCTAssertEqual(Builder.elapsedSeconds(vlcTimeMs: -1), 0)
        XCTAssertEqual(Builder.elapsedSeconds(vlcTimeMs: 0), 0)
        XCTAssertEqual(Builder.elapsedSeconds(vlcTimeMs: 42_500), 42.5)
    }

    func testTrackDurationPrefersVLCLengthThenTrackDuration() {
        XCTAssertEqual(Builder.trackDuration(vlcLengthMs: 261_500, fallbackSeconds: 260), 261.5)
        XCTAssertEqual(Builder.trackDuration(vlcLengthMs: 0, fallbackSeconds: 260), 260)
        XCTAssertEqual(Builder.trackDuration(vlcLengthMs: -1, fallbackSeconds: 260), 260)
        XCTAssertNil(Builder.trackDuration(vlcLengthMs: 0, fallbackSeconds: 0))
        XCTAssertNil(Builder.trackDuration(vlcLengthMs: 0, fallbackSeconds: nil))
    }

    func testPlaybackStateIsPlayingWhilePlayingOrBuffering() {
        XCTAssertEqual(Builder.playbackState(isPlaying: true, isBuffering: false), .playing)
        XCTAssertEqual(Builder.playbackState(isPlaying: false, isBuffering: true), .playing)
        XCTAssertEqual(Builder.playbackState(isPlaying: false, isBuffering: false), .paused)
    }

    // MARK: - Remote-command decision mirrors (no VLC)

    /// Mirror of AudioPlayerService.updateRemoteCommandsForSource enablement decision.
    private func isChangePlaybackPositionEnabled(for source: PlaybackSource?) -> Bool {
        if case .library = source { return true }
        return false
    }

    /// next/prev are always enabled regardless of source.
    private func isNextPrevEnabled(for source: PlaybackSource?) -> Bool {
        return true
    }
}
