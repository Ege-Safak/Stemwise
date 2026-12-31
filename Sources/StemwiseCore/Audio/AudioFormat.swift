import Foundation

// Each output frame contains one interleaved stereo pair per stem, in this order.
package enum Stem: String, CaseIterable {
    case vocals, drums, bass, other
    package var name: String { rawValue.capitalized }
}

package enum PCM {
    package static let sampleRate = 44_100
    static let floatStereoBytes = 2 * MemoryLayout<Float>.stride
    static let channels = 2 * Stem.allCases.count
    package static let peakFrames = 2_048
}

package struct AudioFailure: LocalizedError {
    let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package struct Strip {
    package static let limits: ClosedRange<Float> = -60...12
    package static var defaults: [Self] { Array(repeating: Self(), count: Stem.allCases.count) }

    package var db: Float = 0
    package var mute = false
    package var solo = false

    package func inactive(anySolo: Bool) -> Bool { mute || (anySolo && !solo) }

    func gain(anySolo: Bool) -> Float {
        if inactive(anySolo: anySolo) || db <= Self.limits.lowerBound { return 0 }
        return pow(10, db / 20)
    }
}
