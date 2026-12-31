import StemwiseCore
import SwiftUI

struct Mixer: View {
    let studio: Studio
    @State private var exportAnchor = ExportAnchor()
    @State private var dropping = false
    @State private var showsKeyboardFocus = false

    var body: some View {
        HStack(spacing: 0) {
            // The number of saved entries shouldn't change the window height.
            GeometryReader { _ in LibrarySidebar(studio: studio) }.frame(width: 252)
            Rectangle().fill(.black.opacity(0.36)).frame(width: 1)
            VStack(spacing: 0) {
                toolbar.frame(height: Enamel.toolbarHeight)
                Transport(studio: studio, dropping: dropping)
            }
            .padding([.horizontal, .bottom], Enamel.mixerInset)
            .frame(width: 804)
        }
        .fixedSize()
        .background(Enamel.panel)
        .foregroundStyle(Enamel.ink)
        .tint(Enamel.accent)
        // macOS can focus Open on launch. Show the ring only for keyboard navigation.
        .focusEffectDisabled(!showsKeyboardFocus)
        .onKeyPress(.tab) {
            showsKeyboardFocus = true
            return .ignored
        }
        .simultaneousGesture(TapGesture().onEnded { showsKeyboardFocus = false })
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            return studio.open(url)
        } isTargeted: {
            dropping = $0 && !studio.busy
        }
        .alert("Stemwise", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })) {
            Button("OK") { studio.error = nil }
        } message: {
            Text(studio.error ?? "")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button(action: studio.chooseFile) {
                Image(systemName: "doc.badge.plus").frame(width: 40, height: 32)
            }
            .help("Add audio to the library  ⌘O").accessibilityLabel("Add audio to the library").disabled(studio.busy)
            Button(action: studio.record) {
                Image(systemName: studio.recording ? "stop.fill" : "record.circle")
                    .foregroundStyle(Enamel.accent).frame(width: 40, height: 32)
            }
            .help(studio.recording ? "Stop recording" : "Record system audio")
            .accessibilityLabel(studio.recording ? "Stop recording" : "Record system audio")
            .disabled(studio.busy && !studio.recording)
            Spacer()
            exportControl
        }
        .font(.system(size: 15, weight: .medium))
        .buttonStyle(KeyStyle())
        .overlay { qualityControl.disabled(!studio.canControlProcessing) }
    }

    private var exportControl: some View {
        let recording = studio.session?.recording == true
        return Button {
            // Finish the click before the menu or export sheet takes over.
            Task { @MainActor in
                let choice = recording ? exportAnchor.choose(in: studio) : .stems
                if let choice { studio.export(choice) }
            }
        } label: {
            Label(studio.exporting ? "Exporting" : "Export", systemImage: "square.and.arrow.up")
                .font(.system(size: 13, weight: .medium)).frame(width: 94, height: 32)
        }
        .background(exportAnchor)
        .disabled(!studio.canExport(.stems) && !studio.canExport(.recording))
        .help(recording ? "Export recording or stems" : "Export stems  ⌘E")
        .accessibilityLabel(recording ? "Export recording or stems" : "Export stems")
    }

    @ViewBuilder private var qualityControl: some View {
        if let session = studio.session, !session.hasSource,
            !session.canSelect(session.quality == .draft ? .full : .draft)
        {
            if let quality = session.entry.quality {
                Text(quality.rawValue.capitalized)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Enamel.muted)
            }
        } else {
            HStack(spacing: 2) {
                qualityKey(.draft)
                qualityKey(.full)
            }
            .padding(3)
            .background(Recess(color: Enamel.sidebar, radius: 11, depth: 2))
        }
    }

    private func qualityKey(_ mode: Quality) -> some View {
        let selected = studio.quality == mode
        let session = studio.session
        let name = mode.rawValue.capitalized
        let retry = selected && session?.separationFailed == true
        let running = selected && session?.running == true
        let showControl = running || session?.canRestart(mode) == true
        let title = Text(retry ? "Retry " + name : name)
            .font(.system(size: 13, weight: .semibold)).minimumScaleFactor(0.85).lineLimit(1)
            .padding(.leading, showControl ? 7 : 0)
            .frame(width: showControl ? nil : 82, height: 28)
            .contentShape(Rectangle())
        return HStack(spacing: 0) {
            if session?.canSelect(mode) == true {
                Button { studio.select(mode) } label: { title }
                    .disabled(studio.busy)
                    .help(retry ? "Retry " + name : "Switch to " + name)
            } else {
                title.accessibilityAddTraits(selected ? .isSelected : [])
            }
            if showControl, let session {
                ProcessingButton(
                    name: name, running: running,
                    percent: session.entry[mode]?.percent(of: session.frames) ?? 0
                ) {
                    if running { studio.stopProcessing(mode) }
                    else { studio.select(mode, restart: true) }
                }
            }
        }
        .frame(width: 82, height: 28)
        .foregroundStyle(selected ? Enamel.accent : Enamel.muted)
        .background {
            if selected { RaisedFace(radius: 8, depth: 1.5) }
        }
        .buttonStyle(.plain)
    }
}

private struct ProcessingButton: View {
    let name: String
    let running: Bool
    let percent: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let label = (running ? "Stop " : "Restart ") + name + " processing"
        Button(action: action) {
            ZStack {
                if running && !hovering {
                    QualityRing(percent: percent)
                } else {
                    Image(systemName: running ? "xmark.circle.fill" : "arrow.clockwise.circle")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .frame(width: 26, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label + (percent > 0 ? " (\(percent)%)" : ""))
        .accessibilityLabel(label)
        .accessibilityValue("\(percent)%")
    }
}

struct QualityRing: View {
    let percent: Int

    var body: some View {
        ZStack {
            Circle().stroke(lineWidth: 2).opacity(0.22)
            Circle()
                .trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.2), value: percent)
        }
        .frame(width: 11, height: 11)
    }
}

// Keep menu tracking separate from the toolbar button's press state.
private struct ExportAnchor: NSViewRepresentable {
    private let view = NSView()

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}

    func choose(in studio: Studio) -> Export? {
        guard view.window != nil else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let selection = Selection()
        for (title, kind) in [("Export recording…", Export.recording), ("Export stems…", Export.stems)] {
            let item = menu.addItem(withTitle: title, action: #selector(Selection.pick), keyEquivalent: "")
            item.target = selection
            item.representedObject = kind
            item.isEnabled = studio.canExport(kind)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: view)
        return selection.value
    }

    private final class Selection: NSObject {
        var value: Export?
        @objc func pick(_ sender: NSMenuItem) { value = sender.representedObject as? Export }
    }
}
