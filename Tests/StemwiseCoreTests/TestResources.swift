import Foundation
@testable import StemwiseCore

// test.sh supplies the signed app and a fresh audio fixture. The DSP tests
// can run independently when neither is present.
private let environment = ProcessInfo.processInfo.environment
let hasBundle = environment["STEMWISE_RESOURCES"] != nil && environment["STEMWISE_INPUT"] != nil
let assets = URL(fileURLWithPath: environment["STEMWISE_RESOURCES"] ?? "Stemwise.app/Contents/Resources")
let inputFile = URL(fileURLWithPath: environment["STEMWISE_INPUT"] ?? "")
let references = URL(fileURLWithPath: environment["STEMWISE_REFERENCE"] ?? "Tests/Fixtures")

func writeStereo(_ samples: [Int16], to url: URL) throws {
    var wav = WAV.header(frames: samples.count / 2)
    samples.withUnsafeBytes { wav.append(contentsOf: $0) }
    try wav.write(to: url)
}

func createStems(in directory: URL) throws -> [FileHandle] {
    try WAV.stemURLs(in: directory).map {
        try WAV.header(frames: 0).write(to: $0)
        return try FileHandle(forWritingTo: $0)
    }
}
