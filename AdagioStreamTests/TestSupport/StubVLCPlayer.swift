#if os(iOS)
import Foundation
@testable import AdagioStream
@preconcurrency import VLCKitSPM

/// A VLC player that never opens anything: tests set what it reports. Shared by NeverPlayedStopTests and
/// CarPlayCallTests.
final class StubMedia: VLCMedia {
    var readBytes: Int32 = 0
    var playedAudioBuffers: Int32 = 0
    var stubDecodedAudio: Int32 = 1  // reproducer decodes 0 or 1 block, plays none
    // VLC 3 keeps the last stats snapshot after the input ends, so a download
    // that took over ~1 s still reports inputBitrate > 0 at .ended/.stopped.
    var stubInputBitrate: Float = 0
    override var statistics: VLCMedia.Stats {
        VLCMedia.Stats(
            readBytes: readBytes, inputBitrate: stubInputBitrate, demuxReadBytes: 0, demuxBitrate: 0,
            demuxCorrupted: 0, demuxDiscontinuity: 0, decodedVideo: 0, decodedAudio: stubDecodedAudio,
            displayedPictures: 0, lostPictures: 0, playedAudioBuffers: playedAudioBuffers, lostAudioBuffers: 0,
            sentPackets: 0, sentBytes: 0, sendBitrate: 0
        )
    }
}

final class StubPlayer: VLCMediaPlayer {
    var stubState: VLCMediaPlayerState = .stopped
    let stubMedia = StubMedia(url: URL(string: "http://127.0.0.1:9/stub")!)
    override var state: VLCMediaPlayerState { stubState }
    var stubTimeMs: Int32 = 0
    override var isPlaying: Bool { false }
    override var time: VLCTime {
        get { VLCTime(int: stubTimeMs) }
        set { _ = newValue }
    }
    override var media: VLCMedia? {
        get { stubMedia }
        set { _ = newValue }
    }
}
#endif
