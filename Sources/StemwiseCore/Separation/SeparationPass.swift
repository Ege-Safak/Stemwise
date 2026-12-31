import Foundation

// Publish only complete, crossfaded ranges. The same condition protects input
// growth, playback priority, cancellation and output progress.
final class SeparationPass: @unchecked Sendable {
    private let condition = NSCondition()
    private var available = 0
    private var eof = false
    private var cancelled = false
    private var position = 0
    private var processing: Range<Int>?
    private var written: IndexSet
    private var stemBars = [[Float]]()
    private var displayFrames = 0
    private var outcome: Result<Void, Error>?

    init(written: IndexSet = []) { self.written = written }

    convenience init(
        model: Model, mix: URL, output: URL, position: Int = 0, resume: PassProgress? = nil, shift: Int = 0
    ) {
        self.init(written: resume?.ranges ?? [])
        stemBars = resume?.stemBars ?? []
        self.position = position
        InferenceThread.shared.submit { [self] in
            guard !condition.withLock({ cancelled }) else { return }
            let result = Result {
                let input = try StereoInput(mix)
                let files = try WAV.stemURLs(in: output).map { try FileHandle(forWritingTo: $0) }
                defer {
                    try? input.close()
                    for file in files { try? file.close() }
                }
                let processor = WindowProcessor(model.quality, shift: resume?.shift ?? shift)
                // Avoid loading weights for cancelled imports and silent passes.
                var predict: InferenceThread.Predict?
                try process(input: input, output: files, processor: processor) { data in
                    if let predict { return try predict(data) }
                    let loaded = try InferenceThread.load(model)
                    predict = loaded
                    return try loaded(data)
                }
                guard let frames = condition.withLock({ cancelled ? nil : self.written.count }) else { return }
                for file in files { try WAV.finish(file, frames: frames) }
            }
            condition.withLock { outcome = result }
        }
    }

    @discardableResult
    func cancel() -> (ranges: IndexSet, bars: [[Float]]) {
        condition.withLock {
            cancelled = true
            processing = nil
            condition.signal()
            return (written, stemBars)
        }
    }

    func prioritize(_ position: Int) {
        condition.withLock {
            self.position = max(0, position)
            condition.signal()
        }
    }

    func update(frames: Int, decoded: Bool) throws
        -> (ranges: IndexSet, bars: [[Float]], displayFrames: Int, processing: Range<Int>?, complete: Bool)
    {
        try condition.withLock {
            if frames != available || decoded != eof {
                available = frames
                eof = decoded
                condition.signal()
            }
            try outcome?.get()
            return (written, stemBars, displayFrames, processing, outcome != nil)
        }
    }

    // Keep the last seek as the anchor, even while waiting for the decoder.
    // Move forward from the playhead. Only wrap once the decoder reaches EOF.
    // Called with the condition locked.
    private var target: Int? {
        guard written.count < available else { return nil }
        if position < available {
            guard let ready = written.rangeView.first(where: { $0.contains(position) }) else { return position }
            if ready.upperBound < available { return ready.upperBound }
        }
        guard eof else { return nil }
        // IndexSet merges adjacent ranges, so the end of a finished intro
        // is always the earliest unfinished frame.
        if let first = written.rangeView.first, first.lowerBound == 0 { return first.upperBound }
        return 0
    }

    private func next(_ processor: WindowProcessor) -> (start: Int, frames: Int, range: Range<Int>)? {
        condition.withLock {
            while !cancelled {
                if eof && written.count == available { return nil }
                if let target {
                    let start = processor.start(for: target)
                    if eof || start + processor.quality.window <= available {
                        let range = max(0, start)..<min(available, start + processor.quality.step)
                        processing = range
                        return (start, available, range)
                    }
                }
                condition.wait()
            }
            return nil
        }
    }

    private enum Redirect: Error { case seek }

    func process(
        input: StereoInput, output: [FileHandle], processor: WindowProcessor,
        infer: (Data) throws -> [Float]
    ) throws {
        var processor = processor
        var waves = Stem.allCases.map { _ in Waveform() }
        let restored = stemBars
        while let window = next(processor) {
            let samples: [Float]
            do {
                samples = try processor.samples(from: input, at: window.start, frames: window.frames) { data in
                    // A jump can need two predictions. Let a running Metal call finish,
                    // but never start the second one for an abandoned segment.
                    try condition.withLock {
                        if cancelled { throw CancellationError() }
                        guard let target, window.range.contains(target) else { throw Redirect.seek }
                    }
                    return try infer(data)
                }
            } catch Redirect.seek {
                condition.withLock { processing = nil }
                continue
            }
            if condition.withLock({ cancelled }) { return }
            let start = window.range.lowerBound
            let emit = window.range.count
            try WAV.writeStems(samples, at: start, count: emit, to: output)
            let total = condition.withLock { available }
            for i in waves.indices {
                waves[i].addStem(samples, stem: i, start: start, count: emit)
                waves[i].updateBars(frames: total, changed: window.range)
            }
            var bars = waves.map(\.bars)
            for i in bars.indices where i < restored.count && bars[i].count == restored[i].count {
                bars[i] = zip(bars[i], restored[i]).map(max)
            }
            condition.withLock {
                stemBars = bars
                displayFrames = total
                written.insert(integersIn: window.range)
                processing = nil
            }
        }
    }
}
