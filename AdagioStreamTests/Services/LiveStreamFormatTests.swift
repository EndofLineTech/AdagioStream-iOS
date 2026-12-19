import XCTest
@testable import AdagioStream

/// What our capture reads out of untrusted bytes. Same cases as Android where
/// the rules are shared.
final class LiveStreamFormatTests: XCTestCase {
    /// 128 kbps, 44.1 kHz MPEG-1 layer III: 417 bytes a frame.
    private func mp3(_ count: Int) -> [UInt8] {
        (0..<count).flatMap { _ in [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0x55, count: 413) }
    }

    private func adts(_ count: Int, length: Int = 300) -> [UInt8] {
        let header: [UInt8] = [0xFF, 0xF1, 0x50, 0x80 | UInt8(length >> 11), UInt8(length >> 3 & 0xFF), UInt8(length & 7) << 5 | 0x1F, 0xFC]
        return (0..<count).flatMap { _ in header + [UInt8](repeating: 0x11, count: length - 7) }
    }

    private func ts(_ count: Int) -> [UInt8] { (0..<count).flatMap { _ in [0x47] + [UInt8](repeating: 0, count: 187) } }

    func testFindsTheFirstWholeFrame() {
        let junk: [UInt8] = [1, 2, 0xFF, 0xFB, 3]
        for (bytes, format) in [(mp3(4), StreamFormat.mpegAudio), (adts(4), .adts), (ts(4), .transportStream)] {
            XCTAssertEqual(StreamFormat.firstFrame(in: bytes)?.offset, 0)
            XCTAssertEqual(StreamFormat.firstFrame(in: bytes)?.format, format)
            XCTAssertEqual(StreamFormat.firstFrame(in: junk + bytes)?.offset, 5, "a live join starts mid-frame")
        }
        XCTAssertNil(StreamFormat.firstFrame(in: mp3(1)), "one header proves nothing")
        XCTAssertNil(StreamFormat.firstFrame(in: [UInt8](repeating: 0xFF, count: 5000)))
        XCTAssertNil(StreamFormat.firstFrame(in: []))
    }

    func testRefusedFormats() {
        for head in ["OggS", "fLaC", "RIFF", "<html>", "[playlist]", "\0\0\0\u{18}ftypisom"] {
            XCTAssertTrue(StreamFormat.isRefused(mimeType: nil, head: Array(head.utf8)), head)
        }
        XCTAssertTrue(StreamFormat.isRefused(mimeType: "application/ogg", head: []))
        XCTAssertFalse(StreamFormat.isRefused(mimeType: "audio/mpeg", head: mp3(1)))
        XCTAssertFalse(StreamFormat.isRefused(mimeType: "application/octet-stream", head: [0x12, 0x34]))
    }

    // MARK: HLS

    private let live = """
    #EXTM3U
    #EXT-X-TARGETDURATION:6
    #EXT-X-MEDIA-SEQUENCE:100
    #EXTINF:5.5,
    a.ts
    #EXTINF:6,title
    b.ts
    #EXT-X-DISCONTINUITY
    #EXTINF:6,
    c.ts
    #EXTINF:6,
    d.ts
    """

    func testMediaPlaylist() {
        guard case .media(let media) = HLSPlaylist(live) else { return XCTFail("not media") }
        XCTAssertEqual(media.firstSequence, 100)
        XCTAssertEqual(media.target, 6)
        XCTAssertEqual(media.segments.map(\.uri), ["a.ts", "b.ts", "c.ts", "d.ts"])
        XCTAssertEqual(media.segments.map(\.discontinuity), [false, false, true, false])
        XCTAssertFalse(media.ended)
        XCTAssertEqual(media.nextSequence(after: nil), 101, "three segments from the end")
        XCTAssertEqual(media.nextSequence(after: 103), 103)
        XCTAssertEqual(media.nextSequence(after: 104), 104, "nothing new yet")
        XCTAssertEqual(media.nextSequence(after: 50), 100, "missed some")
        XCTAssertEqual(media.nextSequence(after: 900), 101, "the server restarted")
        XCTAssertEqual(media.nextSequence(after: 108), 108, "another server of the station, a little behind: nothing new")
        XCTAssertEqual(media.nextSequence(after: 109), 101, "further back than the playlist is long")
        XCTAssertEqual(media.nextSequence(after: 105, stalled: true), 101, "it stayed behind, so it did restart")
        XCTAssertEqual(media.nextSequence(after: 104, stalled: true), 104, "only stalled")
    }

