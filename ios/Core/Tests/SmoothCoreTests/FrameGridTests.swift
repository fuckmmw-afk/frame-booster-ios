import XCTest
@testable import SmoothCore

final class FrameGridTests: XCTestCase {
    private func run(fps: Int, timescale: Int32, start: Int64 = 0, frames: [Int64], end: Int64) -> [FrameGrid.Slot] {
        var grid = FrameGrid(fps: fps)
        grid.begin(at: start + frames[0], timescale: timescale)
        var all: [FrameGrid.Slot] = []
        for f in frames.dropFirst() { all += grid.advance(to: start + f) ?? [] }
        return all + grid.finish(end: start + end)
    }

    func test25to120Pattern() {
        // 5 исходных интервалов (0,2 с) = 24 выходных кадра, исходный только первый.
        var grid = FrameGrid(fps: 120)
        grid.begin(at: 0, timescale: 600)
        var counts: [Int] = [], slots: [FrameGrid.Slot] = []
        for i in 1...5 { let s = grid.advance(to: Int64(i) * 24)!; counts.append(s.count); slots += s }
        XCTAssertEqual(counts, [5, 5, 5, 5, 4])
        XCTAssertEqual(slots.count, 24)
        XCTAssertEqual(slots.filter { $0.content == .first }.map(\.index), [0])
        for s in slots.dropFirst() {
            guard case .blend(let p) = s.content else { return XCTFail("\(s)") }
            let expected = (Double(s.index) * 5 / 24).truncatingRemainder(dividingBy: 1)
            XCTAssertEqual(Double(p), expected, accuracy: 1e-6)
        }
    }

    func testTwoHoursHasNoDrift() {
        let n: Int64 = 25 * 7200
        let slots = run(fps: 120, timescale: 12800, start: 987_654, frames: (0..<n).map { $0 * 512 }, end: n * 512)
        XCTAssertEqual(slots.count, 120 * 7200)
        XCTAssertEqual(slots.last?.index, Int64(120 * 7200 - 1))
        for (i, s) in slots.enumerated() where s.index != Int64(i) { return XCTFail("дыра в сетке") }
        // Каждый 24-й слот обязан попадать точно в исходный кадр (кроме хвоста после последнего).
        for i in stride(from: 0, to: slots.count - 24, by: 24) where slots[i].content != .first {
            return XCTFail("дрейф на слоте \(i)")
        }
    }

    func testNTSCFilmTwoHours() {
        let n: Int64 = 172_800
        let slots = run(fps: 120, timescale: 24000, frames: (0..<n).map { $0 * 1001 }, end: n * 1001)
        // 172800·1001/24000 с · 120 = 864864
        XCTAssertEqual(slots.count, 864_864)
    }

    func testMillisecondTimestampsSnapToSource() {
        // Перепаковка из MKV округляет метки до 1 мс.
        let frames: [Int64] = [0, 33, 67, 100, 133, 167, 200]
        let slots = run(fps: 60, timescale: 1000, frames: frames, end: 233)
        XCTAssertEqual(slots.count, 14)
        XCTAssertEqual(slots[2].content, .first)   // 33,33 мс ≈ исходный кадр с меткой 33
    }

    func testDuplicateAndBackwardTimestampsAreSkipped() {
        var grid = FrameGrid(fps: 120)
        grid.begin(at: 100, timescale: 600)
        XCTAssertNil(grid.advance(to: 100))
        XCTAssertNotNil(grid.advance(to: 124))
        XCTAssertNil(grid.advance(to: 110))
        XCTAssertEqual(grid.nextIndex, 5)
    }

    func testTimescales() {
        for fps in [48, 50, 60, 75, 90, 100, 120, 144, 240] {
            let t = Int(FrameGrid.outputTimescale(fps: fps))
            XCTAssertEqual(t % 600, 0); XCTAssertEqual(t % fps, 0)
        }
        XCTAssertEqual(FrameGrid.outputTimescale(fps: 120), 600)
        XCTAssertEqual(FrameGrid.outputTimescale(fps: 90), 1800)
    }

    func testPipelinePlan() {
        let hd = PipelinePlan(width: 1920, height: 1080, tenBit: false, availableBytes: 6_000_000_000)
        XCTAssertEqual(hd.outputFrames, 60)
        let uhd = PipelinePlan(width: 3840, height: 2160, tenBit: true, availableBytes: 6_000_000_000)
        XCTAssertLessThanOrEqual((uhd.outputFrames + uhd.sourceFrames) * uhd.bytesPerFrame, 1_800_000_000)
        let tiny = PipelinePlan(width: 3840, height: 2160, tenBit: true, availableBytes: 0)
        XCTAssertEqual(tiny.sourceFrames, 2); XCTAssertEqual(tiny.outputFrames, 6)
    }
}
