import Foundation
import Testing

@testable import StemwiseCore

private func echo(_ data: Data) -> [Float] {
    data.withUnsafeBytes { raw in
        let stereo = raw.bindMemory(to: Float.self)
        return (0..<(stereo.count / 2 * PCM.channels)).map { stereo[($0 / PCM.channels) * 2 + $0 % 2] }
    }
}

@Test func overlappingWindowsPreserveEveryFrame() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = dir.appending(path: "mix.wav")
    for mode in Quality.allCases {
        let size = mode.window
        let step = mode.step
        let shift = mode == .draft ? 22_050 : 0
        for length in [1, step - shift, step + 1, size - shift, size + 1, step * 3 + 73] {
            let input = (0..<length * 2).map { Int16(($0 % 7000) - 3500) }
            try writeStereo(input, to: mix)
            let source = try StereoInput(mix)
            let target = try createStems(in: dir)
            defer {
                try? source.close()
                for file in target { try? file.close() }
            }
            let pass = SeparationPass()
            let streaming = mode == .draft && length >= size - shift
            _ = try pass.update(frames: streaming ? size - shift : length, decoded: !streaming)
            var lengths = [Int]()
            let grid = WindowProcessor(mode, shift: shift)
            try pass.process(input: source, output: target, processor: grid) { data in
                lengths.append(data.count / PCM.floatStereoBytes)
                _ = try pass.update(frames: length, decoded: true)
                return echo(data)
            }
            if mode == .draft {
                #expect(lengths == Array(repeating: size, count: (length + shift + step - 1) / step))
            } else {
                let margin = length > size ? step : 0
                let expected = stride(from: -margin, to: length, by: step).map { min(size, length + margin - $0) }
                #expect(lengths == expected)
            }
            let expected = input.withUnsafeBytes { Data($0) }
            for url in WAV.stemURLs(in: dir) {
                let bytes = try Data(contentsOf: url)
                #expect(bytes.dropFirst(WAV.headerBytes) == expected)
            }
        }
    }
}

@Test func draftCentersTheShortFinalWindowAndRejectsInvalidPredictions() throws {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try writeStereo([1, -1, 2, -2, 3, -3], to: url)
    let input = try StereoInput(url)
    defer { try? input.close() }
    var processor = WindowProcessor(.draft, shift: 0)
    let size = Quality.draft.window
    #expect(throws: AudioFailure.self) {
        _ = try processor.samples(from: input, at: 0, frames: 3) { data in
            let pad = (size - 3) / 2
            let expected = [1, -1, 2, -2, 3, -3].map { Float($0) / 32768 }
            var padded = [Float](repeating: 0, count: size * 2)
            padded.replaceSubrange(2 * pad..<(2 * pad + 6), with: expected)
            #expect(padded.withUnsafeBytes { Data($0) } == data)
            return Array(repeating: .nan, count: size * PCM.channels)
        }
    }
}

@Test func fullUsesReflectedEdgesAndNormalizedRamps() throws {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let hop = Quality.full.step
    let fade = Quality.full.window / 10
    let n = 3 * hop
    try writeStereo((0..<n * 2).map { Int16($0 % 3000) }, to: url)
    let input = try StereoInput(url)
    defer { try? input.close() }
    for frames in [hop + fade, 2 * hop, n] {
        var processor = WindowProcessor(.full)
        var calls = 0
        let block = try processor.samples(from: input, at: frames == n ? 0 : hop, frames: frames) { data in
            if calls == 0 && frames == n {
                let mirrored = try input.read(at: hop, count: 1)
                #expect(data.prefix(PCM.floatStereoBytes) == mirrored)
            }
            defer { calls += 1 }
            return Array(repeating: Float(calls) / 8, count: data.count / PCM.floatStereoBytes * PCM.channels)
        }
        #expect(calls == 2)
        #expect(block[0] == 0)
        let t = Float(fade / 2) / Float(fade - 1)
        #expect(abs(block[fade / 2 * PCM.channels] - t / (1 + t) / 8) < 1e-6)
        #expect(block[(fade - 1) * PCM.channels] == 0.0625)
        #expect(block.last == (frames == n ? 0.125 : 0.0625))
    }
}

