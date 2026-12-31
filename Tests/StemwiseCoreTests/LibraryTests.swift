import Foundation
import Testing

@testable import StemwiseCore

private func makeStems(in dir: URL, frames: Int = 4096, name: String = "Stems") throws -> URL {
    let export = dir.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
    for (i, url) in WAV.stemURLs(in: export).enumerated() {
        try writeStereo([Int16](repeating: Int16(128 * (i + 1)), count: frames * 2), to: url)
    }
    return export
}

private func makeDraft(in dir: URL, frames: Int = 4096) throws -> URL {
    let item = Separation(title: "Take", quality: .draft, frames: frames, bars: [1], stemBars: Array(repeating: [1], count: 4))
    let folder = dir.appending(path: item.id.uuidString)
    let stems = try makeStems(in: folder, frames: frames)
    try FileManager.default.copyItem(at: WAV.stemURLs(in: stems)[0], to: folder.appending(path: "Source.wav"))
    try JSONEncoder().encode(item).write(to: folder.appending(path: "info.json"))
    return folder
}

@Test func deletingOnePassKeepsTheOtherAndRequiresExplicitRestart() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let library = Library(at: root)
    let item = Separation(title: "Take", frames: 4096, bars: [1], source: .recording)
    let folder = try library.create(item)
    let source = folder.appending(path: "Source.wav")
    try writeStereo(Array(repeating: 42, count: item.frames * 2), to: source)
    let original = try Data(contentsOf: source)
    for mode in Quality.allCases {
        _ = try makeStems(in: folder, name: item.stems(mode, in: folder).lastPathComponent)
        let pass = PassProgress(
            model: "test", step: mode.step, shift: mode == .draft ? 0 : nil,
            ranges: IndexSet(integersIn: 0..<item.frames), stemBars: Array(repeating: [1], count: 4), complete: true)
        try pass.save(mode, in: folder)
    }
    let io = try SessionIO(library.input(item), resources: root, library: library)
    defer { _ = io.close() }
    let both = try io.status()
    try #require(both.quality == .full && both.entry.bytes == 9 * WAV.offset(item.frames))
    io.seek(1024)
    try io.deleteStems(.full)
    let draft = try io.status()
    #expect(io.buffer.cursor == 1024)
    #expect(draft.quality == .draft && draft.canExport(.stems) && draft.canExport(.recording))
    #expect(draft.canRestart(.full) && !draft.canSelect(.full))
    #expect(!draft.entry.canDeleteStems(.full) && draft.entry.canDeleteStems(.draft))
    #expect(draft.entry.bytes == 5 * WAV.offset(item.frames))
    _ = io.close()

    // A deletion from a different row must preserve the first deletion.
    let empty = try await library.deleteStems(.draft, from: both.entry)
    #expect(empty.bytes == WAV.offset(item.frames))
    let reopened = Library(at: root)
    let saved = try #require(try await reopened.entries().first)
    let session = try Session(reopened.input(saved), resources: root)
    defer { session.close() }
    for mode in Quality.allCases {
        try session.begin(mode)
        let status = SessionStatus(session)
        #expect(!status.running && !status.needsPolling && !status.separationFailed)
        #expect(!status.canSelect(mode) && status.canRestart(mode))
        #expect(status.canExport(.recording) && !status.canExport(.stems) && !status.canPlay(at: 0))
        #expect(status.ranges.isEmpty && status.stemBars.isEmpty && status.warning == nil)
        #expect(!fm.fileExists(atPath: item.stems(mode, in: folder).path))
        #expect(!fm.fileExists(atPath: PassProgress.url(mode, in: folder).path))
        // Even a failed explicit restart (missing models) must leave the choice intact.
        #expect(throws: AudioFailure.self) { try session.begin(mode, restart: true) }
        #expect(session.entry.isStopped(mode))
    }
    #expect(try Data(contentsOf: source) == original)
}

