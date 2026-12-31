import AVFoundation
import Foundation
import Testing

@testable import StemwiseCore

// Deterministic stand-in for the system tap. Exercise the actual FFmpeg pipe,
// growing input, draft worker, EOF flush and all export mappings.
final class TestTap: AudioSource {
    let rate = 48_000
    let input = Pipe()
    var failure: AudioFailure?
    static let chunk = (0..<96_000).map { Float(($0 * 311) % 901 - 450) * 0.0001 }.withUnsafeBytes { Data($0) }
    func start() throws {}
    func stop() { try? input.fileHandleForWriting.close() }
}

@Test(.enabled(if: hasBundle))
func stoppedDraftOfFinishedRecordingResumesOnlyOnRequest() async throws {
    defer { SessionIO.waitForInference() }
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tap = TestTap()
    let library = Library(at: dir)
    let job = try Session(.system(tap), resources: assets, library: library)
    defer { job.close() }
    let deadline = Date(timeIntervalSinceNow: 30)
    for _ in 0..<15 { try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk) }
    job.stopCapture()
    while job.ready == 0 {
        try job.poll()
        try #require(Date() < deadline)
        if job.ready == 0 { try await Task.sleep(for: .milliseconds(20)) }
    }
    try #require(job.decoded && job.running && job.frames == 15 * PCM.sampleRate)
    try job.stopProcessing(.draft)
    let paused = SessionStatus(job)
    #expect(!paused.capturing && !paused.needsPolling && !paused.running && paused.canRestart(.draft))
    #expect(paused.processing == nil && !paused.complete && !paused.separationFailed)
    try job.rename(to: "Stopped Draft")
    job.close()

    let saved = try #require(try await library.entries().first)
    let reopened = try Session(library.input(saved), resources: assets)
    defer { reopened.close() }
    let status = SessionStatus(reopened)
    #expect(!status.running && !status.needsPolling && status.canRestart(.draft))
    #expect(status.canPlay(at: 0) && !status.canPlay(at: status.ready))
    #expect(status.canExport(.recording) && !status.canExport(.stems))
    #expect(status.ranges == paused.ranges && status.stemBars == paused.stemBars)
    try reopened.begin(.draft, restart: true)
    #expect(reopened.running && reopened.ranges == paused.ranges && !reopened.entry.isStopped(.draft))
    while !reopened.complete {
        try reopened.poll()
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(reopened.canExport(.stems) && reopened.canExport(.recording))
}

@Test(.enabled(if: hasBundle))
@MainActor func liveCaptureAndSoloExports() async throws {
    let tap = TestTap()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let job = try Session(.system(tap), resources: assets, library: library)
    defer { job.close() }
    let initial = try #require(try await library.entries().first)
    #expect(initial.id == job.entry.id && initial.recording && initial.frames == 0)
    #expect(!job.canExport(.recording))
    #expect(!job.canExport(.stems))
    for _ in 0..<9 { try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk) }
    let t = Date()
    // Even with enough audio for a whole Draft window, only the source grows.
    while job.frames < Quality.draft.window {
        try job.poll()
        try #require(-t.timeIntervalSinceNow < 20)
        try await Task.sleep(for: .milliseconds(50))
    }
    let live = SessionStatus(job)
    #expect(live.capturing && !live.bars.isEmpty && !live.running && !live.separationFailed)
    #expect(live.liveBarFrames == PCM.peakFrames)
    #expect(live.ready == 0 && live.processing == nil && live.stemBars.isEmpty)
    for mode in Quality.allCases {
        #expect(!live.canSelect(mode) && !live.canRestart(mode))
        #expect(throws: AudioFailure.self) { try job.begin(mode, restart: true) }
        #expect(job.entry[mode] == nil && !job.entry.isStopped(mode))
        #expect(!FileManager.default.fileExists(atPath: job.entry.stems(mode, in: job.directory).path))
        #expect(!FileManager.default.fileExists(atPath: PassProgress.url(mode, in: job.directory).path))
    }
    try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk)
    job.stopCapture()
    #expect(!job.decoded && !job.running && !SessionStatus(job).canRestart(.draft))
    #expect(throws: AudioFailure.self) { try job.begin(.draft) }
    while !job.complete {
        try job.poll()
        try #require(-t.timeIntervalSinceNow < 30)
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(job.frames == 441000 && job.ready == job.frames)
    #expect(SessionStatus(job).liveBarFrames == nil && job.entry.bars == job.bars)
    let files = try #require(FileManager.default.enumerator(at: job.directory, includingPropertiesForKeys: nil))
    let audio = files.compactMap { $0 as? URL }.filter { $0.pathExtension == "wav" }
    #expect(audio.count == 5)
    for url in audio {
        #expect(url.pathExtension == "wav")
        #expect(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == WAV.offset(job.frames))
    }
    let recording = job.directory.appendingPathComponent("recording.wav")
    try await job.exporter(.recording)(recording)
    let mix = try AVAudioFile(forReading: recording)
    try #require(mix.length == 441000 && mix.fileFormat.commonFormat == .pcmFormatInt16)
    let stems = job.directory.appendingPathComponent("Export")
    try await job.exporter(.stems)(stems)
    let buffer = MixBuffer()
    for (i, stem) in Stem.allCases.enumerated() {
        let file = try AVAudioFile(forReading: stems.appendingPathComponent(stem.name + ".wav"))
        try #require(file.length == 441000 && file.processingFormat.channelCount == 2)
        #expect(file.fileFormat.commonFormat == .pcmFormatInt16 && file.fileFormat.sampleRate == 44100)
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        try file.read(into: pcm)
        var strips = Strip.defaults
        strips[i].solo = true
        buffer.update(strips)
        buffer.seek(0)
        buffer.play(true)
        try job.fill(buffer)
        var l = [Float](repeating: 0, count: 4096)
        var r = l
        buffer.render(4096, &l, &r)
        for frame in 2048..<4096 {
            try #require(l[frame] == pcm.floatChannelData![0][frame] && r[frame] == pcm.floatChannelData![1][frame])
        }
    }
    #expect(job.canExport(.recording) && job.canExport(.stems))
}