    func testOnlyOneQualityLevelIsFollowed() {
        let variant = "#EXT-X-STREAM-INF:BANDWIDTH=128000\nlow.m3u8\n"
        XCTAssertEqual(HLSPlaylist("#EXTM3U\n" + variant), .variant(uri: "low.m3u8"))
        XCTAssertEqual(HLSPlaylist("#EXTM3U\n" + variant + variant), .direct, "libVLC keeps switching quality (PO)")
        XCTAssertEqual(HLSPlaylist("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI=\"audio.m3u8\"\n" + variant), .variant(uri: "audio.m3u8"))
    }

    func testPlaylistsWeCannotStoreGoDirect() {
        for tag in ["#EXT-X-KEY:METHOD=AES-128,URI=\"k\"", "#EXT-X-MAP:URI=\"init.mp4\"", "#EXT-X-BYTERANGE:100@0"] {
            XCTAssertEqual(HLSPlaylist(live + "\n" + tag), .direct, tag)
        }
        XCTAssertEqual(HLSPlaylist("#EXTM3U\n#EXTINF:-1,Station\nhttp://example.com/"), .direct, "plain M3U")
        XCTAssertNotEqual(HLSPlaylist(live + "\n#EXT-X-KEY:METHOD=NONE"), .direct)
    }

    /// None of these may trap.
    func testHostileNumbers() {
        for number in ["nan", "inf", "-1", "1e999", "99999999999999999999", "9223372036854775807", ""] {
            guard case .media(let media) = HLSPlaylist(live.replacingOccurrences(of: "100", with: number).replacingOccurrences(of: "5.5", with: number)) else { continue }
            _ = media.nextSequence(after: nil)
            _ = media.nextSequence(after: 5)
            XCTAssertTrue(media.segments[0].duration.isFinite)
            XCTAssertEqual(HLSPlaylist(live.replacingOccurrences(of: "DURATION:6", with: "DURATION:\(number)")), .direct, number)
        }
    }

    // MARK: ICY

    func testTitlesAreTakenOutAtEveryChunkSize() {
        let title = Array("StreamTitle='It's A - Song';StreamUrl='';".utf8)
        let padded = title + [UInt8](repeating: 0, count: 48 - title.count)
        let body = Data([1, 1, 1, 1, 3] + padded + [2, 2, 2, 2, 0, 3, 3, 3, 3])
        for size in 1...body.count {
            var filter = ICYFilter(interval: 4)!, audio = Data(), titles: [String] = []
            for start in stride(from: 0, to: body.count, by: size) {
                audio += filter.audio(from: body[start..<min(start + size, body.count)]) { titles.append($0) }
            }
            XCTAssertEqual(audio, Data([1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3]), "chunks of \(size)")
            XCTAssertEqual(titles, ["It's A - Song"])
        }
        XCTAssertNil(ICYFilter(interval: 0))
        XCTAssertNil(ICYFilter(interval: -5))
    }

    func testICYReply() throws {
        let text = "ICY 200 OK\r\nicy-name: X\r\nIcy-MetaInt: 8192\r\n\r\n"
        XCTAssertNil(ICYReply(Array(text.utf8.dropLast())), "incomplete")
        let reply = try XCTUnwrap(ICYReply(Array(text.utf8) + [1, 2]))
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["icy-metaint"], "8192")
        XCTAssertEqual(reply.bodyOffset, text.utf8.count)
        XCTAssertEqual(ICYReply(Array("ICY 401 Unauthorized\r\n\r\n".utf8))?.status, 401)
    }
}