@Test func prioritizedWindowsMatchSequentialOutput() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = dir.appending(path: "mix.wav")
    let frames = 837_907
    try writeStereo((0..<frames * 2).map { Int16($0 % 3000) }, to: mix)

    func process(_ mode: Quality, priority: Int?) throws -> [Data] {
        let source = try StereoInput(mix)
        let target = try createStems(in: dir)
        defer {
            try? source.close()
            for file in target { try? file.close() }
        }
        let pass = SeparationPass()
        if let priority { pass.prioritize(priority) }
        _ = try pass.update(frames: frames, decoded: true)
        let grid = WindowProcessor(mode, shift: 9427)
        var calls = 0
        try pass.process(input: source, output: target, processor: grid) { data in
            calls += 1
            if priority == frames && calls == 1 {
                let status = try pass.update(frames: frames, decoded: true)
                #expect(status.processing?.lowerBound == 0)
            }
            if priority == frames / 2 && calls == 3 { pass.prioritize(42) }
            let first = data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            return Array(repeating: first, count: data.count / PCM.floatStereoBytes * PCM.channels)
        }
        if priority == frames - 1 {
            #expect(calls == (mode == .full ? 6 : 4))
        }
        let progress = try pass.update(frames: frames, decoded: true)
        #expect(progress.ranges == IndexSet(integersIn: 0..<frames))
        return try WAV.stemURLs(in: dir).map { try Data(contentsOf: $0) }
    }

    for mode in Quality.allCases {
        let sequential = try process(mode, priority: nil)
        for position in [frames / 2, frames - 1, frames] {
            let reordered = try process(mode, priority: position)
            #expect(reordered == sequential)
        }
    }
}

@Test func seekDuringOverlapSkipsAbandonedPredictionAndFillsFromLatestPosition() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = dir.appending(path: "mix.wav")
    for mode in Quality.allCases {
        let step = mode.step
        let shift = mode == .draft ? 9427 : 0
        let grid = WindowProcessor(mode, shift: shift)
        func block(_ i: Int) -> Range<Int> {
            max(0, i * step - shift)..<((i + 1) * step - shift)
        }
        let frames = block(5).lowerBound + 73
        try writeStereo(Array(repeating: 42, count: frames * 2), to: mix)
        let source = try StereoInput(mix)
        let files = try createStems(in: dir)
        defer {
            try? source.close()
            for file in files { try? file.close() }
        }
        // Simulate resuming with islands of already playable audio.
        var saved = IndexSet(integersIn: block(2))
        saved.insert(integersIn: block(4))
        let pass = SeparationPass(written: saved)
        pass.prioritize(block(1).lowerBound)
        _ = try pass.update(frames: frames, decoded: true)
        var targets = [Range<Int>]()
        try pass.process(input: source, output: files, processor: grid) { data in
            let status = try pass.update(frames: frames, decoded: true)
            let active = try #require(status.processing)
            #expect(!status.ranges.intersects(integersIn: active))
            if targets.isEmpty {
                pass.prioritize(frames)
                pass.prioritize(block(2).lowerBound + 7)
            } else if targets.count == 1 {
                #expect(status.ranges == saved)
                #expect(active == block(3))
            }
            if targets.last != active { targets.append(active) }
            return echo(data)
        }
        #expect(targets == [block(1), block(3), block(5).lowerBound..<frames, block(0), block(1)])
        let end = try pass.update(frames: frames, decoded: true)
        #expect(end.processing == nil && end.ranges.count == frames)
    }
}

