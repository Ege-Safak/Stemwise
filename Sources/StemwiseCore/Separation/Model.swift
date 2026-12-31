import Foundation
import StemFission

package enum Quality: String, CaseIterable, Codable, Sendable {
    case draft, full

    var window: Int { self == .draft ? 343_980 : StemFission.window }
    var step: Int { self == .draft ? window * 3 / 4 : StemFission.hop }
}

struct Model {
    let quality: Quality
    let resources: URL
    let encoder: String
    let separator: String

    let id: String

    private struct Manifest: Decodable {
        let mlx: String
        let sampleRate: Int
        let stems: [String]
        let draft: String
        let encoder: String
        let separator: String
    }

    static func load(_ quality: Quality, from resources: URL) throws -> Self {
        let files = quality == .draft ? ["draft.mlxfn"] : ["encoder", "separator"].map {
            "stem_fission_v1_small_\($0).safetensors"
        }
        guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: resources.appending(path: $0).path) }),
            let data = try? Data(contentsOf: resources.appending(path: "manifest.json")),
            let spec = try? JSONDecoder().decode(Manifest.self, from: data),
            spec.mlx == "0.32.5", spec.sampleRate == PCM.sampleRate, spec.stems == Stem.allCases.map(\.rawValue)
        else { throw AudioFailure("Missing or incompatible \(quality.rawValue) model. Rebuild Stemwise.") }
        return Self(
            quality: quality, resources: resources, encoder: spec.encoder, separator: spec.separator,
            id: quality == .draft ? spec.draft : spec.encoder + spec.separator)
    }
}
