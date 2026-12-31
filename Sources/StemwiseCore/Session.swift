import Foundation

package enum AudioInput {
    case file(URL)
    case system(AudioSource)
    case saved(Separation, URL)
}

package enum Export: Sendable {
    case recording, stems
}

// The library owns the source. A session only runs the selected pass.
final class Session {
    private(set) var entry: Separation
    var recording: Bool { entry.recording }
    let directory: URL
    private var source: URL { directory.appending(path: "Source.wav") }
    private let resources: URL
    private let ffmpeg: FFmpeg
    private let storage: Storage
    private var input: StereoInput?
    private var decoder: Process?
    private var capture: AudioSource?
    private(set) var capturing = false
    private var waveform = Waveform()
    private static let previewFrames = 3 * PCM.sampleRate
    private(set) var stemBars = [[Float]]()
    private(set) var displayFrames = 0
    var hasSource: Bool { entry.hasSource }
    private(set) var invalidInput = false
    private var output: Output?
    private var closed = false
    private var checkedFrames = 0
    private(set) var warning: String?

    private struct Output {
        let url: URL
        let readers: [FileHandle]
        var worker: SeparationPass?
    }

    private(set) var quality: Quality = .draft
    var frames: Int { entry.frames }
    private(set) var ranges = IndexSet()
    private(set) var processing: Range<Int>?
    var ready: Int { ranges.count }
    var running: Bool { output?.worker != nil }
    var decoded: Bool { decoder == nil }
    private var waitingForRecording: Bool { recording && !decoded }
    var separationFailed: Bool { !closed && !waitingForRecording && output == nil && !entry.isStopped(quality) }
    var complete: Bool { output != nil && entry.finished(quality) }
    var bars: [Float] { waveform.bars }
    var liveBarFrames: Int? { waitingForRecording ? waveform.liveBarFrames : nil }
    var needsPolling: Bool {
        !closed
            && (!decoded || (input != nil && waveform.coveredFrames < frames) || running)
    }

