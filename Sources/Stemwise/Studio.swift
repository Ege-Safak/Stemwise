import AppKit
import Observation
import StemwiseCore
import UniformTypeIdentifiers

@MainActor @Observable
final class Studio {
    private(set) var session: SessionStatus? {
        didSet {
            if let entry = session?.entry, entry != oldValue?.entry { update(entry) }
        }
    }
    private(set) var playing = false
    private(set) var position = 0
    var error: String?
    var strips = Strip.defaults {
        didSet { io?.buffer.update(strips) }
    }

    private(set) var entries: [Separation] = []
    var selectedID: UUID? { session?.entry.id }
    private let library: Library
    private(set) var updatingLibrary = false

    private let resources: URL
    private var exportTask: Task<Void, Never>?
    private var pending: SessionIO?
    private var io: SessionIO? { playback?.io }
    @ObservationIgnored private var playback: Playback?
    @ObservationIgnored private var clock: Task<Void, Never>?

    init(
        resources: URL = Bundle.main.resourceURL ?? Bundle.main.bundleURL,
        library: Library = Library()
    ) {
        self.library = library
        self.resources = resources
    }

    var quality: Quality { session?.quality ?? .draft }
    var recording: Bool { session?.capturing == true }
    var exporting: Bool { exportTask != nil }
    var canControlProcessing: Bool { !exporting && !updatingLibrary && pending == nil }
    var busy: Bool { !canControlProcessing || session?.decoded == false }

    func chooseFile() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.prompt = "Open audio"
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    @discardableResult
    func open(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        guard !busy, url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
            !directory.boolValue else { return false }
        load(.file(url))
        return true
    }

    func record() {
        if recording {
            io?.stopCapture()
            tick()
        } else if !busy {
            do { load(.system(try Capture())) } catch { self.error = error.localizedDescription }
        }
    }