@Test(.enabled(if: hasBundle))
func failedResumeLeavesEveryStemAndCheckpointIntact() async throws {
    defer { SessionIO.waitForInference() }
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let model = try Model.load(.full, from: assets)
    let step = Quality.full.step
    let folder = try makeDraft(in: root, frames: Quality.full.window)
    let full = folder.appending(path: "Full")
    try fm.createDirectory(at: full, withIntermediateDirectories: false)
    let urls = WAV.stemURLs(in: full)
    let data = WAV.header(frames: 0) + Data(repeating: 1, count: step * WAV.frameBytes)
    for url in urls { try data.write(to: url) }
    let saved = PassProgress(
        model: model.id, step: step, ranges: IndexSet(integersIn: 0..<step), stemBars: [], complete: false)
    try saved.save(.full, in: folder)
    let checkpoint = folder.appending(path: "full.json")
    let original = try Data(contentsOf: checkpoint)
    let library = Library(at: root)
    let item = try #require(try await library.entries().first)
    let session = try Session(library.input(item), resources: assets)
    defer { session.close() }
    let last = try #require(urls.last)
    let backup = folder.appending(path: "unavailable.wav")
    try fm.moveItem(at: last, to: backup)
    #expect(throws: (any Error).self) { try session.begin(.full) }
    #expect(!fm.fileExists(atPath: last.path))
    try WAV.header(frames: 0).write(to: last)
    #expect(throws: AudioFailure.self) { try session.begin(.full) }
    try fm.removeItem(at: last)
    try fm.moveItem(at: backup, to: last)
    #expect(try Data(contentsOf: checkpoint) == original)
    try fm.moveItem(at: checkpoint, to: backup)
    #expect(throws: (any Error).self) { try session.begin(.full) }
    #expect(!fm.fileExists(atPath: checkpoint.path))
    try fm.moveItem(at: backup, to: checkpoint)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: last.path)
    if !fm.isReadableFile(atPath: last.path) {
        #expect(throws: (any Error).self) { try session.begin(.full) }
    }
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: last.path)
    #expect(session.quality == .draft && session.canExport(.stems) && session.entry[.full] == saved)
    #expect(try Data(contentsOf: checkpoint) == original)
    for url in urls { #expect(try Data(contentsOf: url) == data) }
    try session.begin(.full)
    #expect(session.ranges == saved.ranges)
}

@Test(.enabled(if: hasBundle))
func unreadableCheckpointKeepsDraftPlayable() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try makeDraft(in: root)
    let bad = Data("{".utf8)
    let checkpoint = folder.appending(path: "full.json")
    try bad.write(to: checkpoint)
    let library = Library(at: root)
    let item = try #require(try await library.entries().first)
    #expect(item.quality == .draft && item[.full] == nil)
    let session = try Session(library.input(item), resources: assets)
    defer { session.close() }
    #expect(session.quality == .draft && session.canExport(.stems))
    #expect(throws: (any Error).self) { try session.begin(.full) }
    #expect(try Data(contentsOf: checkpoint) == bad)
    #expect(session.canExport(.stems))
}

@Test func onlyCompleteCoverageSelectsFullAndItsPreviews() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try makeDraft(in: root)
    _ = try makeStems(in: folder, name: "Full")
    let library = Library(at: root)
    for count in [2048, 4096] {
        let progress = PassProgress(
            model: "test", step: 2048, ranges: IndexSet(integersIn: 0..<count), stemBars: Array(repeating: [0.5], count: 4), complete: true)
        try progress.save(.full, in: folder)
        let item = try #require(try await library.entries().first)
        let session = try Session(library.input(item), resources: root)
        defer { session.close() }
        let expected: Quality = count == 4096 ? .full : .draft
        #expect(item.quality == expected && session.quality == expected)
        #expect(session.stemBars.count == 4 && !session.needsPolling)
        if expected == .draft {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Source.wav").path))
        } else {
            #expect(try PassProgress.read(.full, in: folder, frames: 4096)?.stemBars == session.stemBars)
        }
    }
}

@Test func librarySkipsIncompatibleEntriesWithoutChangingThem() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try makeDraft(in: root)
    let info = folder.appending(path: "info.json")
    var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: info)) as? [String: Any])
    json["stemBars"] = [[1], [1]]
    let bytes = try JSONSerialization.data(withJSONObject: json)
    try bytes.write(to: info)
    #expect(try await Library(at: root).entries().isEmpty)
    #expect(try Data(contentsOf: info) == bytes)
}

@Test func libraryRoundTripWithoutOriginalOrModels() async throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = dir.appendingPathComponent("Library")
    let library = Library(at: root)
    let legacy = Separation(title: "Take", frames: 4096, bars: [1], stemBars: Array(repeating: [1], count: 4))
    let folder = try library.create(legacy)
    let stems = try makeStems(in: folder)
    let item = try #require(try await library.entries().first)
    #expect(item.frames == 4096 && item.quality == nil)
    #expect(item.bytes == WAV.offset(4096) * 4)
    let renamed = try await library.rename(item, to: "  Saved / track  ")
    #expect(renamed.title == "Saved / track")
    let reopened = Library(at: root)
    let entries = try await reopened.entries()
    let entry = try #require(entries.first)
    #expect(entries.count == 1 && entry.id == item.id && entry.title == renamed.title)
    let originals = try WAV.stemURLs(in: stems).map { try Data(contentsOf: $0) }
    let job = try Session(reopened.input(entry), resources: dir)
    defer { job.close() }
    #expect(job.complete && !job.needsPolling && job.bars == item.bars)
    #expect(job.canExport(.stems) && !job.canExport(.recording))
    #expect(throws: AudioFailure.self) { try job.begin(.full) }
    let buffer = MixBuffer()
    buffer.play(true)
    buffer.seek(1024)
    try job.fill(buffer)
    var left = [Float](repeating: 0, count: 2048)
    var right = left
    buffer.render(2048, &left, &right)
    #expect(left.last == Float(128 * 10) / 32768 && right == left)
    let out = dir.appendingPathComponent("New Export")
    try Data().write(to: stems.appendingPathComponent("unrelated.txt"))
    try await job.exporter(.stems)(out)
    #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).count == 4)
    job.close()
    #expect(try await reopened.entries().count == 1)
    try await reopened.remove(entry)
    #expect(try await reopened.entries().isEmpty)
    let copy = try WAV.stemURLs(in: out).map { try Data(contentsOf: $0) }
    #expect(copy == originals)
}

