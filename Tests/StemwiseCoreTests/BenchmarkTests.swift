import CryptoKit
import Darwin
import Foundation
import MLX
import Testing

@testable import StemwiseCore

// Run each mode in a fresh process so the lifetime footprint belongs to one model.
private let mode = ProcessInfo.processInfo.environment["STEMWISE_BENCHMARK"].flatMap(Quality.init)

@Test(.enabled(if: hasBundle && mode != nil))
func benchmarkSeparation() throws {
    let mode = try #require(mode)
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let mix = folder.appending(path: "Source.wav")
    try Data().write(to: mix)
    let decoder = FFmpeg(executable: assets.appending(path: "ffmpeg"), directory: folder)
    let qualityMix = ProcessInfo.processInfo.environment["STEMWISE_QUALITY_MIX"].map { URL(fileURLWithPath: $0) }
    let process = try decoder.decode(.file(qualityMix ?? inputFile), to: mix)
    process.waitUntilExit()
    try #require(try decoder.succeeded(process, "Fixture decode failed."))
    let duration = qualityMix == nil ? 28 : 10
    let frames = duration * PCM.sampleRate
    try WAV.finish(mix, frames: frames)
    for file in try createStems(in: folder) { try file.close() }

    let start = DispatchTime.now().uptimeNanoseconds
    func seconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
    let model = try Model.load(mode, from: assets)
    let pass = SeparationPass(model: model, mix: mix, output: folder, shift: 9427)
    defer { pass.cancel() }
    var first: Double?
    while true {
        let status = try pass.update(frames: frames, decoded: true)
        if first == nil && !status.ranges.isEmpty { first = seconds() }
        if status.complete {
            try #require(status.ranges.count == frames)
            break
        }
        try #require(seconds() < 180)
        Thread.sleep(forTimeInterval: 0.005)
    }
    let elapsed = seconds()
    SessionIO.waitForInference()
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    try #require(result == 0)
    let mib = 1024 * 1024
    print(String(format: "%@ first %.3f s, total %.3f s, %.2fx realtime, peak footprint %d MiB, MLX peak %d MiB, idle MLX %d MiB",
        mode.rawValue, try #require(first), elapsed, Double(duration) / elapsed, Int(usage.ri_lifetime_max_phys_footprint) / mib,
        Memory.peakMemory / mib, Memory.activeMemory / mib))

    var digest = SHA256()
    for file in WAV.stemURLs(in: folder) { digest.update(data: try Data(contentsOf: file)) }
    print("WAVs", digest.finalize())
    if let target = ProcessInfo.processInfo.environment["STEMWISE_VERIFY_DIR"] {
        try FileManager.default.copyItem(at: folder, to: URL(fileURLWithPath: target))
    }
}
