import AVFoundation
import Foundation
import Testing

@testable import StemwiseCore

@Test func linkedLimiterProtectsStemsAndTheirSum() throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let frames = 8_000
    var samples = [Float](repeating: 0.0625, count: frames * PCM.channels)
    // One over-range pair is partly cancelled by another stem.
    let peak = 1_000 * PCM.channels
    samples[peak] = -2
    samples[peak + 1] = 1
    samples[peak + 2] = 1
    // Individually safe stems can still overload the unity mix.
    let sum = 5_000 * PCM.channels
    for i in 0..<PCM.channels { samples[sum + i] = i.isMultiple(of: 2) ? 0.5 : -0.25 }
    try WindowProcessor.limit(&samples, frames: frames)
    #expect(samples[0] == 0.0625 && samples.last == 0.0625)
    #expect(samples[peak - 1] < 0.0625 && samples[peak + PCM.channels] < 0.0625)
    let files = try createStems(in: dir)
    try WAV.writeStems(samples, at: 0, count: frames, to: files)
    for file in files { try WAV.finish(file, frames: frames) }
    var mix = [Int](repeating: 0, count: frames * 2)
    for (i, url) in WAV.stemURLs(in: dir).enumerated() {
        let data = try Data(contentsOf: url)
        let pcm = data.dropFirst(WAV.headerBytes).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        #expect(pcm.allSatisfy { $0 > .min && $0 < .max })
        if i == 0 {
            #expect(pcm[2000] < -32_700 && abs(Int(pcm[2000]) + 2 * Int(pcm[2001])) <= 1)
        }
        for index in mix.indices { mix[index] += Int(pcm[index]) }
    }
    #expect(mix.allSatisfy { abs($0) < 32767 })
    #expect(mix[10000] > 32700 && abs(mix[10000] + 2 * mix[10001]) <= 4)
}

@Test(.enabled(if: hasBundle))
func overRangeDecodeKeepsStereoAndTiming() throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let raw = dir.appendingPathComponent("input.wav")
    var input = [Float](repeating: 0, count: 2000)
    input[0] = 0.25
    input[800] = 2
    input[801] = -1
    input[1999] = -3
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
    let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1000))
    audio.frameLength = 1000
    for i in input.indices { audio.floatChannelData![i % 2][i / 2] = input[i] }
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let source = try AVAudioFile(forWriting: raw, settings: settings)
    try source.write(from: audio)
    source.close()
    let output = dir.appendingPathComponent("take.wav")
    try Data().write(to: output)
    let decoder = FFmpeg(executable: assets.appending(path: "ffmpeg"), directory: dir)
    let task = try decoder.decode(.file(raw), to: output)
    task.waitUntilExit()
    try #require(try decoder.succeeded(task, "Decode failed"))
    try WAV.finish(output, frames: 1000)
    let file = try AVAudioFile(forReading: output)
    #expect(file.length == 1000 && file.fileFormat.commonFormat == .pcmFormatInt16)
    let bytes = try Data(contentsOf: output)
    try #require(bytes.count == WAV.offset(1000))
    let pcm = bytes.dropFirst(WAV.headerBytes).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(pcm[0] == 8192)
    #expect(pcm[800] > 32700 && abs(Int(pcm[800]) + 2 * Int(pcm[801])) <= 1)
    #expect(pcm.last! < -32700)
    #expect(pcm.allSatisfy { $0 > .min && $0 < .max })
}

@Test func recoveryRepairsAnInterruptedWAV() async throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let legacy = dir.appendingPathComponent(UUID().uuidString + ".wav")
    let library = Library(at: dir.appending(path: "Library"), legacyRecordings: dir)
    var data = WAV.header(frames: 0)
    try data.write(to: legacy)
    #expect(try await library.entries().isEmpty)
    data.append(contentsOf: [1, 0, 2, 0, 3])
    try data.write(to: legacy)
    let item = try #require(try await library.entries().first)
    #expect(try await library.entries().count == 1)
    let source = library.input(item)
    let job = try Session(source, resources: dir, storage: Storage(available: { _ in 4096 }))
    defer { job.close() }
    let url = job.directory.appending(path: "Source.wav")
    #expect(job.frames == 1 && job.canExport(.recording))
    #expect(try Data(contentsOf: url) == WAV.header(frames: 1) + Data([1, 0, 2, 0]))
    #expect(try AVAudioFile(forReading: url).length == 1)
    await #expect(throws: AudioFailure.self) { try await job.exporter(.recording)(url) }
    let saved = dir.appendingPathComponent("saved.wav")
    try Data("previous take".utf8).write(to: saved)
    try await job.exporter(.recording)(saved)
    job.close()
    #expect(try AVAudioFile(forReading: saved).length == 1)
}

@Test func largeWAVReservesSpaceForRF64() {
    let frames = 1 << 30
    let header = WAV.header(frames: frames)
    #expect(header.count == WAV.headerBytes)
    #expect(header.prefix(4) == Data("RF64".utf8))
    #expect(header[12..<16] == Data("ds64".utf8))
    header.withUnsafeBytes { bytes in
        #expect(bytes.loadUnaligned(fromByteOffset: 20, as: UInt64.self) == WAV.offset(frames) - 8)
        #expect(bytes.loadUnaligned(fromByteOffset: 28, as: UInt64.self) == 1 << 32)
        #expect(bytes.loadUnaligned(fromByteOffset: 36, as: UInt64.self) == frames)
    }
    #expect(header.suffix(4) == Data(repeating: 255, count: 4))
}
