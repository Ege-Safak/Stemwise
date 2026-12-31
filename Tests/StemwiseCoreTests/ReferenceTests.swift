import Foundation
import Testing
@testable import StemwiseCore

// Compare against independent, interleaved stereo reference stems when supplied.
@Test(
    .enabled(
        if: hasBundle
            && (ProcessInfo.processInfo.environment["STEMWISE_REFERENCE"] != nil
                || FileManager.default.fileExists(atPath: references.appendingPathComponent("mix.wav").path))
    ))
func matchesReferenceStems() throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = references.appendingPathComponent("mix.wav")
    let input = try StereoInput(mix)
    defer { try? input.close() }
    let frames = try input.frames()
    for mode in Quality.allCases {
        let target = dir.appendingPathComponent(mode.rawValue)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        for file in try createStems(in: target) { try file.close() }
        let t = Date()
        let model = try Model.load(mode, from: assets)
        let job = SeparationPass(model: model, mix: mix, output: target, position: frames - 1, shift: 9427)
        defer { job.cancel() }
        while try !job.update(frames: frames, decoded: true).complete {
            try #require(-t.timeIntervalSinceNow < 90)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let ref = try Data(contentsOf: references.appendingPathComponent(mode.rawValue + ".ref"))
        try #require(ref.count == frames * PCM.channels * MemoryLayout<Float>.stride)
        var signal = [Double](repeating: 0, count: Stem.allCases.count)
        var error = signal
        var maxError: Float = 0
        for (stem, url) in WAV.stemURLs(in: target).enumerated() {
            let file = try StereoInput(url)
            defer { try? file.close() }
            try #require(try file.frames() == frames)
            let actual = try file.read(at: 0, count: frames)
            actual.withUnsafeBytes { a in
                ref.withUnsafeBytes { b in
                    let x = a.bindMemory(to: Float.self)
                    let y = b.bindMemory(to: Float.self)
                    for i in x.indices {
                        let sample = y[i / 2 * PCM.channels + stem * 2 + i % 2]
                        signal[stem] += Double(sample * sample)
                        maxError = max(maxError, abs(x[i] - sample))
                        let d = Double(x[i] - sample)
                        error[stem] += d * d
                    }
                }
            }
        }
        let db = zip(signal, error).map { 10 * log10($0 / $1) }
        let overall = 10 * log10(signal.reduce(0, +) / error.reduce(0, +))
        let rms = error.map { sqrt($0 / Double(frames * 2)) }
        print(String(format: "%@ reference agreement %.1f dB, max error %.5f PCM steps", mode.rawValue, overall, maxError * 32768))
        // A relative metric is unstable on quiet outputs. Allow half a
        // PCM16 step of absolute error on those stems.
        for i in Stem.allCases.indices {
            #expect(db[i] > 35 || rms[i] <= 0.5 / 32768)
        }
        #expect(overall > 40)
    }
}
