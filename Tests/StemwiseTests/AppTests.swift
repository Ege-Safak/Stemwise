import Metal
@testable import StemwiseCore
import SwiftUI
import Testing

@testable import Stemwise

private let environment = ProcessInfo.processInfo.environment

// SwiftPM gives the test runner its own shaders. Verify the shipped copy too.
@Test(.enabled(if: environment["STEMWISE_RESOURCES"] != nil))
func appContainsUsableMetalShaders() throws {
    let path = try #require(environment["STEMWISE_RESOURCES"])
    let url = URL(fileURLWithPath: path).appendingPathComponent("mlx-swift_Cmlx.bundle")
    let bundle = try #require(Bundle(url: url))
    let device = try #require(MTLCreateSystemDefaultDevice())
    let library = try device.makeDefaultLibrary(bundle: bundle)
    #expect(!library.functionNames.isEmpty)
}

@Test(.enabled(if: environment["STEMWISE_RESOURCES"] != nil))
@MainActor func stemIconsAreBundledAndVisible() throws {
    let path = try #require(environment["STEMWISE_RESOURCES"])
    let url = URL(fileURLWithPath: path).appendingPathComponent("Stemwise_Stemwise.bundle")
    let icons = try #require(Bundle(url: url))
    for stem in Stem.allCases {
        #expect(icons.image(forResource: stem.rawValue) != nil)
        let image = try #require(ImageRenderer(content: stem.icon).cgImage)
        let pixels = NSBitmapImageRep(cgImage: image)
        let visible = (0..<pixels.pixelsWide).contains { x in
            (0..<pixels.pixelsHigh).contains { y in (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 }
        }
        #expect(visible, "Missing \(stem.name) icon")
    }
}

@Test(.enabled(if: environment["STEMWISE_INPUT"] != nil))
@MainActor func mixerRendersDecodedAudio() async throws {
    defer { SessionIO.waitForInference() }
    _ = NSApplication.shared
    let assets = try #require(environment["STEMWISE_RESOURCES"])
    let input = try #require(environment["STEMWISE_INPUT"])
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let studio = Studio(resources: URL(fileURLWithPath: assets), library: library)
    defer { studio.close() }
    studio.open(URL(fileURLWithPath: input))
    let initial = try #require(studio.entries.first)
    #expect(studio.selectedID == initial.id && studio.entries.count == 1)
    #expect(try await library.entries().first?.id == initial.id)
    let deadline = Date(timeIntervalSinceNow: 30)
    while studio.session?.complete == false && studio.error == nil {
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(100))
    }
    if let error = studio.error { throw AudioFailure(error) }
    try #require(studio.canExport(.stems))
    studio.strips[0].db = 12
    studio.strips[1].mute = true
    studio.strips[3].db = -12
    studio.seek(PCM.sampleRate * 9)

    let saved = try #require(studio.entries.first)
    #expect(saved.quality == .draft && studio.selectedID == saved.id && saved.id == initial.id)
    let view = Mixer(studio: studio).environment(\.colorScheme, .dark)
    let host = NSHostingView(rootView: view)
    host.appearance = NSAppearance(named: .darkAqua)
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: host.fittingSize),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
    if environment["STEMWISE_PREVIEW"] != nil {
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ".build/preview.png"))
    }

    let layout = host.fittingSize
    #expect(layout.width > 900 && layout.height < 500)
    studio.select(.full)
    #expect(studio.quality == .full)
    #expect(host.fittingSize == layout)
    #expect(studio.position == PCM.sampleRate * 9)
    #expect(studio.strips[1].mute && studio.strips[3].db == -12)
    #expect(!studio.canExport(.stems))
    while studio.session?.processing == nil {
        try #require(studio.error == nil && studio.session?.complete == false && Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(studio.session?.processing?.contains(studio.position) == true)
    if environment["STEMWISE_PREVIEW"] != nil {
        while studio.session?.ready == 0 {
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ".build/preview-progress.png"))
    }
    studio.seek(22 * PCM.sampleRate)
    while studio.session?.processing?.contains(studio.position) != true {
        try #require(studio.error == nil && studio.session?.complete == false && Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!studio.playing && studio.position == 22 * PCM.sampleRate)
    studio.select(.draft)
    #expect(studio.quality == .draft)
    #expect(studio.session?.processing == nil)
    #expect(studio.canExport(.stems))
    #expect(studio.strips[0].db == 12 && studio.strips[1].mute && studio.strips[3].db == -12)

    studio.select(.full)
    studio.close()
    #expect(studio.session == nil && studio.quality == .draft)
    studio.select(.full)
    #expect(studio.quality == .draft)
    studio.open(saved)
    #expect(studio.session?.entry.id == saved.id && studio.canExport(.stems))
    #expect(studio.strips.allSatisfy { !$0.mute && !$0.solo && $0.db == 0 })
    #expect(studio.session?.complete == true && studio.quality == .draft)
    studio.select(.full)
    #expect(studio.quality == .full)
    studio.select(.draft)
    #expect(studio.quality == .draft && studio.canExport(.stems))
    studio.remove(saved)
    while studio.updatingLibrary {
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(studio.entries.isEmpty && studio.session == nil)
    #expect(host.fittingSize == layout)
    if environment["STEMWISE_PREVIEW"] != nil {
        host.layoutSubtreeIfNeeded()
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ".build/preview-empty.png"))
    }
}

