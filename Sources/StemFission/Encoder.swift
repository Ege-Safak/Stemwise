import Foundation
import MLX

extension Network {
    private func layerNorm(_ x: MLXArray, _ name: String) -> MLXArray {
        MLXFast.layerNorm(x, weight: self[name + ".weight"], bias: self[name + ".bias"], eps: 1e-5)
    }

    // The two halves of a head encode step and mel-patch position separately.
    private func positions(steps: Int) -> MLXArray {
        let frequencies = Float.pi * pow(2, linspace(Float(0), log2(Float(112)), count: 16))
        let time = linspace(Float(-1), 1, count: steps).reshaped(-1, 1, 1) * frequencies
        let patch = linspace(Float(-1), 1, count: 8).reshaped(1, 8, 1) * frequencies
        let grid = [steps, 8, 16]
        return concatenated([broadcast(time, to: grid), broadcast(patch, to: grid)], axis: -1).reshaped(-1, 32)
    }

    func encode(_ mel: MLXArray, frames: Int) -> MLXArray {
        let image = mel.asType(.float16).expandedDimensions(axis: -1)
        let patches = conv2d(image, self["patch_embedding.weight"], stride: [4, 16]) + self["patch_embedding.bias"]
        let steps = patches.dim(1)
        let angles = positions(steps: steps)
        func pool(_ x: MLXArray) -> MLXArray {
            x.reshaped(1, steps, 1024, 8).mean(axis: -1)
        }

        var x = layerNorm(patches.reshaped(1, -1, 1024), "patch_norm")
        var levels = [pool(x)]
        for i in 0..<24 {
            let block = "blocks.\(i)."
            let qkv = linear(layerNorm(x, block + "attention_norm"), block + "qkv")
            let y = attention(qkv, heads: 16, angles: angles)
            x = x + linear(y.reshaped(x.shape), block + "attention_out")
            let h = layerNorm(x, block + "feed_forward_norm")
            let (gate, value) = linear(h, block + "feed_forward_in").split(axis: -1)
            x = x + linear(silu(gate) * value, block + "feed_forward_out")
            levels.append(pool(i == 23 ? layerNorm(x, "norm") : x))
        }

        // Interpolate from 960-sample patch centers to 10 ms separator frames.
        let features = stacked(levels, axis: 2)
        let seconds = arange(frames, dtype: .float32) * 0.01
        let position = minimum(maximum((seconds * 24000 - 479.5) / 960, 0), Float(steps - 1))
        let left = position.asType(.int32)
        let right = minimum(left + 1, steps - 1)
        let weight = (position - left.asType(.float32)).asType(.float16).reshaped(-1, 1, 1)
        let a = features.take(left, axis: 1), b = features.take(right, axis: 1)
        return MLXFast.layerNorm(a + (b - a) * weight, eps: 1e-5)
    }
}
