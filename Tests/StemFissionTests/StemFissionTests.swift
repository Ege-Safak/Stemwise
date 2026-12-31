import Foundation
import MLX
import Testing

@testable import StemFission

@Test func encoderSeesValidFramesAndSeparatorPadsAfterEncoding() {
    let spectrum = Spectrum()
    let hop = StemFission.hop
    for frames in [1, hop, hop + 1, 273_661, StemFission.window] {
        let input = sin(arange(frames, dtype: .float32) * 0.03)
        let stereo = stacked([input, -input], axis: 1)
        let mel = spectrum.logMel(stereo)
        #expect(mel.shape == [1, max(4, ((frames * 80 + 146) / 147) / 240), 128])
        let ft = spectrum.analyze(stereo)
        #expect(ft.shape == [2, 801, 1025])
        // Distinct real mask values in network order check stereo and stem order.
        let mask = MLXArray([Float(1), 1, 2, 2, 3, 3, 4, 4, 0, 0, 0, 0, 0, 0, 0, 0])
        let y = spectrum.reconstruct(ft, masks: broadcast(mask, to: [1, 801, 1025, 16]))
        let expected = concatenated([stereo * 4, stereo, stereo * 2, stereo * 3], axis: 1)
        #expect(abs(y[..<frames] - expected).max().item(Float.self) < 1e-5)
        if frames < StemFission.window {
            let next = frames > hop ? input[frames - 2].item(Float.self) : 0
            #expect(abs(y[frames, 2].item(Float.self) - next) < 1e-5)
        }
    }
}

@Test func packedRotationsMatchReferenceForBothHeadCounts() {
    for (batch, length, heads) in [(2, 101, 6), (1, 8, 16)] {
        let width = 3 * heads * 64
        let x = arange(batch * length * width, dtype: .float32)
        let qkv = sin(x * 0.03).asType(.float16).reshaped(batch, length, width)
        let angles = linspace(Float(-300), 300, count: length * 32).reshaped(length, 32)
        let c = cos(angles), s = sin(angles)
        let projected = qkv.reshaped(batch, length, 3, heads, 32, 2).transposed(2, 0, 3, 1, 4, 5)
        let actual = Network.rotatedQK(qkv, heads: heads, angles: angles).transposed(2, 0, 3, 1, 4)
        for i in 0..<2 {
            let pairs = projected[i].asType(.float32)
            let a = pairs[.ellipsis, 0], b = pairs[.ellipsis, 1]
            let expected = stacked([a * c - b * s, a * s + b * c], axis: -1)
                .reshaped(batch, heads, length, 64).asType(.float16)
            #expect(actual[i].arrayEqual(expected).item(Bool.self))
        }
    }
}

private let resources = ProcessInfo.processInfo.environment["STEMWISE_RESOURCES"]

@Test(.enabled(if: resources != nil))
func batchingPreservesCompleteAndPartialPredictions() throws {
    let folder = URL(fileURLWithPath: try #require(resources))
    let data = try Data(contentsOf: folder.appending(path: "manifest.json"))
    let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let encoder = try #require(manifest["encoder"] as? String)
    let separator = try #require(manifest["separator"] as? String)
    let t = arange(StemFission.window, dtype: .float32)
    let input = stacked([sin(0.071 * t) * 0.2, cos(0.023 * t) * 0.1], axis: 1)

    func predictions(batched: Bool) throws -> [MLXArray] {
        let model = try StemFission(weights: folder, encoderHash: encoder, separatorHash: separator, batched: batched)
        return [input, input[..<273661], input[..<1]].map { signal in
            let output = model.predict(signal)
            output.eval()
            return output
        }
    }
    let reference = try predictions(batched: false)
    let batched = try predictions(batched: true)
    for (expected, actual) in zip(reference, batched) {
        #expect(actual.shape == expected.shape && actual.dim(1) == 8)
        #expect(expected.arrayEqual(actual).item(Bool.self))
    }
    #expect(abs(batched[0]).max().item(Float.self) > 0.01)
    #expect(batched[2].shape == [1, 8])
    #expect(batched[2].asArray(Float.self).allSatisfy { $0.isFinite })
}