@Test func wrapSkipsFinishedIntroAndFillsGapsInOrder() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = dir.appending(path: "mix.wav")
    for mode in Quality.allCases {
        let step = mode.step
        let frames = 6 * step
        try writeStereo(Array(repeating: 42, count: frames * 2), to: mix)
        let source = try StereoInput(mix)
        let files = try createStems(in: dir)
        defer {
            try? source.close()
            for file in files { try? file.close() }
        }
        var saved = IndexSet(integersIn: 0..<step)
        saved.insert(integersIn: (2 * step)..<(3 * step))
        let pass = SeparationPass(written: saved)
        pass.prioritize(4 * step + 1)
        _ = try pass.update(frames: frames, decoded: true)
        var order = [Int]()
        try pass.process(input: source, output: files, processor: WindowProcessor(mode, shift: 0)) { data in
            let status = try pass.update(frames: frames, decoded: true)
            let active = try #require(status.processing)
            try #require(!status.ranges.intersects(integersIn: active))
            let index = active.lowerBound / step
            if order.last != index { order.append(index) }
            return echo(data)
        }
        #expect(order == [4, 5, 1, 3])
        #expect(try pass.update(frames: frames, decoded: true).ranges.count == frames)
    }
}

@Test func seekWaitsForEnoughDecodedContext() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mix = dir.appending(path: "mix.wav")
    let step = Quality.draft.step
    let frames = 4 * step
    try writeStereo(Array(repeating: 42, count: frames * 2), to: mix)
    let source = try StereoInput(mix)
    let files = try createStems(in: dir)
    defer {
        try? source.close()
        for file in files { try? file.close() }
    }
    let pass = SeparationPass()
    pass.prioritize(2 * step + 1)
    _ = try pass.update(frames: 3 * step, decoded: false)
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) {
        _ = try? pass.update(frames: frames, decoded: true)
    }
    try pass.process(input: source, output: files, processor: WindowProcessor(.draft, shift: 0)) { data in
        let status = try pass.update(frames: frames, decoded: true)
        if status.ranges.isEmpty { #expect(status.processing == (2 * step)..<(3 * step)) }
        return echo(data)
    }
}

@Test func waveformDefersPartialBlocksUntilEndOfInput() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    var samples = Array(repeating: Int16.zero, count: (PCM.peakFrames + 1) * 2)
    samples[1] = -16384
    samples[samples.count - 2] = 24576
    try writeStereo(samples, to: url)
    let input = try StereoInput(url)
    defer { try? input.close() }

    var waveform = Waveform()
    try waveform.read(from: input, frames: PCM.peakFrames + 1, decoded: false)
    #expect(waveform.peaks == [0.5])
    try waveform.read(from: input, frames: PCM.peakFrames + 1, decoded: true)
    #expect(waveform.peaks == [0.5, 0.75])
    #expect(waveform.bars.count == 2)

    var live = Waveform()
    try live.read(from: input, frames: 1, decoded: false, live: true)
    #expect(live.coveredFrames == 1 && live.peaks == [0.5])
    try live.read(from: input, frames: PCM.peakFrames + 1, decoded: false, live: true)
    #expect(live.liveBarFrames == PCM.peakFrames && live.bars == waveform.bars)
}

@Test func livePeaksStayOnTheTimelineAndFinalizeLikeAnImport() {
    var live = Waveform()
    var reference = Waveform()
    var samples = Array(repeating: Float.zero, count: PCM.peakFrames)
    var maxCount = 0
    for i in 0..<10_003 {
        samples[0] = i == 37 || i == 4096 || i == 10_002 ? 0.25 : 0
        let start = live.coveredFrames
        samples.withUnsafeBufferPointer {
            live.append($0)
            reference.append($0)
        }
        live.updateLiveBars(from: start)
        maxCount = max(maxCount, live.bars.count)
        if [37, 1025, 2049, 4097, 8193].contains(i) {
            let first = 37 * samples.count / 2
            #expect(live.bars.firstIndex(of: 0.5) == first / live.liveBarFrames)
            #expect(live.bars.count == (live.coveredFrames + live.liveBarFrames - 1) / live.liveBarFrames)
        }
    }
    #expect(maxCount <= Waveform.maxWidth * 2 && live.peaks.count <= Waveform.maxWidth * 4)
    #expect(live.bars.last == 0.5)
    live.updateBars(frames: live.coveredFrames)
    reference.updateBars(frames: reference.coveredFrames)
    #expect(live.liveBarFrames == 0 && live.bars == reference.bars)
}

