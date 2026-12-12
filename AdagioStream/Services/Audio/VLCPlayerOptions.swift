import Foundation

/// Single source of truth for libVLC instance options. Every `VLCMediaPlayer`
/// is created with `VLCMediaPlayer(options: VLCPlayerOptions.make(...))`.
///
/// Instance-level (not per-media `:no-video`) because there is no option-less
/// creation path: `VLCMediaPlayer()` would init VLCKit's shared VLCLibrary
/// with defaults (see the "poisoning" notes in AudioPlayerService), so every
/// creation site passes options and gets these.
///
/// AdagioStream is audio-only. Disabling video and sub-picture (subtitle)
/// decoding removes those decoder paths from the attack surface (gnm.4).
enum VLCPlayerOptions {
    static let audioOnly = ["--no-video", "--no-spu"]

    static func make(_ extra: [String] = []) -> [String] {
        audioOnly + extra
    }
}
