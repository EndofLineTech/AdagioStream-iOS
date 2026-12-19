import Foundation

// What our own capture needs to know about a live stream's bytes: can they be
// cut and replayed, where does a frame start, what does a playlist say. Pure.
// Everything here parses untrusted server data, so sizes and numbers are bounded.
// The HLS and frame rules are the same as Android's (time-shift-buffer.md §8).

/// The formats we can store and cut anywhere: MPEG audio, AAC in ADTS, MPEG-TS.
enum StreamFormat: Equatable {
    case mpegAudio, adts, transportStream

    private static let packet = 188

    /// libVLC's name for the demuxer.
    var demuxer: String {
        switch self {
        case .mpegAudio: return "mp3"
        case .adts: return "m4a"
        case .transportStream: return "ts"
        }
    }

    /// The first byte a demuxer can start from: an MPEG-TS packet, or an
    /// MPEG audio/ADTS frame confirmed by the two headers after it.
    /// nil = none found, so not a format we can cut.
    static func firstFrame(in bytes: [UInt8]) -> (offset: Int, format: StreamFormat)? {
        for i in 0..<min(packet, bytes.count) where i + 2 * packet < bytes.count {
            if (0..<3).allSatisfy({ bytes[i + $0 * packet] == 0x47 }) { return (i, .transportStream) }
        }
        for i in 0..<max(bytes.count - 6, 0) where bytes[i] == 0xFF {
            let second = i + frameLength(bytes, i)
            guard second > i, isSameStream(bytes, i, second) else { continue }
            let third = second + frameLength(bytes, second)
            guard third > second, isSameStream(bytes, i, third), frameLength(bytes, third) > 0 else { continue }
            return (i, bytes[i + 1] & 0xF6 == 0xF0 ? .adts : .mpegAudio)
        }
        return nil
    }

    /// True when no amount of further data would make this a format we can cut,
    /// so the player can have the URL without waiting.
    static func isRefused(mimeType: String?, head: [UInt8]) -> Bool {
        let mime = mimeType?.lowercased() ?? ""
        let refused = ["scpls", "dash+xml", "ogg", "opus", "flac", "mp4", "m4a", "webm", "matroska", "wav", "text/html", "json"]
        if refused.contains(where: mime.contains) { return true }
        let magics = ["[pla", "OggS", "fLaC", "RIFF", "FLV", "<", "\u{1A}E"].map { Array($0.utf8) }
        if magics.contains(where: head.starts(with:)) { return true }
        return head.count >= 8 && Array(head[4..<8]) == Array("ftyp".utf8)
    }

    /// Same sync, version and layer. The last bit only says if a CRC follows.
    private static func isSameStream(_ bytes: [UInt8], _ a: Int, _ b: Int) -> Bool {
        b + 1 < bytes.count && bytes[a] == bytes[b] && (bytes[a + 1] ^ bytes[b + 1]) & 0xFE == 0
    }

    /// Byte length of the frame whose header is at `i`, 0 = not a header.
    private static func frameLength(_ bytes: [UInt8], _ i: Int) -> Int {
        guard i + 6 <= bytes.count else { return 0 }
        func b(_ n: Int) -> Int { Int(bytes[i + n]) }
        guard b(0) == 0xFF, b(1) & 0xE0 == 0xE0 else { return 0 }
        if b(1) & 0xF6 == 0xF0 {  // ADTS: 12-bit sync, layer 00
            guard b(2) >> 2 & 0xF <= 12 else { return 0 }
            let length = (b(3) & 3) << 11 | b(4) << 3 | b(5) >> 5
            return length > 7 ? length : 0
        }
        let version = b(1) >> 3 & 3  // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5
        let layer = 4 - (b(1) >> 1 & 3)
        let rateIndex = b(2) >> 2 & 3, bitrateIndex = b(2) >> 4
        guard version != 1, layer != 4, rateIndex != 3, (1...14).contains(bitrateIndex) else { return 0 }
        let isMPEG1 = version == 3
        var table = layer - 1
        if !isMPEG1 { table = layer == 1 ? 3 : 4 }
        let bitrate: Int = bitrates[table][bitrateIndex - 1]
        var rate: Int = sampleRates[rateIndex]
        if version == 2 { rate /= 2 }
        if version == 0 { rate /= 4 }
        let padding = b(2) >> 1 & 1
        if layer == 1 { return (12_000 * bitrate / rate + padding) * 4 }
        let factor: Int = layer == 3 && !isMPEG1 ? 72_000 : 144_000
        return factor * bitrate / rate + padding
    }

    private static let sampleRates = [44_100, 48_000, 32_000]

