import Foundation

package struct Separation: Identifiable, Codable, Sendable, Equatable {
    package let id: UUID
    package private(set) var title: String
    private let originalQuality: Quality?
    private(set) var hasSource = false
    private var storedStems = Set<Quality>()
    private var stopped = Set<Quality>()
    private var draft: PassProgress?
    private var full: PassProgress?
    package subscript(_ quality: Quality) -> PassProgress? {
        get { quality == .draft ? draft : full }
        set {
            if newValue != nil { storedStems.insert(quality) }
            if quality == .draft { draft = newValue } else { full = newValue }
        }
    }

    // The default playback quality is derived from the separate pass files.
    package var quality: Quality? {
        if full?.complete == true { return .full }
        return hasSource ? .draft : originalQuality
    }

    package func finished(_ mode: Quality) -> Bool {
        if let progress = self[mode] { return progress.complete }
        return source == nil && mode == (originalQuality ?? .draft) && storedStems.contains(mode)
            && !isStopped(mode)
    }

    package func isStopped(_ mode: Quality) -> Bool { stopped.contains(mode) }

    package func canDeleteStems(_ mode: Quality) -> Bool {
        hasSource && storedStems.contains(mode) && (source != nil || originalQuality == .draft)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, frames, added, bars, thumbnail, stemBars, source
        case originalQuality = "quality"
    }

    // Older finished entries can have stems without a source.
    enum Source: String, Codable { case file, recording }
    fileprivate let source: Source?
    package var recording: Bool { source == .recording }
    package var frames: Int
    package let added: Date
    package var bars: [Float]
    package internal(set) var thumbnail: [Float]?
    let stemBars: [[Float]]

    package var bytes: Int {
        var total = hasSource ? WAV.offset(frames) : 0
        for mode in Quality.allCases {
            let count = finished(mode) ? frames : self[mode]?.ready ?? 0
            if count > 0 { total += WAV.offset(count) * Stem.allCases.count }
        }
        return total
    }

    init(
        title: String, quality: Quality? = nil, frames: Int = 0, bars: [Float] = [], stemBars: [[Float]] = [],
        source: Source? = nil, added: Date = Date()
    ) {
        id = UUID()
        self.title = title
        originalQuality = quality
        self.frames = frames
        self.bars = bars
        self.stemBars = stemBars
        self.source = source
        hasSource = source != nil
        self.added = added
    }

    static func recording(at date: Date = Date()) -> Self {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return Self(title: "Recording at " + formatter.string(from: date), source: .recording, added: date)
    }

    func write(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
    }

    func renamed(to name: String, in folder: URL) throws -> Self {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AudioFailure("Enter a name for this track.") }
        var item = self
        item.title = name
        try item.write(in: folder)
        return item
    }

    // A broken checkpoint must not hide the other pass. Resume reads it strictly.
    mutating func loadProgress(in folder: URL) {
        let fm = FileManager.default
        if thumbnail == nil && !bars.isEmpty { thumbnail = Waveform.thumbnail(bars) }
        hasSource = fm.fileExists(atPath: folder.appending(path: "Source.wav").path)
        storedStems.removeAll()
        stopped.removeAll()
        for mode in Quality.allCases {
            self[mode] = try? PassProgress.read(mode, in: folder, frames: frames)
            // Also allow cleanup if a checkpoint is damaged or missing.
            if self[mode] == nil && fm.fileExists(atPath: stems(mode, in: folder).path) { storedStems.insert(mode) }
            if fm.fileExists(atPath: stopMarker(mode, in: folder).path) { stopped.insert(mode) }
        }
    }

    // This choice must survive deleting the checkpoint, as well as a later
    // rename or the decoder finishing its write of info.json.
    private func stopMarker(_ mode: Quality, in folder: URL) -> URL {
        folder.appending(path: mode.rawValue + ".stopped")
    }

    mutating func setStopped(_ value: Bool, for mode: Quality, in folder: URL) throws {
        guard value != isStopped(mode) else { return }
        let marker = stopMarker(mode, in: folder)
        if value {
            try Data().write(to: marker, options: .atomic)
            stopped.insert(mode)
        } else {
            try FileManager.default.removeItem(at: marker)
            stopped.remove(mode)
        }
    }

    mutating func deleteStems(_ mode: Quality, in folder: URL) throws {
        let fm = FileManager.default
        guard canDeleteStems(mode), fm.isReadableFile(atPath: folder.appending(path: "Source.wav").path) else {
            throw AudioFailure("Stems can only be deleted when the source audio is available.")
        }
        let checkpoint = PassProgress.url(mode, in: folder)
        let audio = stems(mode, in: folder)
        let wasStopped = isStopped(mode)
        try setStopped(true, for: mode, in: folder)
        do {
            if fm.fileExists(atPath: checkpoint.path) { try fm.removeItem(at: checkpoint) }
            if fm.fileExists(atPath: audio.path) { try fm.removeItem(at: audio) }
        } catch {
            // Keep a failed deletion retryable, including a finished pass.
            if !fm.fileExists(atPath: checkpoint.path) { try? self[mode]?.save(mode, in: folder) }
            try? setStopped(wasStopped, for: mode, in: folder)
            throw error
        }
        self[mode] = nil
        storedStems.remove(mode)
    }

    func stems(_ mode: Quality, in folder: URL) -> URL {
        let name = mode == .draft || originalQuality == .full ? "Stems" : "Full"
        return folder.appendingPathComponent(name, isDirectory: true)
    }
}

