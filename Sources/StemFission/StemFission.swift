import Foundation
import MLX

/// Stem Fission v1-Small, Medium. Use one instance on the inference thread.
/// Input is one 44.1 kHz stereo window [frames, 2]. Output is interleaved stereo pairs
/// for vocals, drums, bass and other, in that order.
package struct StemFission {
    package static let window = 352_800
    package static let hop = window / 2

    private let spectrum = Spectrum()
    private let encoder: Network
    private let separator: Network
    private let encode: (MLXArray) -> MLXArray
    private let transform: ([MLXArray]) -> [MLXArray]
    private let compress: (MLXArray) -> MLXArray
    private let expand: (MLXArray) -> MLXArray
    private let spectralBatch: Int

    package init(weights: URL, encoderHash: String, separatorHash: String, batched: Bool = true) throws {
        spectralBatch = batched ? 64 : 801
        let encoder = try Network("encoder", in: weights, sha256: encoderHash)
        let separator = try Network("separator", in: weights, sha256: separatorHash)
        self.encoder = encoder
        self.separator = separator
        encode = MLX.compile(inputs: []) { encoder.encode($0, frames: 800) }
        transform = MLX.compile(inputs: []) { inputs in
            [separator.axial(inputs[0], residuals: Array(inputs.dropFirst()), batched: batched)]
        }
        compress = MLX.compile(inputs: []) { separator.spectral($0, "encoder.attention") }
        expand = MLX.compile(inputs: []) { separator.spectral($0, "decoder.attention") }
    }

    private func spectralBatches(_ x: MLXArray, _ block: (MLXArray) -> MLXArray) -> MLXArray {
        var outputs = [MLXArray]()
        for start in stride(from: 0, to: x.dim(1), by: spectralBatch) {
            let end = min(start + spectralBatch, x.dim(1))
            let y = block(x[0..., start..<end])
            // Bound the lifetime of attention scores and feed-forward activations.
            // Concatenating a list of unevaluated graphs can keep them all alive.
            y.eval()
            outputs.append(y)
        }
        return concatenated(outputs, axis: 1)
    }

    package func predict(_ stereo: MLXArray) -> MLXArray {
        let frames = stereo.dim(0)
        let full = frames == Self.window
        // The encoder sees valid samples only. Avoid caching a new compiled
        // graph for every distinct tail length.
        let mel = spectrum.logMel(stereo)
        let features = full ? encode(mel) : encoder.encode(mel, frames: (frames + 440) / 441)
        let residuals = separator.residuals(features)
        eval(residuals)
        let ft = spectrum.analyze(stereo)
        let packed = stacked([ft.realPart(), ft.imaginaryPart()], axis: -1)
            .transposed(1, 2, 0, 3).reshaped(1, 801, 1025, 4).asType(.float16)
        let input = separator.convolution(packed, "encoder.conv_in")
        let bands = spectralBatches(separator.rms(input, "encoder.norm_in", eps: 1e-6), compress)
        let tokens = separator.rms(separator.convolution(bands, "encoder.conv_out"), "encoder.norm_out", eps: 1e-6)
        let hidden = transform([tokens] + residuals)[0]
        // Release the axial graph's intermediates before allocating the decoder.
        hidden.eval()
        let decoded = spectralBatches(separator.convolution(hidden, "decoder.conv_in"), expand)
        let masks = separator.convolution(decoded, "decoder.conv_out")
        return spectrum.reconstruct(ft, masks: masks)[..<frames]
    }
}