@Test func stemPeaksFollowTheSameTimelineAcrossSeeks() {
    let block = PCM.peakFrames
    let count = Stem.allCases.count * block
    let cut = 3 * block + 17
    var samples = [Float](repeating: 0, count: count * PCM.channels)
    for stem in Stem.allCases.indices {
        let index = (stem * block + 10) * PCM.channels + 2 * stem + stem % 2
        samples[index] = 0.5
    }
    let first = Array(samples.prefix(cut * PCM.channels))
    let last = Array(samples.dropFirst(cut * PCM.channels))
    for stem in Stem.allCases.indices {
        var wave = Waveform()
        wave.addStem(last, stem: stem, start: cut, count: count - cut)
        wave.addStem(first, stem: stem, start: 0, count: cut)
        wave.updateBars(frames: count)
        #expect(wave.peaks == Stem.allCases.indices.map { $0 == stem ? Float(0.5) : 0 })
        #expect(wave.bars.firstIndex(where: { $0 > 0 }) == stem * wave.bars.count / Stem.allCases.count)
    }
}

@Test func longWaveformsStayBoundedAndAlignedAcrossSeeks() {
    let hour = PCM.sampleRate * 3600
    let block = PCM.peakFrames
    let samples = [Float](repeating: 0.25, count: PCM.channels)
    var wave = Waveform()
    for frame in [hour - 1, hour / 2, 0, block - 1, hour / 4] {
        wave.addStem(samples, stem: 0, start: frame, count: 1)
        wave.updateBars(frames: hour, changed: frame..<(frame + 1))
        var whole = wave
        whole.updateBars(frames: hour)
        #expect(wave.bars == whole.bars)
    }
    #expect(wave.peaks.count <= Waveform.maxWidth * 4)
    #expect(wave.bars.indices.filter { wave.bars[$0] > 0 } == [0, 128, 256, 511])
}

@Test func growingWaveformRetainsPeaksAcrossBlockMerges() {
    let block = PCM.peakFrames
    var chunk = [Float](repeating: 0, count: 2 * block)
    var streaming = Waveform()
    var fixed = Waveform()
    let length = 5001 * block
    fixed.updateBars(frames: length)
    for i in 0..<5001 {
        chunk[0] = i == 0 || i == 2048 || i == 5000 ? 0.25 : 0
        chunk.withUnsafeBufferPointer {
            streaming.append($0)
            fixed.append($0)
        }
        let changed = (i * block)..<((i + 1) * block)
        streaming.updateBars(frames: changed.upperBound, changed: changed)
        fixed.updateBars(frames: length, changed: changed)
    }
    #expect(streaming.coveredFrames == length && streaming.peaks.count <= Waveform.maxWidth * 4)
    #expect(streaming.bars == fixed.bars)
    #expect(streaming.bars.filter { $0 == 0.5 }.count == 3)
}

@Test func silentPassNeedsNoPredictionAndNonfiniteChannelsFail() throws {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try writeStereo(Array(repeating: 0, count: 2000), to: url)
    let input = try StereoInput(url)
    defer { try? input.close() }
    for mode in Quality.allCases {
        var processor = WindowProcessor(mode)
        let samples = try processor.samples(from: input, at: 0, frames: 1000) { _ in
            Issue.record("Silent window reached inference")
            return []
        }
        #expect(samples == Array(repeating: 0, count: 1000 * PCM.channels))
    }
    for channel in 0..<PCM.channels {
        var samples = Array(repeating: Float.zero, count: PCM.channels)
        samples[channel] = channel.isMultiple(of: 2) ? .nan : .infinity
        #expect(throws: AudioFailure.self) { try WindowProcessor.limit(&samples, frames: 1) }
    }
}
