import XCTest
import SmoothCore

final class VideoLinkTests: XCTestCase {
    func testPages() throws {
        for (link, problem) in [
            ("https://hd.kinopoisk.ru/film/405c5c901471046aa9f7fd9936fd344b?from_block=kp-button-online&playingContentId=405c5c901471046aa9f7fd9936fd344b&watch=", VideoLink.Problem.kinopoisk),
            ("https://m.youtube.com/watch?v=abc", .youtube), ("https://youtu.be/abc", .youtube),
            ("https://host.test/live.M3U8?t=1", .playlist), ("file:///tmp/a.mp4", .invalid),
            ("https://user:pass@host.test/movie", .invalid), ("http://host.test/movie", .invalid)
        ] {
            XCTAssertThrowsError(try VideoLink.parse(link)) { XCTAssertEqual($0 as? VideoLink.Problem, problem) }
        }
        let base = try VideoLink.parse(" https://notyoutube.com/path/film ")
        XCTAssertEqual(try VideoLink.parse("../a.mp4?sig=a%2Bb&n=2", relativeTo: base).absoluteString,
                       "https://notyoutube.com/a.mp4?sig=a%2Bb&n=2")
    }

    func testTypes() throws {
        XCTAssertEqual(try VideoLink.fileExtension(mime: "video/mp4", name: "download"), "mp4")
        XCTAssertEqual(try VideoLink.fileExtension(mime: "application/octet-stream", name: "a.MKV"), "mkv")
        XCTAssertThrowsError(try VideoLink.fileExtension(mime: "text/html", name: "a.mp4"))
        XCTAssertThrowsError(try VideoLink.fileExtension(mime: "application/vnd.apple.mpegurl", name: "a.mp4"))
    }
}
