import StemwiseCore
import SwiftUI

struct LibrarySidebar: View {
    let studio: Studio
    @State private var renaming: Separation?
    @State private var name = ""
    @State private var deleting: Separation?

    var body: some View {
        VStack(spacing: 0) {
            // Reserve room for the native window controls.
            HStack {
                Spacer()
                if studio.updatingLibrary { ProgressView().controlSize(.small) }
            }
            .padding(.trailing, 18).frame(height: studio.entries.isEmpty ? Enamel.toolbarHeight : 32)
            if studio.entries.isEmpty {
                EmptyStateLabel(symbol: "music.note.list", title: "No tracks yet", subtitle: "Add audio or start recording")
                    .padding([.horizontal, .bottom], Enamel.mixerInset)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(studio.entries) { item in row(item) }
                    }.padding(.horizontal, 10).padding(.bottom, 10)
                    .padding(.top, 4)
                }
                .disabled(studio.busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Enamel.sidebar)
        .accessibilityElement(children: .contain).accessibilityLabel("Library")
        .task { await studio.refreshLibrary() }
        .alert(
            "Rename Track",
            isPresented: Binding(
                get: { renaming != nil }, set: { if !$0 { renaming = nil } }
            ), presenting: renaming
        ) { item in
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { studio.rename(item, to: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert(
            "Delete Track?",
            isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting
        ) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { studio.remove(item) }
        } message: { item in
            Text("This permanently deletes “\(item.title)” and all its versions from the library. Files outside the library are kept.")
        }
    }

    private func row(_ item: Separation) -> some View {
        let selected = studio.selectedID == item.id
        return HStack(spacing: 4) {
            Button {
                studio.open(item)
            } label: {
                HStack(spacing: 9) {
                    LibraryWaveform(id: item.id, levels: item.thumbnail ?? [])
                        .equatable().frame(width: 26, height: 21)
                        .frame(width: 34, height: 32)
                        .background(Recess(radius: 8, depth: 2))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.system(size: 13, weight: .semibold))
                            .lineLimit(2).truncationMode(.middle).minimumScaleFactor(0.84)
                        Text("\(audioTime(item.frames)) · \(Self.fileSize(item.bytes))")
                            .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.88)
                            .foregroundStyle(Enamel.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(item.title + "\n" + item.added.formatted())
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
                actions(for: item)
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .medium)).frame(width: 22, height: 25)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(Enamel.muted)
            .accessibilityLabel("Options for " + item.title)
        }
        .padding(.leading, 9).padding(.trailing, 5)
        .background {
            if selected { RaisedFace(radius: 11, depth: 2) }
        }
        .contentShape(Rectangle())
        .contextMenu { actions(for: item) }
    }

    @ViewBuilder private func actions(for item: Separation) -> some View {
        Button("Rename…") {
            name = item.title
            renaming = item
        }
        Divider()
        ForEach(Quality.allCases, id: \.self) { mode in
            Button("Delete \(mode.rawValue.capitalized) Stems", role: .destructive) {
                studio.deleteStems(mode, from: item)
            }
            .disabled(!item.canDeleteStems(mode))
        }
        Divider()
        Button("Delete…", role: .destructive) { deleting = item }
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.zeroPadsFractionDigits = true
        return formatter
    }()

    static func fileSize(_ bytes: Int) -> String {
        sizeFormatter.string(fromByteCount: Int64(bytes))
    }
}

struct LibraryWaveform: View, Equatable {
    let id: UUID
    let levels: [Float]

    // Pick from the mixer palette using a stable random byte from the entry ID.
    var color: Color {
        let stems = Stem.allCases
        return stems[Int(id.uuid.0) * stems.count / 256].waveformColor
    }

    var body: some View {
        Canvas { context, size in
            guard !levels.isEmpty else { return }
            let step = size.width / CGFloat(levels.count)
            var path = Path()
            for (i, level) in levels.enumerated() {
                let height = max(1.5, CGFloat(level) * size.height)
                let rect = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2, width: step * 0.75, height: height)
                path.addRoundedRect(in: rect, cornerSize: CGSize(width: 0.75, height: 0.75))
            }
            context.fill(path, with: .color(color))
        }
    }
}