@Test(.enabled(if: hasBundle))
func recordingThumbnailSettlesWhileTheSourceKeepsGrowing() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tap = TestTap()
    let library = Library(at: dir)
    let job = try Session(.system(tap), resources: assets, library: library)
    defer { job.close() }
    let deadline = Date(timeIntervalSinceNow: 10)
    let silence = Data(count: TestTap.chunk.count)
    func recordSecond(_ data: Data, until seconds: Int) async throws {
        try tap.input.fileHandleForWriting.write(contentsOf: data)
        while job.frames < seconds * PCM.sampleRate - PCM.sampleRate / 10 {
            try job.poll()
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    try await recordSecond(silence, until: 1)
    let initial = try #require(job.entry.thumbnail)
    try await recordSecond(TestTap.chunk, until: 2)
    #expect(job.entry.thumbnail != initial)
    try await recordSecond(silence, until: 3)
    try await recordSecond(TestTap.chunk, until: 4)
    let settled = try #require(job.entry.thumbnail)
    #expect(settled.count == 13)
    #expect(settled == Waveform.thumbnail(Array(job.bars.prefix(3 * PCM.sampleRate / PCM.peakFrames))))
    let bars = job.bars
    try await recordSecond(TestTap.chunk, until: 5)
    #expect(job.bars.count > bars.count && job.entry.thumbnail == settled)
    job.close()
    let saved = try #require(try await library.entries().first)
    #expect(saved.thumbnail == settled && saved.frames == 5 * PCM.sampleRate)
    #expect(Waveform.thumbnail(saved.bars) != settled)
}

@Test(.enabled(if: hasBundle))
func closingDuringCaptureSavesOnlyTheSource() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let tap = TestTap()
    let job = try Session(.system(tap), resources: assets, library: library)
    try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk)
    job.close()
    let saved = try #require(try await library.entries().first)
    #expect(saved.frames == PCM.sampleRate && !saved.bars.isEmpty)
    #expect(saved.thumbnail == Waveform.thumbnail(saved.bars))
    #expect(saved[.draft] == nil && !saved.isStopped(.draft) && !saved.canDeleteStems(.draft))
}

