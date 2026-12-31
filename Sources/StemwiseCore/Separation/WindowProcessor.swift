import Foundation

// One grid per pass. Keep the shift fixed across seeks and input growth.
// Each block is final after its own prediction and the preceding overlap.
struct WindowProcessor {
    let quality: Quality
    private let shift: Int
    private var size: Int { quality.window }
    private var step: Int { quality.step }
    private var tail: (start: Int, samples: [Float])?
    private var deferred: (start: Int, samples: [Float])?

    init(_ quality: Quality, shift: Int = 0) {
        self.quality = quality
        self.shift = quality == .draft ? shift : 0
    }

    func start(for frame: Int) -> Int {
        (frame + shift) / step * step - shift
    }

    mutating func samples(
        from input: StereoInput, at start: Int, frames: Int, infer: (Data) throws -> [Float]
    ) throws -> [Float] {
        let reflected = quality == .full && frames > size
        var current = deferred?.start == start ? deferred?.samples : nil
        if current != nil { deferred = nil }
        let previous: [Float]
        if start <= 0 && !reflected {
            previous = []
        } else if let tail, tail.start == start {
            previous = tail.samples
        } else {
            // Jumping into the middle needs one earlier prediction. Reuse
            // its head when filling the gap left behind by the playhead.
            let prior = try predict(input, start - step, frames, infer)
            previous = Array(prior.dropFirst(step * PCM.channels))
            if start > 0 { deferred = (start - step, prior) }
        }

        // Save only the future overlap. Reuse the prediction's allocation
        // for the finished block instead of filling a second output buffer.
        var output = try current ?? predict(input, start, frames, infer)
        current = nil
        let boundary = step * PCM.channels
        tail = output.count > boundary ? (start + step, Array(output[boundary...])) : nil
        let skip = max(0, -start)
        let count = min(step, frames - start)
        output.removeLast(output.count - count * PCM.channels)
        if quality == .full && previous.isEmpty { return output }
        for i in skip..<count {
            let overlap = i * PCM.channels < previous.count
            let a: Float
            let b: Float
            switch quality {
            case .draft:
                // HTDemucs uses a triangle with nonzero endpoints.
                a = overlap ? Float(size - step - i) / Float(size / 2) : 0
                b = Float(min(i + 1, size - i)) / Float(size / 2)
            case .full:
                // Medium uses 0.8 s ramps. A window ending at the right
                // signal boundary has no fade-out.
                let ramp = size / 10 - 1
                let flat = !reflected && start + step >= frames
                a = !overlap ? 0 : flat ? 1 : Float(min(step - i - 1, ramp)) / Float(ramp)
                b = overlap ? Float(min(i, ramp)) / Float(ramp) : 1
            }
            for c in 0..<PCM.channels {
                let index = i * PCM.channels + c
                let left = overlap ? previous[index] * a : 0
                output[index] = (left + output[index] * b) / (a + b)
            }
        }
        if skip > 0 { output.removeFirst(skip * PCM.channels) }
        return output
    }

    private func predict(
        _ input: StereoInput, _ start: Int, _ frames: Int, _ infer: (Data) throws -> [Float]
    ) throws -> [Float] {
        let data: Data
        let trim: Int
        switch quality {
        case .draft:
            // Center the final partial segment, including earlier context.
            // HTDemucs normalizes internally, so no future audio is needed.
            trim = max(0, size - (frames - start)) / 2
            let base = start - trim
            let lo = max(0, base)
            var chunk = try input.read(at: lo, count: min(frames, base + size) - lo)
            if base < 0 { chunk.insert(contentsOf: Data(count: -base * PCM.floatStereoBytes), at: 0) }
            chunk.count = size * PCM.floatStereoBytes
            data = chunk
        case .full:
            trim = 0
            data = try fullWindow(input, start, frames)
        }
        let count = data.count / PCM.floatStereoBytes
        if data.withUnsafeBytes({ $0.bindMemory(to: Float.self).allSatisfy { $0 == 0 } }) {
            return [Float](repeating: 0, count: (count - trim) * PCM.channels)
        }
        var samples = try infer(data)
        guard samples.count == count * PCM.channels else {
            throw AudioFailure("Model produced invalid audio.")
        }
        try Self.limit(&samples, frames: count)
        if trim > 0 { samples.removeFirst(trim * PCM.channels) }
        return samples
    }

    // Medium reflects four seconds on each side only for songs over eight
    // seconds. Leave short chunks short for the feature encoder.
    private func fullWindow(_ input: StereoInput, _ start: Int, _ frames: Int) throws -> Data {
        func reflected(from first: Int, count: Int) throws -> Data {
            var data = try input.read(at: first, count: count)
            data.withUnsafeMutableBytes { bytes in
                var pairs = bytes.bindMemory(to: UInt64.self)
                pairs.reverse()
            }
            return data
        }
        let end = min(start + size, frames)
        let lo = max(0, start)
        var data = try input.read(at: lo, count: end - lo)
        if start < 0 {
            data.insert(contentsOf: try reflected(from: 1, count: step), at: 0)
        } else if frames > size && start + size > frames {
            let pad = min(step, start + size - frames)
            data.append(try reflected(from: frames - 1 - pad, count: pad))
        }
        return data
    }

    // Link all stems, both channels and the unity mix. Limit each prediction
    // before crossfading so the envelope is independent of seek order. A
    // weighted average of two protected predictions is also within range.
    static func limit(_ samples: inout [Float], frames: Int) throws {
        let ceiling: Float = 0.999  // Leave room for rounding the PCM16 pairs.
        let attack = 1 / (0.005 * Float(PCM.sampleRate))
        let release = 1 / (0.050 * Float(PCM.sampleRate))
        var gains = [Float]()
        var gain: Float = 1
        for frame in 0..<frames {
            let base = frame * PCM.channels
            var left: Float = 0
            var right: Float = 0
            var peak: Float = 0
            for channel in stride(from: 0, to: PCM.channels, by: 2) {
                let l = samples[base + channel]
                let r = samples[base + channel + 1]
                left += l
                right += r
                peak = max(peak, abs(l), abs(r))
            }
            // A non-finite channel always propagates to its sum. Validate
            // here instead of scanning all eight channels a second time.
            guard left.isFinite, right.isFinite else { throw AudioFailure("Model produced invalid audio.") }
            peak = max(peak, abs(left), abs(right))
            if peak <= ceiling && gain == 1 { continue }
            if gains.isEmpty { gains = [Float](repeating: 1, count: frames) }
            gain = min(gain + release, peak > ceiling ? ceiling / peak : 1)
            gains[frame] = gain
        }
        gain = 1
        for frame in gains.indices.reversed() {
            gain = min(gain + attack, gains[frame])
            if gain == 1 { continue }
            for channel in 0..<PCM.channels { samples[frame * PCM.channels + channel] *= gain }
        }
    }
}