@Test func libraryRejectsDamagedStems() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try makeDraft(in: root)
    let library = Library(at: root)
    let item = try #require(try await library.entries().first)
    let stems = item.stems(.draft, in: folder)
    try writeStereo([1, 2], to: WAV.stemURLs(in: stems)[1])
    #expect(throws: AudioFailure.self) { try Session(library.input(item), resources: root) }
}

@Test(.enabled(if: hasBundle))
func resumeFullAfterReopeningAndKeepBothVersions() async throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let io = try SessionIO(.file(inputFile), resources: assets, library: library)
    defer { _ = io.close() }
    let deadline = Date(timeIntervalSinceNow: 80)
    while try !io.status().complete {
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(30))
    }
    let item = try #require(try await library.entries().first)
    #expect(item.id == io.id && item.finished(.draft))
    let folder = dir.appendingPathComponent(item.id.uuidString)
    let original = folder.appendingPathComponent("Source.wav")
    let draft = folder.appendingPathComponent("Stems")
    let fm = FileManager.default
    #expect(fm.fileExists(atPath: original.path))
    let position = PCM.sampleRate * 22
    try io.select(.full, position: position)
    while try io.status().ready == 0 {
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    let first = try io.status()
    try #require(first.ranges.contains(position) && !first.ranges.contains(0))
    #expect(first.stemBars.count == 4 && first.stemBars.allSatisfy { $0.first == 0 })
    try io.select(.draft, position: position)
    let paused = try io.status()
    #expect(paused.canExport(.stems) && paused.entry[.full]?.ranges == first.ranges)
    _ = io.close()
    let restarted = Library(at: dir)
    let entries = try await restarted.entries()
    let saved = try #require(entries.first)
    #expect(saved.quality == .draft && saved[.full]?.ranges == first.ranges)
    let resumed = try Session(restarted.input(saved), resources: assets)
    defer { resumed.close() }
    #expect(resumed.complete && resumed.quality == .draft && !resumed.needsPolling)
    try resumed.begin(.full, position: position)
    #expect(resumed.ranges == first.ranges && !resumed.complete)
    #expect(resumed.stemBars == first.stemBars)
    #expect(fm.fileExists(atPath: draft.path) && !resumed.canExport(.stems))
    while !resumed.complete {
        try resumed.poll()
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(resumed.quality == .full && resumed.entry[.full]?.complete == true)
    #expect(fm.fileExists(atPath: draft.path) && fm.fileExists(atPath: original.path))
    resumed.close()
    let final = try await restarted.entries()
    try #require(final.count == 1 && final[0].quality == .full && final[0].id == saved.id)
    let full = try Session(restarted.input(final[0]), resources: dir)
    defer { full.close() }
    #expect(full.complete && full.canExport(.stems) && full.entry.finished(.draft))
    #expect(full.stemBars == resumed.stemBars && full.stemBars.count == 4)
    try full.begin(.draft)
    #expect(full.quality == .draft && full.complete && full.stemBars == paused.stemBars)
    try full.begin(.full)
    #expect(full.quality == .full && full.complete && full.stemBars == resumed.stemBars)
    #expect(full.entry.bytes == 9 * WAV.offset(full.frames))
}

@Test(.enabled(if: hasBundle))
func switchingTracksPreservesBothUnfinishedPasses() async throws {
    defer { SessionIO.waitForInference() }
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let first = try Session(.file(inputFile), resources: assets, library: library)
    defer { first.close() }
    let deadline = Date(timeIntervalSinceNow: 45)
    for mode in Quality.allCases {
        try first.begin(mode)
        while first.ready == 0 || !first.decoded {
            try first.poll()
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(first.ready < first.frames)
    }
    try first.rename(to: "Two passes")
    first.close()
    let second = try Session(.file(inputFile), resources: assets, library: library)
    second.close()
    let entries = try await library.entries()
    try #require(entries.count == 2)
    let item = try #require(entries.first { $0.id == first.entry.id })
    #expect(item.title == "Two passes" && second.entry.id != item.id)
    let reopened = try Session(library.input(item), resources: assets)
    defer { reopened.close() }
    for mode in Quality.allCases {
        let pass = try #require(item[mode])
        #expect(!pass.complete && pass.ready > 0 && pass == first.entry[mode])
        try reopened.begin(mode)
        #expect(reopened.quality == mode && reopened.ranges == pass.ranges && reopened.stemBars == pass.stemBars)
    }
    reopened.close()
    try await library.remove(item)
    #expect(try await library.entries().map(\.id) == [second.entry.id])
}
