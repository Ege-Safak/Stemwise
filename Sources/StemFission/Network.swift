import CryptoKit
import Foundation
import MLX

// v1-Small only. Pin the exact FP16 tensors before using the checkpoint's
// layer names and channels-last convolution layout.
struct Network {
    private let tensors: [String: MLXArray]

    init(_ component: String, in directory: URL, sha256: String) throws {
        let file = directory.appending(path: "stem_fission_v1_small_\(component).safetensors")
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw CocoaError(.fileReadCorruptFile) }
        tensors = try loadArrays(url: file)
        // Share the same materialized weights between compiled full windows
        // and the variable-length encoder at the end of the song.
        eval(Array(tensors.values))
    }

    subscript(_ name: String) -> MLXArray { tensors[name]! }

    func linear(_ x: MLXArray, _ name: String) -> MLXArray {
        let weight = self[name + ".weight"].T
        if let bias = tensors[name + ".bias"] { return addMM(bias, x, weight) }
        return matmul(x, weight)
    }

    func rms(_ x: MLXArray, _ name: String, eps: Float = 1e-24) -> MLXArray {
        MLXFast.rmsNorm(x, weight: self[name + ".weight"], eps: eps)
    }

    func depthwise(_ x: MLXArray, _ name: String, stride: Int = 1) -> MLXArray {
        let w = self[name + ".weight"]
        let pad = w.dim(1) / 2
        // Only the nine-tap time filters need explicit padding for MLX's fast
        // depthwise path. The shorter filters already use a specialized kernel.
        let padInput = w.dim(1) == 9
        let input = padInput ? padded(x, widths: [0, [pad, pad], 0]) : x
        let y = conv1d(input, w, stride: stride, padding: padInput ? 0 : pad, groups: w.dim(0))
        return y + self[name + ".bias"]
    }

    // Rotate Q and K directly from the packed projection. Each thread handles
    // one adjacent pair. Keep the original Float32 rounding before the FP16 store.
    private static let rotate = MLXFast.metalKernel(
        name: "rotateQK", inputNames: ["qkv", "c", "s"], outputNames: ["qk"],
        source: """
            #pragma clang fp contract(off)
            uint3 p = thread_position_in_grid;
            uint width = threads_per_grid.x;
            uint row = p.z * threads_per_grid.y + p.y;
            uint src = row * 3 * width + 2 * p.x;
            uint dst = row * 2 * width + 2 * p.x;
            uint angle = p.y * 32 + p.x % 32;
            float a = qkv[src], b = qkv[src + 1];
            qk[dst] = a * c[angle] - b * s[angle];
            qk[dst + 1] = a * s[angle] + b * c[angle];
            """)

    static func rotatedQK(_ qkv: MLXArray, heads: Int, angles: MLXArray) -> MLXArray {
        let batch = qkv.dim(0), length = qkv.dim(1)
        precondition(qkv.dim(2) == 3 * heads * 64 && angles.shape == [length, 32])
        return rotate([qkv, cos(angles), sin(angles)],
            grid: (heads * 64, length, batch), threadGroup: (128, 1, 1),
            outputShapes: [[batch, length, 2, heads, 64]], outputDTypes: [.float16])[0]
    }

    func attention(_ qkv: MLXArray, heads: Int, angles: MLXArray, gain: MLXArray? = nil) -> MLXArray {
        let qk = Self.rotatedQK(qkv, heads: heads, angles: angles).transposed(2, 0, 3, 1, 4)
        let v = qkv.reshaped(qkv.dim(0), -1, 3, heads, 64)[0..., 0..., 2]
        let y = MLXFast.scaledDotProductAttention(
            queries: qk[0], keys: qk[1], values: v.swappedAxes(1, 2), scale: 0.125, mask: .none)
            .swappedAxes(1, 2)
        if let gain { return y + gain.reshaped(heads, 1) * v }
        return y
    }
}

func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }
func gelu(_ x: MLXArray) -> MLXArray { x * (1 + erf(x / sqrt(Float(2)))) * 0.5 }