@Test(.enabled(if: hasBundle))
@MainActor func failedPassPreservesRecording() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    // Provide the real decoder but deliberately omit the graphs.
    try FileManager.default.createSymbolicLink(
        at: directory.appendingPathComponent("ffmpeg"),
        withDestinationURL: assets.appendingPathComponent("ffmpeg"))
    let tap = TestTap()
    let session = try Session(.system(tap), resources: directory, library: Library(at: directory))
    defer { session.close() }
    #expect(session.quality == .draft)
    #expect(!session.separationFailed && session.warning == nil && !session.running)
    #expect(!FileManager.default.fileExists(atPath: session.directory.appendingPathComponent("Stems").path))
    try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk)
    session.stopCapture()

    let deadline = Date(timeIntervalSinceNow: 10)
    while session.needsPolling {
        try session.poll()
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }

    #expect(session.separationFailed && session.warning != nil)
    #expect(!session.canExport(.stems))
    #expect(session.canExport(.recording))
    let output = directory.appendingPathComponent("Recording.wav")
    try await session.exporter(.recording)(output)
    let saved = try AVAudioFile(forReading: output)
    #expect(saved.length == AVAudioFramePosition(PCM.sampleRate))
    session.close()
    #expect(!session.canExport(.recording))
    #expect(FileManager.default.fileExists(atPath: session.directory.appending(path: "Source.wav").path))
}

@Test(.enabled(if: hasBundle))
func lowSpacePreservesTheOriginal() async throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let entry = Separation.recording()
    let raw = try library.create(entry).appending(path: "Source.wav")
    try writeStereo([1, 2, 3, 4], to: raw)
    let original = try Data(contentsOf: raw)
    let session = try Session(library.input(entry), resources: assets, storage: Storage(available: { _ in 0 }))
    defer { session.close() }
    #expect(session.separationFailed && session.canExport(.recording))
    let wav = dir.appendingPathComponent("out.wav")
    // Cloning a finished WAV on APFS needs no scratch space.
    try await session.exporter(.recording)(wav)
    session.close()
    #expect(try Data(contentsOf: raw) == original)
    #expect(try Data(contentsOf: wav) == original)
}

@Test func captureWriterInterleavesAndFlushesBeforeEOF() throws {
    let pipe = Pipe()
    let writer = CaptureWriter(pipe.fileHandleForWriting)
    let buffers = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(buffers.unsafeMutablePointer) }
    var audio: [Float] = [1, 2, -1, -2]
    audio.withUnsafeMutableBytes { raw in
        buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: raw.baseAddress)
        buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: raw.baseAddress! + 8)
        writer.append(buffers.unsafePointer)
    }
    writer.finish()
    let data = try #require(try pipe.fileHandleForReading.readToEnd())
    let expected: [Float] = [1, -1, 2, -2]
    #expect(data == expected.withUnsafeBytes { Data($0) })
    #expect(writer.failure == nil)
}

@Test func captureWriterStopsOnBackpressure() throws {
    let pipe = Pipe()
    let writer = CaptureWriter(pipe.fileHandleForWriting, slots: 1)
    var audio = [Float](repeating: 0, count: 16384)
    audio.withUnsafeMutableBytes { raw in
        let buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        for _ in 0..<32 { writer.append(&input) }
    }
    writer.finish()
    #expect(writer.failure != nil)
    // Closing the consumer also exercises the EPIPE path without SIGPIPE.
    try pipe.fileHandleForReading.close()
}

@Test(.enabled(if: hasBundle))
func interruptedCaptureStaysInLibraryUntilDeleted() async throws {
    defer { SessionIO.waitForInference() }
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tap = TestTap()
    let library = Library(at: dir)
    let session = try Session(.system(tap), resources: assets, library: library)
    defer { session.close() }
    #expect(session.entry.title.wholeMatch(of: /Recording at \d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2}/) != nil)
    try tap.input.fileHandleForWriting.write(contentsOf: TestTap.chunk)
    tap.failure = AudioFailure("Input stalled")
    let deadline = Date(timeIntervalSinceNow: 10)
    while !session.canExport(.recording) {
        try session.poll()
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!session.capturing && session.warning == "Input stalled")
    session.close()
    let raw = session.directory.appending(path: "Source.wav")
    #expect(try Data(contentsOf: raw).count == WAV.offset(PCM.sampleRate))
    let item = try #require(try await library.entries().first)
    let reopened = try Session(library.input(item), resources: assets)
    #expect(reopened.entry.title == session.entry.title)
    #expect(reopened.frames == PCM.sampleRate && reopened.canExport(.recording))
    reopened.close()
    #expect(FileManager.default.fileExists(atPath: raw.path))
    try await library.remove(item)
    #expect(!FileManager.default.fileExists(atPath: raw.path))
}
