import Foundation

// Only fully written ranges are resumable. Draft's random grid offset must
// stay fixed across restarts so adjacent predictions overlap correctly.
package struct PassProgress: Codable, Sendable, Equatable {
    let model: String
    let step: Int
    var shift: Int? = nil
    var ranges: IndexSet
    var stemBars: [[Float]]
    package var complete: Bool

    var ready: Int { ranges.count }

    package func percent(of frames: Int) -> Int {
        complete ? 100 : min(99, Int(100 * Double(ready) / Double(max(1, frames))))
    }

    static func url(_ quality: Quality, in folder: URL) -> URL {
        folder.appendingPathComponent(quality.rawValue + ".json")
    }

    static func read(_ quality: Quality, in folder: URL, frames: Int) throws -> Self? {
        let file = url(quality, in: folder)
        let data: Data
        do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
        guard let saved = try? JSONDecoder().decode(Self.self, from: data),
            saved.step > 0,
            quality == .draft ? (0...PCM.sampleRate / 2).contains(saved.shift ?? -1) : saved.shift == nil,
            !saved.complete || (frames > 0 && saved.ready == frames),
            saved.ranges.rangeView.allSatisfy({ range in
                let shift = saved.shift ?? 0
                return range.upperBound <= frames
                    && (range.lowerBound == 0 || (range.lowerBound + shift).isMultiple(of: saved.step))
                    && (range.upperBound == frames || (range.upperBound + shift).isMultiple(of: saved.step))
            })
        else { throw AudioFailure("Saved \(quality.rawValue) progress is damaged.") }
        return saved
    }

    func save(_ quality: Quality, in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(quality, in: folder), options: .atomic)
    }

    func validateResume(_ model: Model, frames: Int, files: [FileHandle]) throws {
        guard !complete, self.model == model.id, step == model.quality.step else {
            throw AudioFailure("Saved \(model.quality.rawValue) progress cannot be resumed with this model.")
        }
        try validatePartial(frames: frames, files: files)
    }

    func validatePartial(frames: Int, files: [FileHandle]) throws {
        let end = (ranges.last ?? -1) + 1
        for file in files {
            let length = try file.seekToEnd()
            try file.seek(toOffset: 0)
            let header = try file.read(upToCount: WAV.headerBytes)
            guard length >= WAV.offset(end), length <= WAV.offset(frames),
                header == WAV.header(frames: 0) || header == WAV.header(frames: frames)
            else { throw AudioFailure("A partial stem is damaged. Saved progress was left untouched.") }
        }
    }
}