    private func update(_ entry: Separation) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.insert(entry, at: 0)
        }
    }

    private func finish(_ io: SessionIO) {
        if let entry = io.close() {
            update(entry)
        } else {
            entries.removeAll { $0.id == io.id }
        }
    }

    private func load(_ source: AudioInput) {
        do {
            let next = try SessionIO(source, resources: resources, library: library)
            let status = try next.status()
            setPlaying(false)
            error = nil
            if case .file = source, io != nil, !status.decoded {
                // Keep the current track open until the decoder accepts the replacement.
                update(status.entry)
                pending = next
                startClock()
            } else {
                adopt(next, status: status)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func adopt(_ next: SessionIO, status: SessionStatus) {
        setPlaying(false)
        if let io { finish(io) }
        playback = Playback(next)
        session = status
        if let warning = status.warning { error = warning }
        strips = Strip.defaults
        position = 0
        startClock()
    }

    func select(_ mode: Quality, restart: Bool = false) {
        guard canControlProcessing, let io, let status = session,
            restart ? status.canRestart(mode) : (status.decoded && status.canSelect(mode))
        else { return }
        let resume = playing
        setPlaying(false)
        do {
            try io.select(mode, position: position, restart: restart)
            session = try io.status()
            startClock()
        } catch {
            self.error = error.localizedDescription
        }
        if resume && session?.canPlay(at: position) == true { setPlaying(true) }
    }

    func stopProcessing(_ mode: Quality) {
        guard canControlProcessing, let io else { return }
        do {
            try io.stopProcessing(mode)
            tick()
        } catch { self.error = error.localizedDescription }
    }

    func seek(_ frame: Int) {
        position = max(0, min(frame, session?.frames ?? 0))
        io?.seek(position)
    }

    func togglePlayback() {
        guard let session, playing || session.canPlay(at: position) else { return }
        if !playing && session.decoded && position >= session.frames { seek(0) }
        setPlaying(!playing)
    }

    private func setPlaying(_ value: Bool) {
        guard value != playing, let io, let playback else { return }
        do {
            try playback.setPlaying(value)
            playing = value
            if playing { startClock() } else { position = io.buffer.cursor }
        } catch { self.error = error.localizedDescription }
    }

    private func startClock() {
        guard clock == nil else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.tick()
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    private func stopClock() {
        clock?.cancel()
        clock = nil
    }

    private func checkImport(_ next: SessionIO) {
        do {
            let status = try next.status()
            guard status.frames > 0 else { return }
            pending = nil
            adopt(next, status: status)
        } catch {
            pending = nil
            finish(next)
            self.error = error.localizedDescription
        }
    }

    private func tick() {
        if let pending { checkImport(pending) }
        guard let io else {
            stopClock()
            return
        }
        do {
            let status = try io.status()
            if status.warning != session?.warning { error = status.warning }
            session = status
            if playing {
                position = io.buffer.cursor
                if !status.canPlay(at: position) || (status.decoded && position >= status.frames) {
                    setPlaying(false)
                } else {
                    do { try playback?.resumeIfNeeded() } catch {
                        setPlaying(false)
                        self.error = error.localizedDescription
                    }
                }
            }
            if !playing && !status.needsPolling && pending == nil { stopClock() }
        } catch {
            close()
            self.error = error.localizedDescription
        }
    }

    func close() {
        stopClock()
        setPlaying(false)
        exportTask?.cancel()
        if let pending { finish(pending) }
        pending = nil
        if let io { finish(io) }
        playback = nil
        session = nil
        position = 0
    }

    func canExport(_ export: Export) -> Bool {
        !busy && session?.canExport(export) == true
    }

    func export(_ export: Export) {
        guard let io, let session, canExport(export) else { return }
        let panel = NSSavePanel()
        let suffix = session.entry.quality == nil ? "" : " – " + quality.rawValue.capitalized
        panel.nameFieldStringValue = session.entry.title + (export == .stems ? suffix : ".wav")
        if export == .recording { panel.allowedContentTypes = [.wav] }
        // Return control to the button or menu before presenting the export sheet.
        exportTask = Task {
            defer { exportTask = nil }
            let response: NSApplication.ModalResponse
            if let window = NSApp.mainWindow ?? NSApp.keyWindow {
                response = await panel.beginSheetModal(for: window)
            } else {
                response = await panel.begin()
            }
            guard response == .OK, let url = panel.url, !Task.isCancelled else { return }
            do { try await io.export(export, to: url) } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

extension Studio {
    func refreshLibrary() async {
        do {
            let saved = try await library.entries()
            guard !Task.isCancelled else { return }
            entries = saved
            if let entry = session?.entry { update(entry) }
            if let pending, let entry = try? pending.status().entry { update(entry) }
        } catch { self.error = error.localizedDescription }
    }

    private func updateLibrary(_ perform: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        updatingLibrary = true
        Task {
            defer { updatingLibrary = false }
            do { try await perform() } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func open(_ item: Separation) {
        guard !busy, item.id != selectedID else { return }
        load(library.input(item))
    }

    func rename(_ item: Separation, to name: String) {
        updateLibrary {
            if let io = self.io, io.id == item.id {
                try io.rename(to: name)
                self.session = try io.status()
            } else {
                self.update(try await self.library.rename(item, to: name))
            }
        }
    }

    func remove(_ item: Separation) {
        updateLibrary {
            if self.selectedID == item.id { self.close() }
            try await self.library.remove(item)
            self.entries.removeAll { $0.id == item.id }
        }
    }

    func deleteStems(_ mode: Quality, from item: Separation) {
        updateLibrary {
            if let io = self.io, io.id == item.id {
                let resume = self.playing && self.quality == mode
                if resume { self.setPlaying(false) }
                defer {
                    self.tick()
                    if resume && self.session?.canPlay(at: self.position) == true { self.setPlaying(true) }
                }
                try io.deleteStems(mode)
            } else {
                self.update(try await self.library.deleteStems(mode, from: item))
            }
        }
    }
}
