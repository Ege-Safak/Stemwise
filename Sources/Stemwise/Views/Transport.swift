import StemwiseCore
import SwiftUI

private let trackHeight: CGFloat = 70
private let masterHeight: CGFloat = 90
private let rulerHeight: CGFloat = 26
private let waveformOpacity = 0.885

struct Transport: View {
    @Bindable var studio: Studio
    let dropping: Bool

    var body: some View {
        let anySolo = studio.strips.contains(where: \.solo)
        HStack(spacing: 20) {
            VStack(spacing: 0) {
                master.frame(height: masterHeight)
                ForEach(Stem.allCases.indices, id: \.self) { i in
                    let inactive = studio.strips[i].inactive(anySolo: anySolo)
                    Channel(stem: Stem.allCases[i], strip: $studio.strips[i], inactive: inactive)
                        .frame(height: trackHeight)
                        .overlay(alignment: .top) { Rectangle().fill(Enamel.divider).frame(height: 1) }
                }
            }
            .frame(width: 232)
            display(anySolo: anySolo)
        }
        .allowsWindowActivationEvents()
    }

    private func display(anySolo: Bool) -> some View {
        let session = studio.session
        let frames = session?.frames ?? 0
        let live = session?.liveBarFrames.map { RecordingTimeline(frames: frames, barFrames: $0) }
        let duration = live?.duration ?? frames
        let rows = session?.stemBars ?? []
        // An import can grow between model windows.
        let displayed = session?.displayFrames ?? 0
        let span = frames > 0 && displayed > 0 ? CGFloat(displayed) / CGFloat(frames) : 1
        let bezel = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(spacing: 0) {
            TimeRuler(frames: duration).equatable().frame(height: rulerHeight)
            WaveformView(
                bars: session?.bars ?? [], color: Enamel.ink, frames: frames, ranges: session?.ranges ?? [], live: live
            )
            .equatable().opacity(waveformOpacity).padding(.vertical, 5).frame(height: masterHeight - rulerHeight)
            ForEach(Stem.allCases.indices, id: \.self) { i in
                let inactive = studio.strips[i].inactive(anySolo: anySolo)
                WaveformView(
                    bars: rows.indices.contains(i) ? rows[i] : [], color: Stem.allCases[i].waveformColor, span: span
                )
                .equatable()
                .opacity(waveformOpacity * (inactive ? 0.32 : 1))
                .padding(.vertical, 7)
                .frame(height: trackHeight)
                .overlay(alignment: .top) {
                    if session != nil { Rectangle().fill(Enamel.divider).frame(height: 1) }
                }
            }
        }
        .overlay {
            if frames > 0 {
                if session?.quality == .full, let range = session?.processing {
                    ProcessingBand(range: range, frames: frames)
                        .padding(.top, masterHeight)
                        .allowsHitTesting(false)
                }
                Playhead(studio: studio, frames: duration, recordingPosition: live?.frames)
            } else if session == nil {
                Button(action: studio.chooseFile) {
                    EmptyStateLabel(symbol: "arrow.down.to.line", title: "Drop an audio file", subtitle: "or click to open")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(studio.busy)
            }
        }
        .clipShape(bezel)
        .background(Recess(radius: 13, depth: 5))
        .overlay {
            if dropping { bezel.strokeBorder(Enamel.accent, lineWidth: 2).allowsHitTesting(false) }
        }
    }

    @ViewBuilder private var master: some View {
        if let session = studio.session {
            HStack(spacing: 14) {
                Button(action: studio.togglePlayback) {
                    Image(systemName: studio.recording ? "record.circle" : studio.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .offset(x: studio.playing || studio.recording ? 0 : 1)
                        .foregroundStyle(Enamel.screen).frame(width: 44, height: 44)
                }
                .buttonStyle(KeyStyle(fill: Enamel.accent, latched: studio.playing, radius: 22))
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!studio.playing && !session.canPlay(at: studio.position))
                .accessibilityLabel(studio.playing ? "Pause" : "Play")
                let title = session.entry.title
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(2).truncationMode(.middle).minimumScaleFactor(0.85)
                        .help(title)
                    TimeReadout(studio: studio, session: session)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(spacing: 14) {
                Image(systemName: "play.fill").font(.system(size: 16))
                    .foregroundStyle(Enamel.muted).frame(width: 44, height: 44)
                    .background(RaisedFace(radius: 22)).opacity(0.6)
                VStack(alignment: .leading, spacing: 3) {
                    Text("No track loaded").font(.system(size: 15, weight: .semibold))
                    Text("0:00").font(.system(size: 16, weight: .medium)).monospacedDigit()
                        .foregroundStyle(Enamel.muted)
                }
                Spacer()
            }
        }
    }
}

func audioTime(_ frame: Int) -> String {
    let seconds = frame / PCM.sampleRate
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

private struct TimeReadout: View {
    let studio: Studio
    let session: SessionStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(audioTime(session.capturing ? session.frames : studio.position))
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(Enamel.accent)
            if !session.capturing {
                Text("/  " + audioTime(session.frames)).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Enamel.muted)
            }
        }
        .monospacedDigit()
    }
}

// Fill the first 20 seconds at a steady speed, then fit the whole take.
struct RecordingTimeline: Equatable {
    let frames: Int
    let barFrames: Int
    var duration: Int { max(frames, 20 * PCM.sampleRate) }
    var span: CGFloat { CGFloat(frames) / CGFloat(duration) }
    var step: CGFloat { CGFloat(barFrames) / CGFloat(duration) }
}

