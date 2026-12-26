import Foundation
import XCTest
import SmoothCore

final class HLSTests: XCTestCase {
    let base = URL(string: "https://example.org/hls/index.M3U8?t=1")!
    func parse(_ body: String) throws -> HLS {
        try HLS.parse(Data(("#EXTM3U\r\n" + body).utf8), base: base)
    }
    func testVariant() throws {
        XCTAssertEqual(try VideoLink.parse(base.absoluteString), base)
        let plan = try parse("""
        #EXT-X-STREAM-INF:BANDWIDTH=400
        low.m3u8
        #EXT-X-STREAM-INF:CODECS="avc1,mp4a",BANDWIDTH=2100
        ../high.m3u8?t=a%2Bb
        """)
        guard case .variant(let url) = plan else { return XCTFail() }
        XCTAssertEqual(url.absoluteString, "https://example.org/high.m3u8?t=a%2Bb")
    }
    func testRecording() throws {
        let plan = try parse("""
        #EXT-X-MAP:URI="init.mp4?x=1,2"
        #EXTINF:4,
        a.m4s
        #EXTINF:4,
        /b.m4s
        #EXT-X-ENDLIST
        """)
        guard case .recording(let initial, let segments) = plan else { return XCTFail() }
        XCTAssertEqual(initial?.absoluteString, "https://example.org/hls/init.mp4?x=1,2")
        XCTAssertEqual(segments.map(\.path), ["/hls/a.m4s", "/b.m4s"])
    }
    func testRejectUnsupported() {
        let segment = "#EXTINF:10,\npart.ts\n"
        for prefix in ["#EXT-X-KEY:METHOD=AES-128,URI=\"key\"", "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES",
                       "#EXT-X-BYTERANGE:1024", "#EXT-X-DISCONTINUITY", "#EXT-X-MEDIA:TYPE=AUDIO,URI=\"a.m3u8\""] {
            XCTAssertThrowsError(try parse(prefix + "\n" + segment + "#EXT-X-ENDLIST"))
        }
        XCTAssertThrowsError(try parse(segment))
        XCTAssertThrowsError(try parse("#EXTINF:5,\nfile:///tmp/file.ts\n#EXT-X-ENDLIST"))
        XCTAssertThrowsError(try parse("#EXT-X-ENDLIST"))
    }
}
