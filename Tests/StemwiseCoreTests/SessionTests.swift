import Foundation
import Synchronization
import Testing

@testable import StemwiseCore

@Test(.enabled(if: hasBundle))
func decodesAndMixesBothQualities() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let session = try Session(.file(inputFile), resources: assets, library: Library(at: dir))
    defer { session.close() }
    let buffer = MixBuffer()
    for quality in Quality.allCases {
        let t = Date()
        try session.begin(quality)
        buffer.seek(0)
        buffer.play(true)
        var firstBuffer: TimeInterval?
        var l = [Float](repeating: 0, count: 1024)
        var r = l
        var maxSample: Float = 0
        while !session.complete || buffer.cursor < session.frames {
            try session.poll()
            try session.fill(buffer)
            if session.ready > 0 && firstBuffer == nil {
                firstBuffer = -t.timeIntervalSinceNow
                try #require(session.ready < session.frames)
            }
            while buffer.cursor < session.ready {
                let previous = buffer.cursor
                buffer.render(1024, &l, &r)
                if buffer.cursor == previous { break }
                maxSample = max(maxSample, l.map(abs).max()!)
            }
            try #require(t.timeIntervalSinceNow > -90)
            Thread.sleep(forTimeInterval: 0.02)
        }
        let first = try #require(firstBuffer)
        print(String(format: "%@ first buffer %.2f s, total %.2f s", quality.rawValue, first, -t.timeIntervalSinceNow))
        #expect(!session.needsPolling)
        try #require(session.frames == 28 * PCM.sampleRate && maxSample > 0)
    }
    try #require(session.quality == .full && session.complete && session.ready == session.frames)
    #expect(FileManager.default.fileExists(atPath: session.directory.appendingPathComponent("Stems").path))
    buffer.seek(PCM.sampleRate)
    buffer.update(Array(repeating: Strip(db: 0, mute: true), count: Stem.allCases.count))
    try session.fill(buffer)
    var left = Array(repeating: Float(1), count: 1024)
    var right = left
    buffer.render(1024, &left, &right)
    try #require(buffer.cursor == PCM.sampleRate + left.count && left.allSatisfy { $0 == 0 } && right == left)
    #expect(!session.canExport(.recording))
    #expect(session.canExport(.stems))
}

@Test(.enabled(if: hasBundle))
func fullRequiresDecodedAudioAndCanBePaused() throws {
    defer { SessionIO.waitForInference() }
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let job = try Session(.file(inputFile), resources: assets, library: Library(at: dir))
    defer { job.close() }
    let deadline = Date(timeIntervalSinceNow: 45)
    #expect(job.quality == .draft && !job.decoded)
    #expect(throws: AudioFailure.self) { try job.begin(.full) }
    while !job.complete {
        try job.poll()
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.01)
    }
    try job.begin(.full)
    try job.begin(.draft)
    #expect(job.complete && job.hasSource && job.ready == 28 * PCM.sampleRate)
    #expect(job.entry[.full]?.ready == 0)
    try job.begin(.full)
    #expect(job.quality == .full && !job.canExport(.stems))
}

@Test(.enabled(if: hasBundle))
func playbackProgressesWithoutUIAndPrioritizesLateSwitch() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let io = try SessionIO(.file(inputFile), resources: assets, library: Library(at: dir))
    defer { _ = io.close() }
    let deadline = Date(timeIntervalSinceNow: 60)
    let position = 22 * PCM.sampleRate
    // No Studio clock, Session.poll or manual reads from the stem file.
    while try !io.status().complete {
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.02)
    }
    let start = Date()
    try io.select(.full, position: position)
    io.play(true)
    var left = [Float](repeating: 0, count: 1024)
    var right = left
    while io.buffer.cursor == position {
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.01)
        io.buffer.render(1024, &left, &right)
    }
    let status = try io.status()
    print(String(format: "Full at 22 s playable after %.2f s", -start.timeIntervalSinceNow))
    #expect(status.ranges.contains(position) && !status.ranges.contains(0))
    #expect(!status.canExport(.stems))
    #expect(left.contains { $0 != 0 })
    // Drain past the two-second ring without polling the session.
    while io.buffer.cursor < position + PCM.sampleRate * 3 {
        try #require(Date() < deadline)
        let before = io.buffer.cursor
        io.buffer.render(1024, &left, &right)
        if io.buffer.cursor == before { Thread.sleep(forTimeInterval: 0.01) }
    }
    io.play(false)
    let paused = io.buffer.cursor
    io.buffer.render(1024, &left, &right)
    #expect(io.buffer.cursor == paused && left.allSatisfy { $0 == 0 })
    while try !io.status().complete {
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(try io.status().canExport(.stems))
}

@Test(.enabled(if: hasBundle))
func lowSpaceLeavesDraftUsableDuringUpgrade() throws {
    defer { SessionIO.waitForInference() }
    let space = Atomic<Int>(1 << 30)
    let storage = Storage(available: { _ in space.load(ordering: .relaxed) })
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let job = try Session(.file(inputFile), resources: assets, library: Library(at: dir), storage: storage)
    defer { job.close() }
    let deadline = Date(timeIntervalSinceNow: 30)
    while !job.complete {
        try job.poll()
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.02)
    }
    space.store(0, ordering: .relaxed)
    #expect(throws: AudioFailure.self) { try job.begin(.full) }
    #expect(job.quality == .draft && job.canExport(.stems))
    space.store(1 << 30, ordering: .relaxed)
    try job.begin(.full)
    space.store(0, ordering: .relaxed)
    while job.quality == .full {
        try job.poll()
        try #require(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(job.complete && job.hasSource && job.warning != nil)
    let written = try #require(job.entry[.full]?.ranges)
    #expect(!written.isEmpty)
    space.store(1 << 30, ordering: .relaxed)
    try job.begin(.full)
    #expect(job.ranges == written)
}

@Test func modelManifestRejectsMismatchedStemOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let manifest = dir.appendingPathComponent("manifest.json")
    let spec = try String(contentsOfFile: "Resources/Models/manifest.json", encoding: .utf8)
    try spec.write(to: manifest, atomically: true, encoding: .utf8)
    try Data().write(to: dir.appendingPathComponent("draft.mlxfn"))
    #expect(try Model.load(.draft, from: dir).quality == .draft)
    try spec.replacingOccurrences(of: "vocals", with: "other").write(to: manifest, atomically: true, encoding: .utf8)
    #expect(throws: AudioFailure.self) { try Model.load(.draft, from: dir) }
}
