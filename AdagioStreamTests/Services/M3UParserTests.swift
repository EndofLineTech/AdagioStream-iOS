import XCTest
@testable import AdagioStream

final class M3UParserTests: XCTestCase {

    func testParseValidM3UWithAllAttributes() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ch1" tvg-name="Channel One" tvg-logo="https://example.com/logo.png" group-title="News",Channel 1
        http://stream.example.com/live/1
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 1)
        let ch = channels[0]
        XCTAssertEqual(ch.id, "ch1")
        XCTAssertEqual(ch.name, "Channel 1")
        XCTAssertEqual(ch.streamURL.absoluteString, "http://stream.example.com/live/1")
        XCTAssertEqual(ch.logoURL?.absoluteString, "https://example.com/logo.png")
        XCTAssertEqual(ch.group, "News")
        XCTAssertEqual(ch.epgChannelID, "ch1")
    }

    func testParseMissingOptionalAttributes() {
        let content = """
        #EXTM3U
        #EXTINF:-1,My Channel
        http://stream.example.com/live/2
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 1)
        let ch = channels[0]
        XCTAssertEqual(ch.name, "My Channel")
        XCTAssertEqual(ch.group, "Uncategorized")
        XCTAssertNil(ch.logoURL)
        XCTAssertNil(ch.epgChannelID)
        // Generated from name and address
        XCTAssertFalse(ch.id.isEmpty)
    }

    func testSkipInvalidURLSchemes() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ch1",Good Channel
        http://stream.example.com/live/1
        #EXTINF:-1 tvg-id="ch2",Bad Channel
        ftp://files.example.com/stream
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].id, "ch1")
    }

    func testEmptyContentReturnsNoChannels() {
        XCTAssertTrue(M3UParser.parse(content: "").isEmpty)
        XCTAssertTrue(M3UParser.parse(content: "#EXTM3U\n").isEmpty)
    }

    func testEXTINFWithNoCommaFallsBackToTvgName() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-name="Fallback Name"
        http://stream.example.com/live/1
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].name, "Fallback Name")
    }

    func testMultipleChannels() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ch1" group-title="Music",Music FM
        http://stream.example.com/1
        #EXTINF:-1 tvg-id="ch2" group-title="News",News 24
        https://stream.example.com/2
        #EXTINF:-1 tvg-id="ch3" group-title="Music",Jazz Radio
        rtsp://stream.example.com/3
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 3)
        XCTAssertEqual(channels[0].name, "Music FM")
        XCTAssertEqual(channels[1].name, "News 24")
        XCTAssertEqual(channels[2].name, "Jazz Radio")
    }

    func testEmptyTvgIdGeneratesUniqueIDs() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-id="" tvg-name="" tvg-logo="https://example.com/a.png",Channel A
        http://stream.example.com/1
        #EXTINF:-1 tvg-id="" tvg-name="" tvg-logo="https://example.com/b.png",Channel B
        http://stream.example.com/2
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 2)
        XCTAssertEqual(channels[0].name, "Channel A")
        XCTAssertEqual(channels[1].name, "Channel B")
        XCTAssertNotEqual(channels[0].id, channels[1].id, "Channels with empty tvg-id should get unique IDs")
        XCTAssertNil(channels[0].epgChannelID)
        XCTAssertNil(channels[1].epgChannelID)
    }

    func testEXTGRPUsedForGroup() {
        let content = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ch1",Station One
        #EXTGRP:Radio
        http://stream.example.com/1
        #EXTINF:-1 tvg-id="ch2" group-title="Music",Station Two
        #EXTGRP:Radio
        http://stream.example.com/2
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 2)
        XCTAssertEqual(channels[0].group, "Radio", "EXTGRP should be used when group-title is missing")
        XCTAssertEqual(channels[1].group, "Music", "group-title attribute should take precedence over EXTGRP")
    }

    func testRTMPAndMMSSchemesAccepted() {
        let content = """
        #EXTM3U
        #EXTINF:-1,RTMP Stream
        rtmp://stream.example.com/live/1
        #EXTINF:-1,MMS Stream
        mms://stream.example.com/live/2
        """

        let channels = M3UParser.parse(content: content)

        XCTAssertEqual(channels.count, 2)
    }

    // MARK: - Stable IDs (beads_mobilemusic-m4bn)

    private let noIDs = """
        #EXTM3U
        #EXTINF:-1 tvg-name="Alpha HD",Alpha
        http://tv.example.com/live/alice/sesame/1.ts
        #EXTINF:-1 tvg-id="",Beta
        http://tv.example.com/live/alice/sesame/2.ts
        """

    func testChannelsWithoutTvgIDKeepTheirIDsAcrossLoads() {
        let first = M3UParser.parse(content: noIDs).map(\.id)
        let second = M3UParser.parse(content: noIDs).map(\.id)
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first).count, 2)
    }

    /// The old ID, kept in memory to move saved IDs (beads_mobilemusic-gyx9). Same rule as Android:
    /// `UUID.nameUUIDFromBytes("<tvg-name or title>|<url>")`. The expected values come from that function.
    func testOldIDsWithoutTvgIDMatchAndroid() {
        let ids = M3UParser.parse(content: noIDs).map(\.legacyID)
        XCTAssertEqual(ids, ["33e3be96-f039-3963-a10e-bd50ec74d245", "2fc5c77c-c623-3771-bc25-fab49968ec0d"])
    }

    func testOldIDMatchesTheSharedTestVector() {
        let content = "#EXTINF:-1 tvg-name=\" \",Radio One\nhttp://example.com/live/1.ts"
        let ids = M3UParser.parse(content: content).map(\.legacyID)
        XCTAssertEqual(ids, ["e6bef2a8-a143-30bf-8fe3-626ff1d65062"])
    }

    func testIDHoldsNoAddressOrLogin() {
        for id in M3UParser.parse(content: noIDs).map(\.id) {
            XCTAssertTrue(id.hasPrefix("m3u2-"), id)
            XCTAssertEqual(id.count, 37, id)
        }
    }

    func testRepeatedIDsAreCountedInPlaylistOrder() {
        let content = """
        #EXTINF:-1 tvg-id="espn",ESPN
        http://example.com/1
        #EXTINF:-1 tvg-id="espn",ESPN HD
        http://example.com/2
        #EXTINF:-1 tvg-id="espn",ESPN 4K
        http://example.com/3
        #EXTINF:-1,Same
        http://example.com/4
        #EXTINF:-1,Same
        http://example.com/4
        """
        let channels = M3UParser.parse(content: content)
        let ids = channels.map(\.id)
        XCTAssertEqual(Array(ids.prefix(3)), ["espn", "espn#2", "espn#3"])
        XCTAssertEqual(ids[4], ids[3] + "#2")
        XCTAssertEqual(channels[1].epgChannelID, "espn", "the guide still matches the real tvg-id")
    }

    /// A playlist's own "espn#2" may already be a favourite, so a counter never takes it.
    func testCounterNeverTakesAnIDFromThePlaylist() {
        let content = """
        #EXTINF:-1 tvg-id="espn",A
        http://example.com/1
        #EXTINF:-1 tvg-id="espn",B
        http://example.com/2
        #EXTINF:-1 tvg-id="espn#2",C
        http://example.com/3
        """
        let ids = M3UParser.parse(content: content).map(\.id)
        XCTAssertEqual(ids, ["espn", "espn#3", "espn#2"])
    }
}
