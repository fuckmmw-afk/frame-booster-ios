import AVFoundation
import SmoothCore

// Исходник: 25 fps, 4 с, яркость растёт на 2 за кадр, звуковой сигнал начинается ровно на 2,0 с.
func makeSource(_ url: URL) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 368,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000]])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48_000, AVEncoderBitRateKey: 96_000])
    video.expectsMediaDataInRealTime = false; audio.expectsMediaDataInRealTime = false
    writer.add(video); writer.add(audio)
    guard writer.startWriting() else { throw writer.error! }
    writer.startSession(atSourceTime: .zero)
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    let t = Thread {
        for i in 0..<100 {
            while !video.isReadyForMoreMediaData { usleep(500) }
            adaptor.append(try! flat(640, 368, 30 + 2 * Double(i)), withPresentationTime: CMTime(value: CMTimeValue(i * 512), timescale: 12800))
        }
        video.markAsFinished()
    }
    t.start()
    for chunk in 0..<40 {
        while !audio.isReadyForMoreMediaData { usleep(500) }
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        pcm.frameLength = 4800
        for i in 0..<4800 {
            let n = chunk * 4800 + i
            pcm.floatChannelData![0][i] = n >= 96_000 ? 0.6 * sin(Float(n % 48) / 48 * 2 * .pi) : 0
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(chunk * 4800), timescale: 48_000), decodeTimeStamp: .invalid)
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: 4800, sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList)
        audio.append(sample!)
    }
    audio.markAsFinished()
    while !t.isFinished { try await Task.sleep(for: .milliseconds(5)) }
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error! }
}

var failures = 0
func check(_ ok: Bool, _ text: String) { print(ok ? "ok  " : "FAIL", text); if !ok { failures += 1 } }

// Сторож от зависаний конвейера.
Thread.detachNewThread { sleep(150); print("FAIL зависание"); exit(2) }

let source = try WorkFiles.new(name: "source.mov")
try await makeSource(source)
let video = try await SourceVideo.load(url: source, name: "source.mov")
print("источник:", video.width, video.height, video.fps, video.duration)
check(abs(video.fps - 25) < 0.01, "исходник 25 fps")

for fps in [120, 90, 60] {
    let out = try WorkFiles.new(name: "out\(fps).mov")
    let result = try await ClipConverter(source: video, start: 1, length: 2, options: ConvertOptions(fps: fps), output: out, onProgress: { _ in }).run()
    check(result.frames == fps * 2, "\(fps): кадров \(result.frames), ждали \(fps * 2)")
    check(abs(result.sourceStart - 1) < 0.001, "\(fps): начало \(result.sourceStart)")

    let asset = AVURLAsset(url: out)
    let track = try await asset.loadTracks(withMediaType: .video)[0]
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output); reader.startReading()
    var k = 0, worstLuma = 0.0, exact = true
    while let s = output.copyNextSampleBuffer() {
        guard let image = CMSampleBufferGetImageBuffer(s) else { continue }
        let time = CMSampleBufferGetPresentationTimeStamp(s)
        if CMTimeCompare(time, CMTime(value: CMTimeValue(k), timescale: CMTimeScale(fps))) != 0 { exact = false }
        // Последний исходный кадр отрезка держится до конца, дальше яркость не растёт.
        let expected = 30 + 2 * min(25 + Double(k) * 25 / Double(fps), 74)
        worstLuma = max(worstLuma, abs(luma(image) - expected))
        k += 1
    }
    check(k == fps * 2, "\(fps): в файле \(k) кадров")
    check(exact, "\(fps): метки времени ровно k/\(fps)")
    check(worstLuma <= 2.5, "\(fps): кадры на своих местах, отклонение яркости \(worstLuma)")

    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    check(audioTracks.count == 1, "\(fps): звук на месте")
    if let a = audioTracks.first {
        let format = try await a.load(.formatDescriptions)[0]
        check(CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC, "\(fps): AAC скопирован")
        let reader = try AVAssetReader(asset: asset)
        let pcm = AVAssetReaderTrackOutput(track: a, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(pcm); reader.startReading()
        var onset: Double?
        while onset == nil, let s = pcm.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
            var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count * 2, destination: &data)
            if let i = data.firstIndex(where: { abs(Int($0)) > 6000 }) {
                onset = CMSampleBufferGetPresentationTimeStamp(s).seconds + Double(i) / 48_000
            }
        }
        check(abs((onset ?? -1) - 1) < 0.015, "\(fps): сигнал на \(onset ?? -1) с, ждали 1,0")
    }
    let duration = try await asset.load(.duration).seconds
    check(abs(duration - 2) < 0.05, "\(fps): длительность \(duration)")
}

let out = try WorkFiles.new(name: "cancel.mov")
let converter = ClipConverter(source: video, start: 0, length: 4, options: ConvertOptions(), output: out, onProgress: { _ in })
Thread.detachNewThread { usleep(60_000); converter.cancel() }
do { _ = try await converter.run(); check(false, "отмена") } catch {
    check(error is CancellationError, "отмена без зависания: \(error)")
    check(!FileManager.default.fileExists(atPath: out.path), "недописанный файл удалён")
}
print(failures == 0 ? "PIPELINE OK" : "PIPELINE FAILED \(failures)")
exit(failures == 0 ? 0 : 1)