    /// kbps by header index 1...14: MPEG-1 layers I, II, III, then MPEG-2/2.5
    /// layer I and layers II/III.
    private static let bitrates: [[Int]] = [
        [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
        [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
        [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
        [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
        [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    ]
}

/// The subset of HLS needed to store a live stream's segments back to back.
enum HLSPlaylist: Equatable {
    struct Segment: Equatable {
        let uri: String
        let duration: TimeInterval
        /// The broadcast's timestamps restart here.
        var discontinuity = false
    }

    struct Media: Equatable {
        var firstSequence = 0
        var target: TimeInterval
        var segments: [Segment]
        var ended = false

        /// The media sequence to fetch next, given the one after the last
        /// fetched (nil = none yet). Starts three segments from the end, where
        /// HLS players sit, and rejoins there after a server restart. A step
        /// back by no more than the playlist's length is a server that lags
        /// behind another one, i.e. nothing new, unless it lasts (`stalled`).
        func nextSequence(after next: Int?, stalled: Bool = false) -> Int {
            let end = firstSequence + segments.count
            guard let next, next <= end || (!stalled && next - end <= segments.count) else { return max(firstSequence, end - 3) }
            return max(firstSequence, next)
        }
    }

    /// One variant only: the playlist to follow.
    case variant(uri: String)
    case media(Media)
    /// libVLC plays it as today: several quality levels (it keeps switching
    /// between them), encrypted, fMP4 or byte-range segments, or not HLS.
    case direct

    init(_ text: String) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func tag(_ name: String) -> String? {
            lines.first { $0.hasPrefix(name + ":") }.map { String($0.dropFirst(name.count + 1)) }
        }

        let variants = lines.indices.filter { lines[$0].hasPrefix("#EXT-X-STREAM-INF:") }
        if let first = variants.first {
            // A separate audio rendition has the sound the one variant lacks.
            let audio = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO") && $0.contains("URI=\"") }
            let rendition = (audio.first { $0.contains("DEFAULT=YES") } ?? audio.first)
                .map { String($0.components(separatedBy: "URI=\"")[1].prefix { $0 != "\"" }) }
            guard variants.count == 1, let uri = rendition ?? lines[first...].first(where: { !$0.hasPrefix("#") }) else {
                self = .direct
                return
            }
            self = .variant(uri: uri)
            return
        }

        let encrypted = lines.contains { $0.hasPrefix("#EXT-X-KEY:") && !$0.contains("METHOD=NONE") }
        guard let target = tag("#EXT-X-TARGETDURATION").flatMap(Double.init), target > 0, target <= 120,
              !encrypted, tag("#EXT-X-MAP") == nil, tag("#EXT-X-BYTERANGE") == nil else {
            self = .direct
            return
        }
        var media = Media(target: target, segments: [])
        // Bounded, so adding the segment count can't overflow.
        media.firstSequence = tag("#EXT-X-MEDIA-SEQUENCE").flatMap { Int($0) }.map { min(max($0, 0), 1 << 53) } ?? 0
        media.ended = lines.contains("#EXT-X-ENDLIST")
        var duration: TimeInterval = 0, discontinuity = false
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                let value = Double(line.dropFirst(8).prefix { $0 != "," }) ?? 0
                duration = value.isFinite ? min(max(value, 0), 120) : 0
            } else if line == "#EXT-X-DISCONTINUITY" {
                discontinuity = true
            } else if !line.hasPrefix("#") {
                media.segments.append(Segment(uri: line, duration: duration, discontinuity: discontinuity))
                discontinuity = false
            }
        }
        self = .media(media)
    }
}

/// Takes the in-band titles out of an Icecast/Shoutcast body: after every
/// `interval` bytes of audio comes a length byte (×16) and that much text.
struct ICYFilter {
    let interval: Int
    private var audioLeft: Int
    private var textLeft = 0
    private var text: [UInt8] = []

    init?(interval: Int?) {
        guard let interval, interval > 0 else { return nil }
        self.interval = interval
        audioLeft = interval
    }

    mutating func audio(from data: Data, onTitle: (String) -> Void) -> Data {
        var audio = Data(capacity: data.count)
        var rest = data[...]
        while let next = rest.first {
            if audioLeft > 0 {
                audio.append(rest.prefix(audioLeft))
                let taken = min(audioLeft, rest.count)
                audioLeft -= taken
                rest = rest.dropFirst(taken)
                continue
            }
            if textLeft == 0 {
                textLeft = Int(next) * 16
                rest = rest.dropFirst()
            } else {
                text.append(contentsOf: rest.prefix(textLeft))
                let taken = min(textLeft, rest.count)
                textLeft -= taken
                rest = rest.dropFirst(taken)
                if textLeft == 0 {
                    if let title = Self.streamTitle(in: text) { onTitle(title) }
                    text = []
                }
            }
            if textLeft == 0 { audioLeft = interval }
        }
        return audio
    }

    /// `StreamTitle='Artist - Song';StreamUrl='…';` → `Artist - Song`.
    static func streamTitle(in bytes: [UInt8]) -> String? {
        let bytes = bytes.prefix { $0 != 0 }
        guard let text = String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1),
              let start = text.range(of: "StreamTitle=") else { return nil }
        let value = text[start.upperBound...]
        guard let quote = value.first, quote == "'" || quote == "\"" else { return nil }
        let body = value.dropFirst()
        // Titles may hold the quote themselves, so end at quote + semicolon.
        let end = body.range(of: "\(quote);")?.lowerBound ?? body.lastIndex(of: quote) ?? body.endIndex
        return String(body[..<end])
    }
}

/// The header block of a pre-HTTP `ICY 200 OK` reply, which URLSession hands
/// over as body data.
struct ICYReply {
    let status: Int
    let headers: [String: String]
    /// Where the audio starts.
    let bodyOffset: Int

    static let magic = Array("ICY ".utf8)
    static let maxHeader = 16_384

    /// nil until the whole header block has arrived.
    init?(_ bytes: [UInt8]) {
        guard bytes.starts(with: Self.magic) else { return nil }
        let end = Array("\r\n\r\n".utf8)
        guard let stop = (0..<max(bytes.count - 3, 0)).first(where: { bytes[$0] == 13 && Array(bytes[$0..<$0 + 4]) == end }),
              let text = String(bytes: bytes[..<stop], encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        status = lines[0].split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        headers = Dictionary(lines.dropFirst().compactMap { line in
            line.firstIndex(of: ":").map {
                (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces))
            }
        }, uniquingKeysWith: { first, _ in first })
        bodyOffset = stop + 4
    }
}
