import AVFoundation
import SmoothCore

// Исходник: 25 fps, 4 с, яркость растёт на 2 за кадр, звуковой сигнал начинается ровно на 2,0 с.
func makeSource(_ url: URL, luma: @escaping @Sendable (Int) -> Double = { 30 + 2 * Double($0) }) async throws {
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
            adaptor.append(try! flat(640, 368, luma(i)), withPresentationTime: CMTime(value: CMTimeValue(i * 512), timescale: 12800))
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
Thread.detachNewThread { sleep(240); print("FAIL зависание"); exit(2) }

let source = try WorkFiles.new(name: "source.mov")
try await makeSource(source)
check(mp_has_video(source.path) == 1, "в исходнике есть видео")
let audioOnlyURL = source.deletingLastPathComponent().appendingPathComponent("audio.m4a")
let audioOnly = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A)!
try await audioOnly.export(to: audioOnlyURL, as: .m4a)
check(mp_has_video(audioOnlyURL.path) == 0, "файл без видеодорожки отклонён")
try FileManager.default.removeItem(at: audioOnlyURL)
let video = try await SourceVideo.load(url: source, name: "source.mov")
print("источник:", video.width, video.height, video.fps, video.duration)
check(video.fps == 25 && !video.isVariableRate, "частота определена: \(video.rateText)")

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

// MARK: - Фильм сегментами

func decodeAll(_ url: URL) async throws -> (lumas: [Double], exact: Bool) {
    let asset = AVURLAsset(url: url)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0],
                                          outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output); reader.startReading()
    var lumas: [Double] = [], exact = true
    while let s = output.copyNextSampleBuffer() {
        guard let image = CMSampleBufferGetImageBuffer(s) else { continue }
        if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(s), CMTime(value: CMTimeValue(lumas.count), timescale: 120)) != 0 { exact = false }
        lumas.append(luma(image))
    }
    if reader.status == .failed { print("чтение:", reader.error!) }
    return (lumas, exact)
}

func audioOnset(_ url: URL) async throws -> Double {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return -1 }
    let reader = try AVAssetReader(asset: asset)
    let pcm = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
    reader.add(pcm); reader.startReading()
    while let s = pcm.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
        var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count * 2, destination: &data)
        if let i = data.firstIndex(where: { abs(Int($0)) > 6000 }) { return CMSampleBufferGetPresentationTimeStamp(s).seconds + Double(i) / 48_000 }
    }
    return -1
}

/// Окружение-заглушка: может прервать заданный сегмент раньше срока или остановить весь фильм.
final class TestEnvironment: FilmEnvironment, @unchecked Sendable {
    var started = 0
    var onStart: ((Int, ClipConverter) -> Void)?
    func waitUntilAllowed(joining: Bool) async throws {}
    func joiningStarted() async {}
    func segmentStarted(_ converter: ClipConverter) { started += 1; onStart?(started, converter) }
    func segmentEnded() {}
    func isInterruption(_ error: Error) -> Bool { error.localizedDescription.contains("фон") }
}

func filmJob(_ source: URL, frames: Int, options: ConvertOptions = ConvertOptions()) -> FilmJob {
    FilmJob(sourceFile: FilmJob.relative(source), sourceName: "source.mov", folder: "Film/" + UUID().uuidString, options: options,
            segmentFrames: frames, totalFrames: 480)
}

