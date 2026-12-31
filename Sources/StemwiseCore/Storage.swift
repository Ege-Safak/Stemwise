import Foundation

struct Storage {
    var available: @Sendable (URL) throws -> Int = { url in
        let values = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        guard let bytes = values[.systemFreeSize] as? NSNumber else { throw Storage.full }
        return bytes.intValue
    }
    static let reserve = 512 * 1024 * 1024
    static let full = AudioFailure("Not enough free space. Free up space and try again.")

    // Clone each WAV individually so unrelated files in a library folder
    // can never end up in a user's export.
    private func copyWAV(from source: URL, to target: URL, frames: Int) throws {
        try Task.checkCancellation()
        if clonefile(source.path, target.path, 0) == 0 { return }
        guard try available(target.deletingLastPathComponent()) >= WAV.offset(frames) else {
            throw Self.full
        }
        try FileManager.default.copyItem(at: source, to: target)
    }

    private func writeStems(from source: URL, to target: URL, frames: Int) throws {
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        for file in WAV.stemURLs(in: source) {
            try copyWAV(
                from: file, to: target.appendingPathComponent(file.lastPathComponent), frames: frames)
        }
    }

    // Stage complete WAVs on the destination volume. APFS can clone them
    // without a second copy of the audio. Other volumes need the full payload.
    func export(_ export: Export, source: URL, frames: Int, to url: URL) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let replacing = export == .recording && fm.fileExists(atPath: url.path)
        if replacing,
            let original = try source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
            let existing = try url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
            original.isEqual(existing)
        {
            throw AudioFailure("Choose a different location for the exported recording.")
        }
        let staging = try fm.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: staging) }
        let target = staging.appendingPathComponent(export == .stems ? "Stems" : "Recording.wav")
        switch export {
        case .stems: try writeStems(from: source, to: target, frames: frames)
        case .recording: try copyWAV(from: source, to: target, frames: frames)
        }
        try Task.checkCancellation()
        if replacing {
            _ = try fm.replaceItemAt(url, withItemAt: target)
        } else {
            try fm.moveItem(at: target, to: url)
        }
    }
}
