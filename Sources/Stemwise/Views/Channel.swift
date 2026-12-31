import StemwiseCore
import SwiftUI

extension Stem {
    // SwiftUI's named images don't resolve standalone SVGs. Decode each once with AppKit.
    @MainActor private static let icons = Stem.allCases.reduce(into: [Stem: Image]()) { icons, stem in
        if let image = Bundle.module.image(forResource: stem.rawValue) {
            icons[stem] = Image(nsImage: image).renderingMode(.template)
        }
    }

    @MainActor var icon: some View {
        Self.icons[self].foregroundStyle(waveformColor).frame(width: 18, height: 18).accessibilityHidden(true)
    }
}

struct Channel: View {
    let stem: Stem
    @Binding var strip: Strip
    let inactive: Bool

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 0) {
                stem.icon
                Text(stem.name).font(.system(size: 14, weight: .medium)).padding(.leading, 8)
                Spacer()
                toggle("Solo", $strip.solo, fill: Enamel.gold)
                toggle("Mute", $strip.mute, fill: Enamel.accent)
            }
            HStack(spacing: 8) {
                Fader(db: $strip.db, color: stem.waveformColor)
                    .accessibilityLabel(stem.name + " level")
                Button {
                    strip.db = 0
                } label: {
                    Text(FaderScale.label(strip.db))
                        .font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(Enamel.ink.opacity(0.72))
                        .frame(width: 56, height: 22, alignment: .trailing).padding(.trailing, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reset gain to 0.0 dB")
                .accessibilityLabel("Reset " + stem.name + " gain")
                .accessibilityValue(FaderScale.label(strip.db))
            }
            .compositingGroup()
            .opacity(inactive ? 0.55 : 1)
        }
    }

    private func toggle(_ name: String, _ on: Binding<Bool>, fill: Color) -> some View {
        Button {
            on.wrappedValue.toggle()
        } label: {
            Text(name.prefix(1)).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(on.wrappedValue ? Enamel.screen : Enamel.ink)
                .frame(width: 24, height: 21)
        }
        .buttonStyle(KeyStyle(fill: on.wrappedValue ? fill : Enamel.key, latched: on.wrappedValue, small: true))
        .help(name + " " + stem.name)
        .accessibilityLabel(name + " " + stem.name)
        .accessibilityValue(on.wrappedValue ? "On" : "Off")
    }
}

// Reserve three quarters of the track for attenuation. Snap near unity
// and leave the last quarter for boosts through +12 dB.
enum FaderScale {
    static func label(_ db: Float) -> String {
        if db <= Strip.limits.lowerBound { return "−∞ dB" }
        if abs(db) < 0.05 { return "0.0 dB" }
        return String(format: "%+.1f dB", db)
    }

    static func fraction(_ db: Float) -> CGFloat {
        db <= -24 ? CGFloat((db + 60) / 144) : CGFloat(0.25 + (db + 24) / 48)
    }

    static func level(_ fraction: CGFloat) -> Float {
        let t = Float(max(0, min(1, fraction)))
        let value = t <= 0.25 ? 144 * t - 60 : 48 * t - 36
        return abs(value) < 0.65 ? 0 : value
    }
}

private struct Fader: View {
    @Binding var db: Float
    let color: Color
    private let cap: CGFloat = 22

    var body: some View {
        GeometryReader { bounds in
            let span = bounds.size.width - cap
            let x = span * FaderScale.fraction(db)
            ZStack(alignment: .leading) {
                Recess(radius: 3, depth: 1.5)
                    .frame(height: 6)
                Capsule().fill(color.opacity(0.8))
                    .frame(width: x + cap / 2, height: 3)
                    .padding(.leading, 2)
                Canvas { context, size in
                    let mid = size.height / 2
                    for i in 0...4 {
                        let fraction = CGFloat(i) / 4
                        let unity = fraction == FaderScale.fraction(0)
                        let length: CGFloat = unity ? 4 : 3.5
                        let ink = Enamel.muted.opacity(unity ? 1 : 0.46)
                        let left = (cap - 1) / 2 + span * fraction
                        for top in [mid - 5 - length, mid + 5] {
                            let tick = CGRect(x: left, y: top, width: 1, height: length)
                            context.fill(Path(tick), with: .color(ink))
                        }
                    }
                }
                RaisedFace(color: Enamel.key, radius: 5, depth: 2)
                    .frame(width: cap, height: 18)
                    .overlay { Capsule().fill(color).frame(width: 2, height: 10) }
                    .offset(x: x)
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { event in
                    db = FaderScale.level((event.location.x - cap / 2) / span)
                }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { db = 0 })
        }
        .frame(height: 22)
        .help("Double-click to reset gain to 0.0 dB")
        .accessibilityElement().accessibilityValue(FaderScale.label(db))
        .accessibilityAdjustableAction { action in
            db = min(Strip.limits.upperBound, max(Strip.limits.lowerBound, db + (action == .increment ? 1 : -1)))
        }
    }
}
