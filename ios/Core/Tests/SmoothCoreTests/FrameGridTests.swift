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

    func testSegmentsEqualWholeRun() {
        // Любая нарезка на сегменты обязана дать те же слоты и фазы, что и проход целиком.
        let frames = (0..<500).map { Int64($0) * 1001 }, end: Int64 = 500 * 1001
        let whole = run(fps: 120, timescale: 24000, start: 777, frames: frames, end: end)
        var joined: [FrameGrid.Slot] = []
        while joined.count < whole.count {
            let first = Int64(joined.count), last = first + 331
            // Декодер начинает с запасом: первый кадр на пару штук раньше нужного.
            let from = max(0, Int(first * 24000 / 120 / 1001) - 3)
            var grid = FrameGrid(fps: 120)
            grid.begin(at: 777 + frames[from], timescale: 24000, origin: 777, firstIndex: first)
            var part: [FrameGrid.Slot] = []
            for f in frames[(from + 1)...] { part += grid.advance(to: 777 + f)! }
            part += grid.finish(end: 777 + end)
            joined += part.filter { $0.index < last }
        }
        XCTAssertEqual(joined, whole)
    }

    func testPipelinePlan() {
        let uhd = PipelinePlan(bytesPerFrame: 3840 * 2160 * 8, availableBytes: 6_900_000_000)
        XCTAssertLessThanOrEqual((uhd.outputFrames + uhd.sourceFrames) * 3840 * 2160 * 8, 1_000_000_000)
        let hd = PipelinePlan(bytesPerFrame: 1920 * 1080 * 8, availableBytes: 6_900_000_000)
        XCTAssertEqual(hd.outputFrames, 40)
        let tiny = PipelinePlan(bytesPerFrame: 3840 * 2160 * 8, availableBytes: 0)
        XCTAssertEqual(tiny.sourceFrames, 2); XCTAssertEqual(tiny.outputFrames, 6)
    }

    func testProcessingSize() {
        XCTAssertTrue(processingSize(width: 3840, height: 2160, shortSide: 1080) == (1920, 1080))
        XCTAssertTrue(processingSize(width: 3840, height: 1606, shortSide: 1080) == (2582, 1080))
        XCTAssertTrue(processingSize(width: 2160, height: 3840, shortSide: 1440) == (1440, 2560))
        XCTAssertTrue(processingSize(width: 1280, height: 720, shortSide: 1080) == (1280, 720))
        XCTAssertTrue(processingSize(width: 3840, height: 2160, shortSide: nil) == (3840, 2160))
    }

    func testSceneSignature() {
        func texture(_ dx: Int, _ gain: Int, _ base: Int) -> FrameSignature {
            FrameSignature(width: 640, height: 360) { x, y in base + ((x + dx) / 40 + y / 30) % 5 * gain }
        }
        let scene = texture(0, 20, 40)
        XCTAssertEqual(scene.difference(to: scene), 0, accuracy: 1e-6)
        XCTAssertLessThan(scene.difference(to: texture(6, 20, 40)), 0.3)     // панорама
        XCTAssertLessThan(scene.difference(to: texture(0, 20, 43)), 0.45)    // плавное осветление
        XCTAssertGreaterThan(scene.difference(to: texture(0, 7, 150)), 0.8)  // другая сцена
        // Тёмный фильм: разница в яркости мала, но склейка видна.
        XCTAssertGreaterThan(texture(0, 2, 18).difference(to: texture(0, 4, 40)), 0.6)
    }

    func testFrameRateDetection() {
        func times(_ fps: Double, _ n: Int = 240, from: Double = 0) -> [Double] { (0..<n).map { from + Double($0) / fps } }
        func rounded(_ t: [Double]) -> [Double] { t.map { ($0 * 1000).rounded() / 1000 } }
        for fps in [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60] {
            for t in [times(fps), rounded(times(fps, from: 61.37))] {
                let found = DetectedFrameRate(windows: [t, t.map { $0 + 100 }])!
                XCTAssertEqual(found.fps, fps, accuracy: 1e-6); XCTAssertFalse(found.isVariable)
            }
        }
        // Нестандартную частоту не подгоняем.
        XCTAssertEqual(DetectedFrameRate(windows: [times(17)])!.fps, 17, accuracy: 0.01)
        // Один выпавший кадр частоту не меняет.
        var gap = times(25); gap.remove(at: 100)
        XCTAssertEqual(DetectedFrameRate(windows: [gap])!, DetectedFrameRate(windows: [times(25)])!)
        // Запись экрана: каждый третий кадр пропущен.
        let screen = times(60).enumerated().filter { $0.offset % 3 != 2 }.map(\.element)
        XCTAssertTrue(DetectedFrameRate(windows: [screen])!.isVariable)
        XCTAssertNil(DetectedFrameRate(windows: [[0]]))
    }
}