@Test(.enabled(if: environment["STEMWISE_INPUT"] != nil))
@MainActor func mixerStopsRestartsAndDeletesActiveAndInactiveStems() async throws {
    defer { SessionIO.waitForInference() }
    let assets = try #require(environment["STEMWISE_RESOURCES"])
    let input = try #require(environment["STEMWISE_INPUT"])
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let studio = Studio(resources: URL(fileURLWithPath: assets), library: library)
    defer { studio.close() }
    let deadline = Date(timeIntervalSinceNow: 45)
    func waitUntil(_ ready: () -> Bool) async throws {
        while !ready() {
            try #require(Date() < deadline && studio.error == nil)
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    studio.open(URL(fileURLWithPath: input))
    studio.stopProcessing(.draft)
    try await waitUntil { !studio.busy }
    let item = try #require(studio.entries.first)
    #expect(studio.session?.canRestart(.draft) == true && studio.session?.running == false)
    studio.strips[1].mute = true
    studio.seek(PCM.sampleRate * 9)
    studio.select(.draft, restart: true)
    try await waitUntil { studio.canExport(.stems) }
    studio.select(.full)
    try await waitUntil { studio.session?.processing != nil }
    studio.stopProcessing(.full)
    #expect(studio.session?.processing == nil && studio.session?.canRestart(.full) == true)
    studio.select(.draft)
    #expect(studio.canExport(.stems))
    studio.select(.full, restart: true)
    #expect(studio.quality == .full && studio.session?.running == true)
    studio.deleteStems(.draft, from: item)
    try await waitUntil { !studio.updatingLibrary }
    #expect(studio.quality == .full && studio.session?.running == true)
    #expect(studio.entries.first?[.draft] == nil && studio.session?.canRestart(.draft) == true)
    studio.deleteStems(.full, from: item)
    try await waitUntil { !studio.updatingLibrary }
    #expect(studio.session?.running == false && studio.session?.processing == nil)
    #expect(studio.session?.stemBars.isEmpty == true && studio.session?.ranges.isEmpty == true)
    #expect(!studio.canExport(.stems) && studio.position == PCM.sampleRate * 9 && studio.strips[1].mute)
    studio.close()
    await studio.refreshLibrary()
    studio.open(try #require(studio.entries.first))
    for mode in Quality.allCases {
        studio.select(mode)
        #expect(studio.session?.running == false && studio.session?.canRestart(mode) == true)
        #expect(studio.session?.entry[mode] == nil)
    }
    studio.select(.full, restart: true)
    #expect(studio.session?.running == true && studio.quality == .full)
    #expect(studio.session?.entry[.draft] == nil && studio.session?.entry[.full] != nil)
    studio.close()
    studio.deleteStems(.full, from: item)
    try await waitUntil { !studio.updatingLibrary }
    #expect(studio.session == nil && studio.entries.first?[.full] == nil)
    studio.open(item)
    studio.select(.draft, restart: true)
    try await waitUntil { studio.canExport(.stems) }
    #expect(studio.session?.canRestart(.full) == true && studio.error == nil)
}

@Test(.enabled(if: environment["STEMWISE_RESOURCES"] != nil))
@MainActor func invalidReplacementAndClosePreserveRecording() async throws {
    let assets = try #require(environment["STEMWISE_RESOURCES"])
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let raw = dir.appendingPathComponent(UUID().uuidString + ".wav")
    let bad = dir.appendingPathComponent("bad.wav")
    try (WAV.header(frames: 1024) + Data(count: 4096)).write(to: raw)
    try Data("not audio".utf8).write(to: bad)
    let library = Library(at: dir.appending(path: "Library"), legacyRecordings: dir)
    let studio = Studio(resources: URL(fileURLWithPath: assets), library: library)
    defer { studio.close() }
    await studio.refreshLibrary()
    let saved = try #require(studio.entries.first)
    #expect(saved.title.hasPrefix("Recording at ") && saved.recording)
    studio.open(saved)
    try #require(studio.canExport(.recording))
    studio.open(bad)
    let deadline = Date(timeIntervalSinceNow: 10)
    while studio.error == nil {
        try #require(Date() < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(studio.selectedID == saved.id && studio.canExport(.recording))
    #expect(studio.entries.count == 1)
    #expect(try await library.entries().count == 1)
    studio.close()
    await studio.refreshLibrary()
    studio.open(try #require(studio.entries.first))
    #expect(studio.canExport(.recording))
    #expect(!FileManager.default.fileExists(atPath: raw.path))
}

@MainActor @Test func sidebarScrollsAndFolderDropsAreRejected() async throws {
    _ = NSApplication.shared
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = Library(at: dir)
    let studio = Studio(resources: dir, library: library)
    defer { studio.close() }
    let wav = WAV.header(frames: 32) + Data(count: 32 * WAV.frameBytes)
    for i in 0..<10 {
        let item = Separation(title: "Take \(i)", quality: .full, frames: 32, bars: [0], stemBars: Array(repeating: [0], count: 4))
        let folder = try library.create(item)
        let stems = item.stems(.full, in: folder)
        try FileManager.default.createDirectory(at: stems, withIntermediateDirectories: false)
        for url in WAV.stemURLs(in: stems) { try wav.write(to: url) }
    }
    await studio.refreshLibrary()
    let entry = try #require(studio.entries.last)
    studio.open(entry)
    let deadline = Date(timeIntervalSinceNow: 10)
    func waitForLibrary() async throws {
        while studio.updatingLibrary {
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    studio.rename(entry, to: "A very long name that is still safe to use in the sidebar")
    try await waitForLibrary()
    #expect(studio.session?.entry.title.hasPrefix("A very long name") == true)
    #expect(studio.entries.count == 10)
    #expect(studio.entries.last?.id == entry.id && studio.selectedID == entry.id)
    let host = NSHostingView(rootView: Mixer(studio: studio))
    #expect(host.fittingSize.width > 900 && host.fittingSize.height < 500)
    let newest = try #require(studio.entries.first)
    studio.remove(newest)
    try await waitForLibrary()
    #expect(studio.entries.count == 9 && studio.selectedID == entry.id)
    #expect(try await library.entries().map(\.id) == studio.entries.map(\.id))
    let folder = entry.stems(.full, in: dir.appending(path: entry.id.uuidString))
    #expect(!studio.open(folder))
    #expect(!studio.open(URL(fileURLWithPath: folder.path, isDirectory: false)))
    #expect(studio.error == nil && studio.selectedID == entry.id && studio.canExport(.stems))
    #expect(!studio.busy && studio.entries.count == 9)
    #expect(try await library.entries().count == 9)
}

@Test func gainLabelsShowTheSignOfBoostsAndCuts() {
    #expect(FaderScale.label(12) == "+12.0 dB")
    #expect(FaderScale.label(1) == "+1.0 dB")
    #expect(FaderScale.label(0) == "0.0 dB")
    #expect(FaderScale.label(-1) == "-1.0 dB")
    #expect(FaderScale.label(Strip.limits.lowerBound) == "−∞ dB")
}

@Test func horizontalFaderSnapsToUnityAndPreservesDecibelRange() {
    #expect(FaderScale.level(-1) == Strip.limits.lowerBound)
    #expect(FaderScale.level(2) == Strip.limits.upperBound)
    #expect(FaderScale.level(0.74) == 0 && FaderScale.level(0.76) == 0)
    for db: Float in [-60, -48, -24, -12, -6, 0, 6, 12] {
        #expect(abs(FaderScale.level(FaderScale.fraction(db)) - db) < 0.001)
    }
}

@Test(.enabled(if: environment["STEMWISE_RESOURCES"] != nil))
@MainActor func recordingKeepsBothQualitiesAndItsOriginal() async throws {
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent(UUID().uuidString + ".wav")
    try (WAV.header(frames: 2048) + Data(count: 8192)).write(to: file)
    let resources = try #require(environment["STEMWISE_RESOURCES"])
    let library = Library(at: dir.appending(path: "Library"), legacyRecordings: dir)
    let studio = Studio(resources: URL(fileURLWithPath: resources), library: library)
    defer { studio.close() }
    await studio.refreshLibrary()
    let entry = try #require(studio.entries.first)
    studio.open(entry)
    let deadline = Date(timeIntervalSinceNow: 20)
    for quality in Quality.allCases {
        studio.select(quality)
        while studio.session?.complete != true {
            if let error = studio.error { throw AudioFailure(error) }
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(studio.quality == quality && studio.canExport(.recording))
        #expect(studio.entries.count == 1 && studio.selectedID == entry.id)
    }
    studio.select(.draft)
    #expect(studio.quality == .draft && studio.canExport(.stems))
    studio.close()
    await studio.refreshLibrary()
    let saved = try #require(studio.entries.first)
    #expect(saved.finished(.draft) && saved.finished(.full))
    studio.open(saved)
    #expect(studio.quality == .full && studio.canExport(.recording))
    studio.select(.draft)
    #expect(studio.quality == .draft && studio.canExport(.recording))
}

@MainActor @Test func libraryFileSizeKeepsTrailingZeroAtWholeMegabytes() {
    let before = LibrarySidebar.fileSize(5_900_000)
    let whole = LibrarySidebar.fileSize(6_000_000)
    let after = LibrarySidebar.fileSize(6_100_000)
    #expect(whole.compactMap(\.wholeNumberValue) == [6, 0])
    #expect(before.count == whole.count && whole.count == after.count)
    #expect(LibrarySidebar.fileSize(5_999_999) == whole)
}

@MainActor @Test func libraryThumbnailsUseTrackDynamicsAndStableColors() throws {
    func icon(_ id: UUID, _ bars: [Float]) -> LibraryWaveform {
        LibraryWaveform(id: id, levels: Waveform.thumbnail(bars))
    }
    let ids = try ["14", "53", "88", "DA"].map { prefix in
        try #require(UUID(uuidString: prefix + "000000-0000-4000-8000-000000000000"))
    }
    // The same maximum in every section used to hide quieter passages.
    let dynamics: [Float] = [0.8, 0.9, 0.96, 0.92, 0.84, 0.8, 0.94, 0.97, 0.95, 0.9, 0.88, 0.95, 0.82]
    let bars = dynamics.flatMap { [Float(1), $0, $0, $0] }
    let first = ids[0]
    let a = icon(first, bars)
    let b = icon(ids[1], bars)
    let reversed = icon(first, bars.reversed())
    let colors = ids.map { icon($0, bars).color }
    #expect(colors == Stem.allCases.map(\.waveformColor))
    #expect(a.color != b.color && a.color == reversed.color)
    #expect(a.levels == b.levels)
    #expect(a.levels[7] - a.levels[0] > 0.6)
    #expect(abs(reversed.levels[5] - a.levels[7]) < 0.001)
    #expect(icon(first, []).levels.isEmpty)
    #expect(icon(first, [0]).levels.allSatisfy { $0 == 0 })
    if environment["STEMWISE_PREVIEW"] != nil {
        let thumbnails = [
            a, icon(ids[1], bars.reversed()),
            icon(ids[2], [0.2, 0.4, 0.9, 1, 0.9, 0.35, 0.7, 0.9, 0.6, 0.4, 0.2, 0.1, 0]),
            icon(ids[3], [0.2, 0.9, 0.7, 1, 0.6, 0.3, 0.2, 0.9, 0.7, 0.95, 0.8, 0.9, 0.2])
        ]
        let view = HStack(spacing: 10) {
            ForEach(thumbnails.indices, id: \.self) { i in
                thumbnails[i].frame(width: 26, height: 21).frame(width: 34, height: 32)
                    .background(Recess(radius: 8, depth: 2))
            }
        }.padding(12).background(Enamel.sidebar)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 4
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ".build/preview-thumbnails.png"))
    }
}

@MainActor @Test func processingBandSpansOnlyTheActiveInterval() throws {
    let view = ProcessingBand(range: 20..<45, frames: 100).frame(width: 200, height: 80)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    let pixels = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    for y in [0, 40, 79] {
        let visible = (0..<200).filter { (pixels.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0 }
        #expect(visible == Array(40..<90))
    }
}

@MainActor @Test func recordingFillsTwentySecondsThenFitsTheEntireTake() throws {
    let rate = PCM.sampleRate
    for seconds in [0, 1, 5, 10, 19, 20, 21, 60, 300] {
        let timeline = RecordingTimeline(frames: seconds * rate, barFrames: rate)
        #expect(timeline.duration == max(20, seconds) * rate)
        #expect(timeline.span == min(1, CGFloat(seconds) / 20))
        #expect(abs(timeline.step * CGFloat(seconds) - timeline.span) < 0.00001)
        let view = WaveformView(bars: Array(repeating: 0.75, count: seconds), color: .white, live: timeline)
            .frame(width: 200, height: 32)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let pixels = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let visible = (0..<200).filter { (pixels.colorAt(x: $0, y: 16)?.alphaComponent ?? 0) > 0.5 }
        #expect(visible == Array(0..<min(200, 10 * seconds)))
    }
}

@MainActor @Test func waveformIsContinuousAcrossBufferingBoundaries() throws {
    let view = WaveformView(
        bars: [0.7, 0, 0.8, 1], color: .white, frames: 100, ranges: IndexSet(integersIn: 10..<60)
    ).frame(width: 100, height: 32)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    let pixels = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    func alpha(_ x: Int, _ y: Int) -> CGFloat {
        pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0
    }
    #expect((0..<200).allSatisfy { alpha($0, 32) > 0 })
    #expect(alpha(119, 32) > 0.9 && alpha(120, 32) < 0.5)
    #expect(alpha(75, 24) == 0 && alpha(75, 40) == 0)
    #expect(alpha(180, 12) > 0 && alpha(180, 52) > 0)
}

@MainActor @Test func qualityRingFillsClockwiseFromTheTop() throws {
    let renderer = ImageRenderer(content: QualityRing(percent: 50).foregroundStyle(.white).padding(2))
    renderer.scale = 2
    let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    let mid = image.pixelsHigh / 2
    let filled = try #require(image.colorAt(x: mid + 11, y: mid))
    let track = try #require(image.colorAt(x: mid - 11, y: mid))
    #expect(filled.alphaComponent > 0.9)
    #expect(track.alphaComponent > 0 && track.alphaComponent < 0.3)
    #expect(image.colorAt(x: mid, y: mid)?.alphaComponent == 0)
}
