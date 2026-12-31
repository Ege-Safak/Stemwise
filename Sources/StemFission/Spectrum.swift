import Foundation
import MLX

// The feature encoder has its own mono 24 kHz analysis. Only the separator
// masks the stereo 44.1 kHz spectrum and reconstructs the audio.
struct Spectrum {
    private let melWindow = hann(1024)
    private let window = hann(2048)
    private let filters = melFilters()
    private let resampler = encoderKernel()
    private let envelope: MLXArray

    init() {
        envelope = Self.overlapAdd(broadcast(square(window), to: [1, 801, 2048]))
        eval(melWindow, window, filters, resampler, envelope)
    }

    private static func hann(_ size: Int) -> MLXArray {
        MLXArray((0..<size).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size))) })
    }

    // torchaudio's sinc-Hann default, reduced ratio 80/147, width 6, rolloff .99.
    private static func encoderKernel() -> MLXArray {
        let cutoff: Float = 80 * 0.99
        let width = Int(ceil(6 * 147 / cutoff))
        var taps = [Float]()
        for phase in 0..<80 {
            for i in -width..<(147 + width) {
                let t = (Float(i) / 147 - Float(phase) / 80) * cutoff
                let angle = min(6, max(-6, t)) * Float.pi
                let w = cos(angle / 12)
                taps.append((angle == 0 ? 1 : sin(angle) / angle) * w * w * (cutoff / 147))
            }
        }
        return MLXArray(taps, [80, 147 + 2 * width, 1])
    }

    // 128 Slaney triangles, normalized to unit area.
    private static func melFilters() -> MLXArray {
        let logStep = log(6.4) / 27
        let maxMel = 15 + log(12.0) / logStep
        let edges: [Float] = (0..<130).map { i in
            let mel = Double(i) * maxMel / 129
            return Float(mel < 15 ? mel * (200 / 3) : 1000 * exp((mel - 15) * logStep))
        }
        var bank = [Float]()
        for bin in 0...512 {
            let hz = Float(bin) * 24_000 / 1024
            for i in 0..<128 {
                let a = edges[i], b = edges[i + 1], c = edges[i + 2]
                let height = min((hz - a) / (b - a), (c - hz) / (c - b))
                bank.append(max(0, height) * (2 / (c - a)))
            }
        }
        return MLXArray(bank, [513, 128])
    }

    private func stft(_ x: MLXArray, window: MLXArray, hop: Int, pad: Int) -> MLXArray {
        let n = x.dim(1)
        let left = x[0..., .stride(from: pad, to: 0, by: -1)]
        let right = x[0..., .stride(from: n - 2, to: n - 2 - pad, by: -1)]
        let signal = concatenated([left, x, right], axis: 1)
        let frames = 1 + (signal.dim(1) - window.size) / hop
        let blocks = asStrided(signal, [x.dim(0), frames, window.size], strides: [signal.dim(1), hop, 1])
        return MLXFFT.rfft(blocks * window)
    }

    func logMel(_ stereo: MLXArray) -> MLXArray {
        let mono = stereo.mean(axis: 1).reshaped(1, -1, 1)
        let length = (stereo.dim(0) * 80 + 146) / 147
        let width = (resampler.dim(1) - 147) / 2
        let input = padded(mono, widths: [0, [width, width + 147], 0])
        let audio = conv1d(input, resampler, stride: 147).reshaped(1, -1)[0..., ..<length]
        let signal = padded(audio, widths: [0, [0, max(0, 960 - length)]])
        let ft = stft(signal, window: melWindow, hop: 240, pad: 392)
        let magnitude = sqrt(square(ft.realPart()) + square(ft.imaginaryPart()) + 1e-9)
        let mel = matmul(magnitude, filters)
        return (log(maximum(mel, 1e-5)) + 4.089994845986366) / 2.0242277159094813
    }

    func analyze(_ stereo: MLXArray) -> MLXArray {
        let frames = stereo.dim(0)
        let count = StemFission.window - frames
        var x = stereo
        if count > 0 {
            if frames > StemFission.hop {
                let tail = x[.stride(from: frames - 2, to: frames - 2 - count, by: -1)]
                x = concatenated([x, tail])
            } else {
                x = padded(x, widths: [[0, count], 0])
            }
        }
        return stft(x.T, window: window, hop: 441, pad: 1024)
    }

    // A 2048-sample frame spans five 441-sample hops. Offset each part
    // by its hop index, then remove the centered transform's padding.
    private static func overlapAdd(_ frames: MLXArray) -> MLXArray {
        let parts = padded(frames, widths: [0, 0, [0, 157]]).reshaped(-1, 801, 5, 441)
        let shifted = (0..<5).map { j in
            padded(parts[0..., 0..., j], widths: [0, [j, 4 - j], 0])
        }
        let total = shifted.dropFirst().reduce(shifted[0], +)
        return total.reshaped(frames.dim(0), -1)[0..., 1024..<(1024 + StemFission.window)]
    }

    func reconstruct(_ spectrum: MLXArray, masks: MLXArray) -> MLXArray {
        let m = masks.reshaped(801, 1025, 2, 4, 2).transposed(2, 3, 4, 0, 1).asType(.float32)
        let sources = (m[0] + m[1].asImaginary()) * spectrum
        let frames = MLXFFT.irfft(sources.reshaped(8, 801, 1025)) * window
        let samples = Self.overlapAdd(frames) / envelope
        // The joint network predicts drums, bass, other, vocals.
        let ordered = samples.reshaped(4, 2, -1).take(MLXArray([3, 0, 1, 2]), axis: 0)
        return ordered.reshaped(8, -1).T
    }
}