private struct TimeRuler: View, Equatable {
    let frames: Int

    var body: some View {
        Canvas { context, size in
            guard frames > 0 else { return }
            let intervals = min(5, max(1, frames / PCM.sampleRate))
            let divisions = intervals * 4
            for i in 0...divisions {
                let x = size.width * CGFloat(i) / CGFloat(divisions)
                let h: CGFloat = i.isMultiple(of: 4) ? 7 : 4
                context.fill(
                    Path(CGRect(x: x, y: size.height - h, width: 1, height: h)), with: .color(.white.opacity(0.32)))
                if i.isMultiple(of: 4) {
                    let label = Text(audioTime(frames * i / divisions)).font(.system(size: 11, weight: .medium))
                        .monospacedDigit().foregroundStyle(Enamel.muted)
                    let point = CGPoint(x: min(size.width - 11, max(11, x)), y: 12)
                    context.draw(label, at: point, anchor: i == 0 ? .leading : i == divisions ? .trailing : .center)
                }
            }
        }
    }
}

// Show the interval that will become playable, excluding the model's overlap.
struct ProcessingBand: View {
    let range: Range<Int>
    let frames: Int

    var body: some View {
        GeometryReader { bounds in
            let scale = bounds.size.width / CGFloat(frames)
            let width = max(2, CGFloat(range.count) * scale)
            let x = min(CGFloat(range.lowerBound) * scale, bounds.size.width - width)
            Rectangle()
                .fill(Enamel.processing.opacity(0.14))
                .overlay { Rectangle().strokeBorder(Enamel.processing.opacity(0.4), lineWidth: 1) }
                .overlay(alignment: .top) { Rectangle().fill(Enamel.processing).frame(height: 2) }
                .frame(width: width)
                .clipped()
                .offset(x: x)
        }
        .accessibilityElement()
        .accessibilityLabel("Processing \(audioTime(range.lowerBound)) to \(audioTime(range.upperBound))")
    }
}

// A single hit target and cursor span the entire waveform column.
private struct Playhead: View {
    let studio: Studio
    let frames: Int
    let recordingPosition: Int?

    var body: some View {
        GeometryReader { bounds in
            let x = bounds.size.width * CGFloat(recordingPosition ?? studio.position) / CGFloat(frames)
            Path { path in
                path.addRect(CGRect(x: x - 0.75, y: 0, width: 1.5, height: bounds.size.height))
                path.addLines([
                    CGPoint(x: x - 5, y: 0), CGPoint(x: x + 5, y: 0), CGPoint(x: x + 5, y: 5),
                    CGPoint(x: x, y: 10), CGPoint(x: x - 5, y: 5),
                ])
            }
            .fill(Enamel.accent)
            // Keep the ruler inside the seek target, above the playhead marker.
            .padding(.top, rulerHeight - 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { event in
                    let fraction = max(0, min(1, event.location.x / bounds.size.width))
                    studio.seek(Int(fraction * CGFloat(frames)))
                })
        }
        .allowsHitTesting(recordingPosition == nil)
        .accessibilityHidden(recordingPosition != nil)
        .accessibilityElement().accessibilityLabel("Playback position")
        .accessibilityAdjustableAction { action in
            studio.seek(studio.position + (action == .increment ? 1 : -1) * 5 * PCM.sampleRate)
        }
    }
}

struct WaveformView: View, Equatable {
    let bars: [Float]
    let color: Color
    var frames = 0
    var ranges = IndexSet()
    var span: CGFloat = 1
    var live: RecordingTimeline?

    var body: some View {
        Canvas { context, size in
            let width = size.width * (live?.span ?? span)
            guard !bars.isEmpty, width > 0 else { return }
            let count = live == nil ? min(bars.count, max(1, Int(width * 2))) : bars.count
            let step = live.map { size.width * $0.step } ?? width / CGFloat(count)
            let mid = size.height / 2

            // Trace one continuous envelope, retaining transients even at thumbnail size.
            var outline = Path()
            outline.move(to: CGPoint(x: 0, y: mid))
            for i in 0..<count {
                let first = i * bars.count / count
                let end = (i + 1) * bars.count / count
                let peak = end == first + 1 ? bars[first] : bars[first..<end].max() ?? 0
                let height = max(0.5, CGFloat(peak) * (mid - 1))
                let x = min(width, (CGFloat(i) + 0.5) * step)
                if i == 0 { outline.addLine(to: CGPoint(x: 0, y: mid - height)) }
                outline.addLine(to: CGPoint(x: x, y: mid - height))
                if i == count - 1 { outline.addLine(to: CGPoint(x: width, y: mid - height)) }
            }
            outline.addLine(to: CGPoint(x: width, y: mid))
            outline.closeSubpath()
            var wave = outline
            wave.addPath(outline, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height))

            // Clip only the ready color, keeping the contour intact across buffering boundaries.
            if frames > 0 && ranges.count < frames {
                context.fill(wave, with: .color(Enamel.muted.opacity(0.38)))
                guard !ranges.isEmpty else { return }
                var ready = Path()
                for range in ranges.rangeView {
                    ready.addRect(CGRect(
                        x: width * CGFloat(range.lowerBound) / CGFloat(frames), y: 0,
                        width: width * CGFloat(range.count) / CGFloat(frames), height: size.height))
                }
                context.clip(to: ready)
            }
            context.fill(wave, with: .color(color))
        }
    }
}
