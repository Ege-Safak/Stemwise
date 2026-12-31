import MLX

private let strides = [1, 2, 4, 8, 8, 4, 2, 1]

extension Network {
    // The spectral block attends over frequencies independently for each time
    // frame. Keep the 3x3 convolutions outside it so they see adjacent frames.
    func spectral(_ x: MLXArray, _ name: String) -> MLXArray {
        let n = x.dim(1)
        let h = rms(x, name + ".norm", eps: 1e-6)
        let kv = linear(h, name + ".key_value").reshaped(n, -1, 4, 2, 32).transposed(3, 0, 2, 1, 4)
        let queries = self[name + ".queries"]
        let q = broadcast(queries, to: [n] + queries.shape)
        let attended = MLXFast.scaledDotProductAttention(
            queries: q, keys: kv[0], values: kv[1], scale: 1 / Float(32).squareRoot(), mask: self[name + ".bias"])
        let out = linear(attended.swappedAxes(1, 2).reshaped(1, n, -1, 128), name + ".out")
        let normalized = rms(out, name + ".feed_forward_norm", eps: 1e-6)
        let (value, gate) = linear(normalized, name + ".feed_forward_in").split(axis: -1)
        return out + linear(value * silu(gate), name + ".feed_forward_out")
    }

    func convolution(_ x: MLXArray, _ name: String) -> MLXArray {
        conv2d(x, self[name + ".weight"], padding: 1) + self[name + ".bias"]
    }

    func residuals(_ features: MLXArray) -> [MLXArray] {
        ([1] + strides).enumerated().map { i, stride in
            let p = "adapters.\(i)."
            let selected = features[0..., .stride(by: stride)]
            let mixed = (selected * self[p + "layer_weight"]).sum(axis: 2) + self[p + "layer_bias"]
            let x = linear(gelu(linear(mixed, p + "proj_in")), p + "proj_out")
            let residual = depthwise(x, p + "conv").expandedDimensions(axis: 2)
            // Only valid features enter the biased projections and convolution.
            // The centered STFT has one extra frame even for a full window.
            return padded(residual, widths: [0, [0, 800 / stride + 1 - residual.dim(1)], 0, 0])
        }
    }

    private func transformer(_ input: MLXArray, _ p: String, time: Bool) -> MLXArray {
        let a = p + "attention."
        let h = rms(input, a + "norm")
        let frequencies = pow(10000, arange(32, dtype: .float32) / -32)
        let positions = arange(h.dim(1), dtype: .float32).reshaped(-1, 1) * frequencies
        let y = attention(linear(h, a + "qkv"), heads: 6, angles: positions, gain: self[a + "value_gain"])
        let gated = y * sigmoid(linear(h, a + "gate")).expandedDimensions(axis: -1)
        var x = input + linear(gated.reshaped(input.shape), a + "out")
        if time {
            let c = p + "conv."
            let (value, gate) = linear(rms(x, c + "norm_in"), c + "proj_in").split(axis: -1)
            let filtered = depthwise(value * sigmoid(gate), c + "conv")
            x = x + linear(silu(rms(filtered, c + "norm_out")), c + "proj_out")
        }
        let ff = p + "feed_forward."
        let hidden = gelu(linear(rms(x, ff + "0"), ff + "1"))
        return rms(x + linear(hidden, ff + "3"), p + "norm")
    }

    func axial(_ input: MLXArray, residuals: [MLXArray], batched: Bool) -> MLXArray {
        // Only split the independent rows. Time blocks still see every frame
        // of a band, and band blocks still see all 128 bands of a frame.
        func rows(_ input: MLXArray, _ prefix: String, time: Bool) -> MLXArray {
            let count = input.dim(0)
            let batch = time ? 32 : 208
            guard batched && count > batch else { return transformer(input, prefix, time: time) }
            return concatenated(Swift.stride(from: 0, to: count, by: batch).map { start in
                transformer(input[start..<min(start + batch, count)], prefix, time: time)
            })
        }

        var x = input + residuals[0]
        var skips = [MLXArray]()
        var stride = 1
        for (i, next) in strides.enumerated() {
            if next > stride {
                let d = "downsample.\(skips.count)."
                skips.append(x)
                let h = depthwise(x[0].swappedAxes(0, 1), d + "conv", stride: 2)
                x = silu(rms(linear(h, d + "proj"), d + "norm")).swappedAxes(0, 1).expandedDimensions(axis: 0)
            } else if next < stride {
                let skip = skips.removeLast()
                let following = concatenated([x[0..., 1...], x[0..., (-1)...]], axis: 1)
                let up = stacked([x, (x + following) * 0.5], axis: 2).flattened(start: 1, end: 2)
                x = up[0..., ..<skip.dim(1)] + linear(skip, "upsample.\(skips.count).proj")
            }
            stride = next
            let h = rows(x[0].swappedAxes(0, 1), "layers.\(i).time.", time: true)
            x = rows(h.swappedAxes(0, 1), "layers.\(i).band.", time: false).expandedDimensions(axis: 0)
            x = x + residuals[i + 1]
        }
        return x
    }
}