do {
    // Сегменты по 77 кадров не совпадают с исходными кадрами. Сегмент 2 закрываем досрочно, на 4-м «закрываем приложение».
    let job = filmJob(source, frames: 77)
    try job.save()
    let env = TestEnvironment()
    let first = FilmRunner(job: job, source: video, environment: env, onStatus: { _ in })
    env.onStart = { n, converter in
        guard n == 2 else { return first.control.thermalState = { .nominal } }
        // «Свернули приложение» на 22-й паре: до 16 уходит на запас перед сегментом, остальные уже в нём.
        let calls = Counter()
        first.control.thermalState = {
            calls.value += 1
            if calls.value == 22 { converter.finishEarly() }
            return .nominal
        }
    }
    let stopper = env.onStart!
    env.onStart = { n, converter in
        stopper(n, converter)
        if n == 4 { first.stop() }
    }
    do { _ = try await first.run(); check(false, "фильм: остановка") } catch { check(error is CancellationError, "фильм: остановлен, \(error)") }
    var saved = FilmJob.load(folder: job.folder)!
    check(saved.framesDone > 100 && saved.framesDone < 480 && !saved.reachedEnd, "фильм: сохранено \(saved.framesDone) кадров, сегментов \(saved.segments.count)")

    let cut = saved.segments.count > 1 ? saved.segments[1].frames : 0
    check(cut > 0 && cut < 77, "фильм: досрочно закрытый сегмент сохранил \(cut) кадров из 77")

    // Плеер: смотрим, пока фильм ещё делается.
    do {
        let stream = FilmVideoStream()
        let chunks = saved.chunks
        for start in [0, 20, 90, 100] {   // 90 — внутри короткого сегмента, 100 — у самого стыка
            stream.chunks = Array(chunks.prefix(2))
            stream.seek(to: CMTime(value: CMTimeValue(start), timescale: 120))
            var shown: [CMTime] = [], first = true, startsWithKey = false, grown = false
            while true {
                guard let sample = stream.next() else {
                    if grown { break }
                    grown = true
                    stream.chunks = chunks   // появился новый сегмент
                    continue
                }
                if first { startsWithKey = FilmVideoStream.isKeyframe(sample); first = false }
                if !FilmVideoStream.isHidden(sample) { shown.append(CMSampleBufferGetPresentationTimeStamp(sample)) }
            }
            let expected = (start..<saved.framesDone).map { CMTime(value: CMTimeValue($0), timescale: 120) }
            check(startsWithKey && shown == expected, "плеер: с кадра \(start) показано \(shown.count) из \(expected.count) подряд, ключевой первым: \(startsWithKey)")
        }
        let sound = FilmAudioStream(url: source, origin: saved.origin!)
        sound.seek(to: CMTime(seconds: 1.5, preferredTimescale: 90_000))
        let sample = sound.next()
        let time = sample.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? -1
        check(abs(time - 1.5) < 0.05, "плеер: звук после перемотки с \(time) с")
    }

    // Повреждённый хвост: последний сегмент пропал с диска.
    try FileManager.default.removeItem(at: saved.url(saved.segments.last!))
    let before = saved.segments.count
    let junk = saved.folderURL.appendingPathComponent("seg-99999.mov")
    try Data([1]).write(to: junk)
    saved = FilmJob.load(folder: job.folder)!
    check(!FileManager.default.fileExists(atPath: junk.path), "фильм: лишние файлы убраны")
    check(saved.segments.count == before - 1, "фильм: пропавший сегмент будет сделан заново")

    let result = try await FilmRunner(job: saved, source: video, environment: TestEnvironment(), onStatus: { _ in }).run()
    let film = try await decodeAll(result.url)
    check(result.frames == 480 && film.lumas.count == 480, "фильм: кадров \(result.frames), в файле \(film.lumas.count), ждали 480")
    check(film.exact, "фильм: метки ровно k/120 через все швы")
    var worst = 0.0
    for (k, value) in film.lumas.enumerated() {
        let position: Double = min(Double(k) * 25 / 120, 99)
        worst = max(worst, abs(value - 30 - 2 * position))
    }
    check(worst <= 2.5, "фильм: кадры на местах, отклонение \(worst)")
    let joined = FilmVideoStream()
    joined.chunks = FilmJob.load(folder: job.folder)!.chunks
    joined.seek(to: CMTime(value: 301, timescale: 120))
    var tail = 0
    while let sample = joined.next() { if !FilmVideoStream.isHidden(sample) { tail += 1 } }
    check(tail == 179, "плеер: готовый файл с кадра 301, показано \(tail) из 179")
    let onset = try await audioOnset(result.url)
    check(abs(onset - 2) < 0.015, "фильм: сигнал на \(onset) с, ждали 2,0")
    check(FilmJob.load(folder: job.folder)?.result != nil, "фильм: результат переживает перезапуск")
    FilmJob.delete(folder: job.folder)
    check(FilmJob.load(folder: job.folder) == nil, "фильм: результат удалён")

    // Тот же ролик одним сегментом и с уменьшением кадра.
    let small = try await FilmRunner(job: filmJob(source, frames: 100_000, options: ConvertOptions(shortSide: 240)), source: video,
                                     environment: TestEnvironment(), onStatus: { _ in }).run()
    let track = try await AVURLAsset(url: small.url).loadTracks(withMediaType: .video)[0]
    let size = try await track.load(.naturalSize)
    check(small.frames == 480 && size.height == 240, "уменьшение: \(size), кадров \(small.frames)")
}

do {
    // Склейка ровно посередине: ни одного смешанного кадра быть не должно.
    let cutURL = try WorkFiles.new(name: "cut.mov")
    try await makeSource(cutURL) { $0 < 50 ? 40 : 200 }
    let cutVideo = try await SourceVideo.load(url: cutURL, name: "cut.mov")
    for detect in [true, false] {
        let out = try WorkFiles.new(name: "cut-out.mov")
        let r = try await ClipConverter(source: cutVideo, start: 0, length: 4, options: ConvertOptions(detectCuts: detect), output: out, onProgress: { _ in }).run()
        let lumas = try await decodeAll(out).lumas
        let mixed = lumas.filter { $0 > 50 && $0 < 190 }.count
        check(r.cuts == (detect ? 1 : 0) && (detect ? mixed == 0 : mixed > 0), "склейка: детект \(detect), найдено \(r.cuts), смешанных кадров \(mixed)")
    }
}