    init(
        _ audio: AudioInput, resources: URL, library: Library = Library(), storage: Storage = Storage()
    ) throws {
        self.resources = resources
        self.storage = storage
        switch audio {
        case .saved(let item, let folder):
            entry = item
            directory = folder
        case .file(let file):
            entry = Separation(title: file.deletingPathExtension().lastPathComponent, source: .file)
            directory = try library.create(entry)
        case .system(let tap):
            entry = .recording()
            directory = try library.create(entry)
            capture = tap
        }
        ffmpeg = FFmpeg(executable: resources.appendingPathComponent("ffmpeg"), directory: directory)

        if case .saved = audio {
            waveform = Waveform(bars: entry.bars)
            if entry.hasSource && entry.bars.isEmpty {
                let input = try StereoInput(source)
                self.input = input
                entry.frames = try input.frames()
                guard frames > 0 else { throw AudioFailure("The track is empty.") }
                try WAV.recover(source, frames: frames)
                entry.loadProgress(in: directory)
            }
            let mode = entry.quality ?? .draft
            if entry.finished(mode) {
                do {
                    try useSaved(mode)
                } catch {
                    guard mode == .full, entry.finished(.draft) else { throw error }
                    try useSaved(.draft)
                    warning = "Full could not be opened. " + error.localizedDescription
                }
                return
            }
        } else {
            do {
                guard try storage.available(directory) >= Storage.reserve else { throw Storage.full }
                try Data().write(to: source)
                input = try StereoInput(source)
                decoder = try ffmpeg.decode(audio, to: source)
                try capture?.start()
                capturing = capture != nil
            } catch {
                capture?.stop()
                if decoder?.isRunning == true { decoder?.terminate() }
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        if !waitingForRecording { startDraft() }
    }

    // The recording and any capture warning survive a missing or failed model.
    private func startDraft() {
        let sourceWarning = warning
        do {
            try begin(.draft)
            warning = sourceWarning
        } catch {
            warning = [sourceWarning, error.localizedDescription].compactMap { $0 }.joined(separator: " ")
        }
    }

    func stopCapture() {
        guard capturing else { return }
        capturing = false
        capture?.stop()
    }

    func rename(to name: String) throws {
        entry = try entry.renamed(to: name, in: directory)
    }

    private func useSaved(_ mode: Quality) throws {
        let url = entry.stems(mode, in: directory)
        let files = try WAV.stemURLs(in: url).map { try FileHandle(forReadingFrom: $0) }
        if let progress = entry[mode], !progress.complete {
            try progress.validatePartial(frames: frames, files: files)
        } else {
            for file in files {
                guard try WAV.matches(file, frames: frames) else {
                    throw AudioFailure("A saved stem is incomplete or has changed format.")
                }
            }
        }
        stopPass()
        quality = mode
        output = Output(url: url, readers: files, worker: nil)
        stemBars = entry[mode]?.stemBars ?? entry.stemBars
        displayFrames = frames
        ranges = entry[mode]?.ranges ?? IndexSet(integersIn: 0..<frames)
    }

    func begin(_ mode: Quality, position: Int = 0, restart: Bool = false) throws {
        guard !closed else { throw AudioFailure("This session has ended.") }
        guard !waitingForRecording else { throw AudioFailure("Wait for the recording to finish.") }
        if quality == mode && (running || complete) { return }
        if entry.finished(mode) {
            try useSaved(mode)
            return
        }
        // A plain quality switch can audition a stopped pass without running it.
        if entry.isStopped(mode) && !restart {
            if entry[mode] != nil { try useSaved(mode) }
            return
        }
        guard hasSource else { throw AudioFailure("This track has no source audio.") }
        guard mode == .draft || decoded else { throw AudioFailure("Wait for the source audio to finish.") }
        let model = try Model.load(mode, from: resources)
        let url = entry.stems(mode, in: directory)
        let readers = try prepare(model, in: url)
        try entry.setStopped(false, for: mode, in: directory)
        stopPass()
        quality = mode
        let progress = entry[mode]
        stemBars = progress?.stemBars ?? []
        ranges = progress?.ranges ?? []
        displayFrames = frames
        warning = nil
        let worker = SeparationPass(model: model, mix: source, output: url, position: position, resume: progress)
        output = Output(url: url, readers: readers, worker: worker)
    }

    private func prepare(_ model: Model, in url: URL) throws -> [FileHandle] {
        let mode = model.quality
        if decoded {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            guard try WAV.matches(file, frames: frames) else { throw AudioFailure("Invalid source WAV.") }
        }
        if let saved = try PassProgress.read(mode, in: directory, frames: frames) {
            let files = try WAV.stemURLs(in: url).map { try FileHandle(forUpdating: $0) }
            try saved.validateResume(model, frames: frames, files: files)
            try checkSpace(remaining: frames - saved.ready)
            entry[mode] = saved
            return files
        }

        // Only a newly created directory may receive empty WAV headers.
        try checkSpace(remaining: frames)
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            let files = try WAV.stemURLs(in: url).map { file in
                try WAV.header(frames: 0).write(to: file)
                return try FileHandle(forReadingFrom: file)
            }
            let initial = PassProgress(
                model: model.id, step: mode.step, shift: mode == .draft ? Int.random(in: 0...PCM.sampleRate / 2) : nil,
                ranges: [], stemBars: [], complete: false)
            try initial.save(mode, in: directory)
            entry[mode] = initial
            return files
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    func stopProcessing(_ mode: Quality) throws {
        guard mode == quality, running else { return }
        try entry.setStopped(true, for: mode, in: directory)
        cancelWorker()
    }

    func deleteStems(_ mode: Quality) throws {
        guard !closed, decoded else { throw AudioFailure("Wait for the source audio to finish.") }
        try stopProcessing(mode)
        try entry.deleteStems(mode, in: directory)
        guard mode == quality else { return }
        stopPass()
        ranges = []
        stemBars = []
        displayFrames = 0
        let other: Quality = mode == .draft ? .full : .draft
        if entry.finished(other) { try useSaved(other) }
    }

    private func cancelWorker() {
        processing = nil
        guard let last = output?.worker?.cancel() else { return }
        output?.worker = nil
        if last.ranges != entry[quality]?.ranges {
            ranges = last.ranges
            stemBars = last.bars
            do { try checkpoint(last.ranges, complete: false) } catch { warning = error.localizedDescription }
        }
    }

    private func stopPass() {
        cancelWorker()
        guard let output else { return }
        for file in output.readers { try? file.close() }
        self.output = nil
    }

    private func checkpoint(_ written: IndexSet, complete: Bool) throws {
        guard var next = entry[quality] else { throw AudioFailure("Missing separation progress.") }
        next.ranges = written
        next.stemBars = stemBars
        next.complete = complete
        try next.save(quality, in: directory)
        entry[quality] = next
    }

    private func checkSpace(remaining: Int) throws {
        let needed = remaining * WAV.frameBytes * Stem.allCases.count
        guard try storage.available(directory) - Storage.reserve >= needed else { throw Storage.full }
    }

    private func updateDecoder(_ decoder: Process, input: StereoInput) throws {
        if capture?.failure != nil { stopCapture() }
        do {
            if try ffmpeg.succeeded(decoder, "Audio could not be decoded.") {
                self.decoder = nil
                if capturing {
                    stopCapture()
                    warning = "Recording stopped unexpectedly."
                }
            }
        } catch {
            guard recording, try input.frames() > 0 else { throw error }
            stopCapture()
            self.decoder = nil
            warning = "Recording ended early. \(error.localizedDescription)"
        }
        // The writer can report an error while draining after Stop.
        if let problem = capture?.failure { warning = problem.localizedDescription }
        if decoded { capture = nil }
        entry.frames = try input.frames()
        if decoded && frames == 0 {
            throw AudioFailure(warning ?? "No audio received. Check the input or system audio permission.")
        }
        if decoded { try WAV.finish(input.url, frames: frames) }
        if frames - checkedFrames >= PCM.sampleRate || decoded {
            checkedFrames = frames
            if try storage.available(directory) < Storage.reserve {
                if !recording { throw Storage.full }
                stopCapture()
                warning = "Recording stopped. " + Storage.full.localizedDescription
            }
        }
    }

    private func updateSource() throws {
        guard let input else { return }
        if let decoder {
            do { try updateDecoder(decoder, input: input) } catch {
                invalidInput = !recording || (try? input.frames()) == 0
                throw error
            }
        }
        if waveform.coveredFrames < frames {
            let previous = waveform.coveredFrames
            try waveform.read(from: input, frames: frames, decoded: decoded, live: waitingForRecording)
            // Update the sidebar at quarter-second intervals, then leave it alone.
            if waitingForRecording && previous < Self.previewFrames {
                let interval = PCM.sampleRate / 4
                let end = min(waveform.coveredFrames, Self.previewFrames) / interval * interval
                if end > previous {
                    entry.thumbnail = Waveform.thumbnail(Array(bars.prefix(end / PCM.peakFrames)))
                }
            }
        }
        if decoded && waveform.coveredFrames == frames {
            // The tap may have delivered the last frame before FFmpeg exited.
            if waveform.liveBarFrames > 0 { waveform.updateBars(frames: frames) }
            entry.bars = bars
            if entry.thumbnail == nil || frames < Self.previewFrames {
                entry.thumbnail = Waveform.thumbnail(bars)
            }
            try entry.write(in: directory)
            try input.close()
            self.input = nil
        }
    }

    func poll() throws {
        guard needsPolling else { return }
        let wasDecoding = !decoded
        try updateSource()
        // Stop closes the tap first. Wait for FFmpeg to flush and finalize the WAV.
        if recording && wasDecoding && decoded {
            startDraft()
            return
        }
        guard let worker = output?.worker else { return }
        do {
            let update = try worker.update(frames: frames, decoded: decoded)
            let advanced = update.ranges.count != ready
            ranges = update.ranges
            processing = update.processing
            stemBars = update.bars
            displayFrames = update.displayFrames > 0 ? update.displayFrames : frames
            if update.complete {
                guard ready == frames else { throw AudioFailure("Incomplete stem data.") }
                try checkpoint(ranges, complete: true)
                self.output?.worker = nil
            } else if advanced || (wasDecoding && decoded) {
                try checkpoint(ranges, complete: false)
                try checkSpace(remaining: frames - ready)
            }
        } catch {
            stopPass()
            ranges = []
            warning = error.localizedDescription
            let other: Quality = quality == .full ? .draft : .full
            if entry.finished(other) { try useSaved(other) }
        }
    }

    func prioritize(_ frame: Int) { output?.worker?.prioritize(frame) }

    func fill(_ buffer: MixBuffer) throws {
        if let output { try buffer.prefetch(output.readers, ranges: ranges) }
    }

    func canExport(_ export: Export) -> Bool {
        !closed && SessionStatus(self).canExport(export)
    }

    func exporter(_ export: Export) throws -> @Sendable (URL) async throws -> Void {
        guard canExport(export), let source = export == .recording ? self.source : output?.url else {
            throw AudioFailure("Audio is unavailable for export.")
        }
        return { [storage, frames] url in
            try storage.export(export, source: source, frames: frames, to: url)
        }
    }

    func close() {
        guard !closed else { return }
        stopCapture()
        if let decoder, !invalidInput {
            decoder.waitUntilExit()
            try? updateSource()
        }
        closed = true
        stopPass()
        try? input?.close()
        if decoder?.isRunning == true { decoder?.terminate() }
        if invalidInput { try? FileManager.default.removeItem(at: directory) }
    }

    deinit { close() }
}
