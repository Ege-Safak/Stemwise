import Foundation
import Testing

@testable import StemwiseCore

@Test func mixerContract() {
    #expect(Stem.allCases.map(\.name) == ["Vocals", "Drums", "Bass", "Other"])
    #expect(WAV.frameBytes == 4 && PCM.channels == 8)
    #expect(Strip().gain(anySolo: true) == 0)
    #expect(Strip(mute: true, solo: true).gain(anySolo: true) == 0)
    #expect(Strip(solo: true).gain(anySolo: true) == 1)
    #expect(Strip(db: -60).gain(anySolo: false) == 0)
}

@Test func bufferingDoesNotSkipUnpublishedFrames() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try writeStereo([Int16](repeating: 3277, count: 8 * 2), to: file)
    let reader = try FileHandle(forReadingFrom: file)
    defer { try? reader.close() }
    let files = Array(repeating: reader, count: Stem.allCases.count)
    let buffer = MixBuffer()
    buffer.play(true)
    var left = [Float](repeating: 1, count: 8)
    var right = left
    var ready = IndexSet(integersIn: 0..<3)
    ready.insert(integersIn: 5..<8)
    try buffer.prefetch(files, ranges: ready)
    buffer.render(8, &left, &right)
    #expect(buffer.cursor == 3)
    #expect(left[2] > 0 && left[3...].allSatisfy { $0 == 0 } && right == left)
    try buffer.prefetch(files, ranges: ready)
    buffer.render(8, &left, &right)
    #expect(buffer.cursor == 3 && left.allSatisfy { $0 == 0 })
    ready.insert(integersIn: 3..<5)
    try buffer.prefetch(files, ranges: ready)
    buffer.render(8, &left, &right)
    #expect(buffer.cursor == 8)
    #expect(left[4] > 0 && left[5...].allSatisfy { $0 == 0 } && right == left)
    #expect(throws: AudioFailure.self) { try buffer.prefetch(files, ranges: IndexSet(integersIn: 0..<9)) }
}

@Test func seekingAcrossRingBoundaryPreservesStereoAndClampsOverloads() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let start = MixBuffer.capacity - 1
    var samples = Array(repeating: Int16.zero, count: (start + 2) * 2)
    samples[start * 2] = .max
    samples[(start + 1) * 2 + 1] = .min
    try writeStereo(samples, to: url)
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }

    let buffer = MixBuffer()
    // Prime the gain ramp before crossing the ring boundary.
    buffer.seek(start - 64)
    let files = Array(repeating: input, count: Stem.allCases.count)
    try buffer.prefetch(files, ranges: IndexSet(integersIn: 0..<(start + 2)))
    var left = [Float](repeating: 1, count: 3)
    var right = left
    buffer.render(3, &left, &right)
    #expect(buffer.cursor == start - 64 && left == [0, 0, 0] && right == left)
    buffer.play(true)
    var warmLeft = [Float](repeating: 0, count: 64)
    var warmRight = warmLeft
    buffer.render(64, &warmLeft, &warmRight)
    buffer.render(3, &left, &right)
    #expect(left == [1, 0, 0] && right == [0, -1, 0])
    #expect(buffer.cursor == start + 2)
}

@Test func allStemsSeekAndRenderOnTheSameFrame() throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let marker = MixBuffer.capacity + 64
    let frames = marker + 512
    let files = try WAV.stemURLs(in: dir).enumerated().map { i, url in
        var samples = [Int16](repeating: 0, count: frames * 2)
        samples[marker * 2 + i % 2] = Int16(512 * (i + 1))
        try writeStereo(samples, to: url)
        return try FileHandle(forReadingFrom: url)
    }
    defer { for file in files { try? file.close() } }
    let buffer = MixBuffer()
    buffer.play(true)
    for distance in [512, 256, 768] {
        buffer.seek(marker - distance)
        try buffer.prefetch(files, ranges: IndexSet(integersIn: 0..<frames))
        var left = [Float](repeating: 0, count: 1024)
        var right = left
        buffer.render(1024, &left, &right)
        #expect(left.indices.filter { left[$0] != 0 } == [distance])
        #expect(right.indices.filter { right[$0] != 0 } == [distance])
        #expect(abs(left[distance] / right[distance] - 4.0 / 6.0) < 0.0001)
    }
}

@Test func steadyPlaybackRefillsAtHalfCapacityAndSmoothsMute() throws {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let n = MixBuffer.capacity
    try writeStereo(Array(repeating: 1024, count: n * 3), to: url)
    let reader = try FileHandle(forReadingFrom: url)
    defer { try? reader.close() }
    let files = Array(repeating: reader, count: 4)
    let ready = IndexSet(integersIn: 0..<(n + n / 2))
    let buffer = MixBuffer()
    try buffer.prefetch(files, ranges: ready)
    buffer.play(true)
    var left = [Float](repeating: 0, count: n)
    var right = left
    buffer.render(n / 2, &left, &right)
    #expect(left[n / 2 - 1] == 0.125 && right == left)
    try buffer.prefetch(files, ranges: ready)
    buffer.update(Array(repeating: Strip(mute: true), count: 4))
    buffer.render(n, &left, &right)
    #expect(buffer.cursor == n + n / 2)
    #expect(left[0] > left[1] && left[1] > 0 && left.last == 0 && left == right)
}
