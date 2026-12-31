import StemwiseCore
import SwiftUI

private extension Color {
    init(rgb: UInt32) {
        self.init(
            .sRGB, red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

enum Enamel {
    static let panel = Color(red: 0.174, green: 0.183, blue: 0.201)
    static let sidebar = Color(red: 0.143, green: 0.152, blue: 0.17)
    static let key = Color(red: 0.213, green: 0.225, blue: 0.247)
    static let screen = Color(red: 0.085, green: 0.093, blue: 0.109)
    static let ink = Color(red: 0.945, green: 0.95, blue: 0.96)
    static let muted = Color(red: 0.69, green: 0.715, blue: 0.75)

    static let accent = Color(rgb: 0xFF8565)
    static let processing = accent.mix(with: .white, by: 0.2)

    // OKLCH lightness 0.79, chroma 0.10, spaced 90° apart around record coral.
    static let mint = Color(rgb: 0x72D0B1)
    static let gold = Color(rgb: 0xDCB46E)
    static let blue = Color(rgb: 0x96BBFB)
    static let rose = Color(rgb: 0xECA0C3)

    static let divider = Color.white.opacity(0.09)
    static let toolbarHeight: CGFloat = 66
    static let mixerInset: CGFloat = 20
}

extension Stem {
    var waveformColor: Color {
        switch self {
        case .vocals: Enamel.mint
        case .drums: Enamel.gold
        case .bass: Enamel.blue
        case .other: Enamel.rose
        }
    }
}

struct EmptyStateLabel: View {
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 25, weight: .medium)).foregroundStyle(Enamel.accent)
                .frame(height: 30).accessibilityHidden(true)
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Enamel.ink)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(Enamel.muted)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// All raised faces share the same light source, above and to the left.
struct RaisedFace: View {
    var color = Enamel.key
    var radius: CGFloat = 9
    var depth: CGFloat = 3

    var body: some View {
        let face = RoundedRectangle(cornerRadius: radius, style: .continuous)
        face.fill(color)
            .overlay {
                face.fill(LinearGradient(
                    colors: [.white.opacity(0.04), .black.opacity(0.04)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                face.strokeBorder(LinearGradient(
                    colors: [.white.opacity(0.10), .clear, .black.opacity(0.09)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
            }
            .shadow(color: .white.opacity(0.04), radius: depth, x: -depth * 0.45, y: -depth * 0.45)
            .shadow(color: .black.opacity(0.26), radius: depth, x: depth * 0.45, y: depth * 0.6)
    }
}

struct Recess: View {
    var color = Enamel.screen
    var radius: CGFloat = 9
    var depth: CGFloat = 3

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color.shadow(.inner(color: .black.opacity(0.32), radius: depth, x: depth * 0.35, y: depth * 0.6)))
            .shadow(color: .white.opacity(0.07), radius: 0.6, y: 0.7)
    }
}

struct KeyStyle: ButtonStyle {
    var fill = Enamel.key
    var latched = false
    var small = false
    var radius: CGFloat = 9
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed || latched
        let corner = small ? 6 : radius
        return configuration.label
            .offset(y: down ? 0.5 : 0)
            .background {
                if down {
                    Recess(color: fill, radius: corner, depth: small ? 1.5 : 2)
                } else {
                    RaisedFace(color: fill, radius: corner, depth: small ? 1.8 : 3)
                }
            }
            .padding(small ? 3 : 0)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.5)
    }
}