do {
    // Нагрев: критический держит, горячий замедляет, пауза отпускается.
    let control = WorkControl()
    let heat = Thermal()
    control.thermalState = { heat.value }
    heat.value = .critical
    Thread.detachNewThread { usleep(300_000); heat.value = .serious; usleep(700_000); heat.value = .nominal }
    let began = Date()
    let passed = control.gate(lastWork: 0.1, leave: { false })
    let waited = Date().timeIntervalSince(began)
    check(passed && waited > 0.9 && waited < 3, String(format: "нагрев: ждал %.1f с и продолжил", waited))
    control.isPaused = true
    check(!control.gate(lastWork: 0, leave: { control.state == .paused }), "пауза: можно выйти")
}
// Форматы: настоящие маленькие фильмы разных контейнеров и кодеков.
do {
    let folder = URL(fileURLWithPath: CommandLine.arguments[1])
    for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() {
        // Имя: ожидание_описание.расширение
        let expect = file.split(separator: "_")[0]
        let copy = try WorkFiles.new(name: file)
        try FileManager.default.copyItem(at: folder.appendingPathComponent(file), to: copy)
        do {
            let done = try await MediaPreparer.prepare(copy, name: file, control: .init())
            let asset = AVURLAsset(url: done.source.url)
            let audio = try await asset.loadTracks(withMediaType: .audio).count, subs = try await asset.loadTracks(withMediaType: .subtitle).count
            let video = try await asset.loadTracks(withMediaType: .video)[0]
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            reader.add(out); reader.startReading()
            var frames = 0
            while let s = out.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(s) != nil { frames += 1 } }
            let kind = !done.replaced ? "native" : done.summary.contains("перекодировано") ? "enc" : "copy"
            let rate = done.source.fps
            check(expect != "bad" && (expect == kind || expect == "any") && frames >= 47 && frames <= 51 && audio == (file.contains("dts_ac3") ? 3 : 1) && abs(rate - (file.contains("film") ? 23.976 : 25)) < 0.1,
                  "формат \(file): \(kind), \(done.source.codec) \(done.source.width)×\(done.source.height) 10 бит \(done.source.tenBit), \(rate) fps, кадров \(frames), звук \(audio), субтитры \(subs)")
            if file.contains("e2e") {
                let list = try await video.loadAssociatedTracks(ofType: .chapterList), locales = try await asset.load(.availableChapterLocales)
                print("главы источника: связей \(list.count) \(list.map(\.mediaType.rawValue)), языки \(locales.map(\.identifier)), text \(try await asset.loadTracks(withMediaType: .text).count)")
                let job = FilmJob(sourceFile: FilmJob.relative(done.source.url), sourceName: file, folder: "Film/" + UUID().uuidString, options: ConvertOptions(), segmentFrames: 90, totalFrames: 250)
                let film = try await FilmRunner(job: job, source: done.source, environment: TestEnvironment(), onStatus: { _ in }).run()
                let result = AVURLAsset(url: film.url)
                let a = try await result.loadTracks(withMediaType: .audio), s = try await result.loadTracks(withMediaType: .subtitle)
                let chapters = try await result.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["ru", "en"]).count
                let kept = try await result.loadTracks(withMediaType: .video)[0].loadAssociatedTracks(ofType: .chapterList).count
                print("главы фильма: связей \(kept), языки \(try await result.load(.availableChapterLocales).map(\.identifier)), text \(try await result.loadTracks(withMediaType: .text).count)", RunLog.shared.text.split(separator: "\n").last { $0.contains("скопировано дорожек") } ?? "")
                let length = try await result.load(.duration).seconds
                check(a.count == audio && s.count == subs && abs(length - 2) < 0.1, "фильм из \(file): \(length) с, звук \(a.count), субтитры \(s.count), глав \(chapters)")
            }
        } catch { check(expect == "bad", "формат \(file): \(error.localizedDescription)") }
    }
    let copy = try WorkFiles.new(name: "cancel.avi")
    try FileManager.default.copyItem(at: folder.appendingPathComponent("enc_xvid_mp3.avi"), to: copy)
    let control = MediaPreparer.Control()
    control.onProgress = { _ in control.cancel() }
    do { _ = try await MediaPreparer.prepare(copy, name: "cancel.avi", control: control); check(false, "формат: отмена") }
    catch { check(error is CancellationError, "формат: отмена, \(error)") }
}
final class Counter: @unchecked Sendable { var value = 0 }
final class Thermal: @unchecked Sendable { var value = ProcessInfo.ThermalState.nominal }

print(failures == 0 ? "PIPELINE OK" : "PIPELINE FAILED \(failures)")
exit(failures == 0 ? 0 : 1)
