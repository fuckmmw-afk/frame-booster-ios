import AVFoundation
import SmoothCore
import VideoToolbox

struct SourceFrame { let buffer: CVPixelBuffer; let time: CMTime; var signature: FrameSignature? }

/// Подмена движка Apple: кадр залит яркостью, линейно взвешенной по фазе.
final class FrameEngine {
    let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var bytesPerFrame: Int { width * height * 3 / 2 }
    private let width: Int, height: Int
    private(set) var pairs = 0, busySeconds = 0.0, recycles = 0
    init(width: Int, height: Int, tenBit: Bool, quality: Bool, recycleEvery: Int) throws { self.width = width; self.height = height }
    static func describe(_ e: Error) -> String { "\(e)" }

    func prepare(_ image: CVPixelBuffer) throws -> CVPixelBuffer { try flat(width, height, luma(image)) }
    func interpolate(_ a: SourceFrame, _ b: SourceFrame, phases: [Float], times: [CMTime]) throws -> [CVPixelBuffer] {
        pairs += 1
        let la = luma(a.buffer), lb = luma(b.buffer)
        return try phases.map { try flat(width, height, la + (lb - la) * Double($0)) }
    }
}

func flat(_ w: Int, _ h: Int, _ y: Double) throws -> CVPixelBuffer {
    var out: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &out)
    let b = out!
    CVPixelBufferLockBaseAddress(b, [])
    memset(CVPixelBufferGetBaseAddressOfPlane(b, 0)!, Int32(y.rounded()), CVPixelBufferGetBytesPerRowOfPlane(b, 0) * h)
    memset(CVPixelBufferGetBaseAddressOfPlane(b, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * h / 2)
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}

func luma(_ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRowOfPlane(b, 0), h = CVPixelBufferGetHeight(b), w = CVPixelBufferGetWidth(b)
    var sum = 0, n = 0
    for y in stride(from: 8, to: h - 8, by: 16) { for x in stride(from: 8, to: w - 8, by: 16) { sum += Int(base[y * row + x]); n += 1 } }
    return Double(sum) / Double(n)
}