// Each entry owns one folder. Keep paths independent of editable titles.
package actor Library {
    private let root: URL
    private let legacyRecordings: URL?
    private let fm = FileManager.default

    package init() {
        let base = URL.applicationSupportDirectory.appending(path: "Stemwise")
        root = base.appending(path: "Library")
        legacyRecordings = base.appending(path: "Recordings")
    }

    package init(at root: URL, legacyRecordings: URL? = nil) {
        self.root = root
        self.legacyRecordings = legacyRecordings
    }

    private nonisolated func folder(_ item: Separation) -> URL {
        root.appendingPathComponent(item.id.uuidString, isDirectory: true)
    }

    nonisolated func create(_ item: Separation) throws -> URL {
        let fm = FileManager.default
        let url = folder(item)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try item.write(in: url)
            return url
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    // Move takes left by earlier versions only after the new metadata exists.
    private func migrateRecordings() throws {
        guard let legacyRecordings, fm.fileExists(atPath: legacyRecordings.path) else { return }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .creationDateKey]
        let files = try fm.contentsOfDirectory(at: legacyRecordings, includingPropertiesForKeys: Array(keys))
        for file in files where file.pathExtension == "wav" {
            guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
                (info.fileSize ?? 0) >= WAV.offset(1)
            else { continue }
            let folder = try create(.recording(at: info.creationDate ?? Date()))
            do {
                try fm.moveItem(at: file, to: folder.appending(path: "Source.wav"))
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
    }

    package func entries() throws -> [Separation] {
        try migrateRecordings()
        guard fm.fileExists(atPath: root.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        return urls.compactMap { url -> Separation? in
            guard let id = UUID(uuidString: url.lastPathComponent),
                let data = try? Data(contentsOf: url.appendingPathComponent("info.json")),
                var item = try? decoder.decode(Separation.self, from: data),
                item.id == id, item.frames >= 0, item.frames <= Int.max / 64
            else { return nil }
            if item.source != nil && item.frames == 0 {
                let source = url.appending(path: "Source.wav")
                if let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    item.frames = max(0, size - WAV.headerBytes) / WAV.frameBytes
                }
            } else if item.source == nil {
                guard item.frames > 0, item.stemBars.count == Stem.allCases.count else { return nil }
            }
            item.loadProgress(in: url)
            return item
        }.sorted { $0.added > $1.added }
    }

    package nonisolated func input(_ item: Separation) -> AudioInput {
        let url = folder(item)
        var item = item
        item.loadProgress(in: url)
        return .saved(item, url)
    }

    package func rename(_ item: Separation, to name: String) throws -> Separation {
        try item.renamed(to: name, in: folder(item))
    }

    package func deleteStems(_ mode: Quality, from item: Separation) throws -> Separation {
        var item = item
        let url = folder(item)
        item.loadProgress(in: url)
        try item.deleteStems(mode, in: url)
        return item
    }

    package func remove(_ item: Separation) throws {
        try fm.removeItem(at: folder(item))
    }
}
