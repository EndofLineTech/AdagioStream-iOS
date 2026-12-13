import Foundation

/// Single source of truth for libVLC instance options. Every `VLCMediaPlayer`
/// is created with `VLCMediaPlayer(options: VLCPlayerOptions.make(...))`.
///
/// Instance-level (not per-media `:no-video`) because every creation site
/// already passes instance options (caching options must be instance-level;
/// per-media `addOptions` rejects them — see `retirePlayer(options:)`), so
/// these ride along everywhere. VLCPlayerOptionsTests fails the build if any
/// source constructs a `VLCMediaPlayer`/`VLCLibrary` outside this builder,
/// and plays an A/V fixture to prove no video frame is decoded.
///
/// AdagioStream is audio-only. Disabling video and sub-picture (subtitle)
/// decoding removes those decoder paths from the attack surface (gnm.4).
enum VLCPlayerOptions {
    static let audioOnly = ["--no-video", "--no-spu"]

    static func make(_ extra: [String] = []) -> [String] {
        audioOnly + extra
    }
}
