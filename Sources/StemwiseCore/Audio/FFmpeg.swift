import Foundation

struct FFmpeg {
    let executable: URL
    let directory: URL

    func decode(_ source: AudioInput, to mix: URL) throws -> Process {
        let output = try FileHandle(forWritingTo: mix)
        defer { try? output.close() }
        try output.write(contentsOf: WAV.header(frames: 0))
        var args = ["-protocol_whitelist", "file,pipe"]
        var pipe: Pipe?
        switch source {
        case .saved:
            throw AudioFailure("This audio is already decoded.")
        case .file(let file):
            args += ["-i", file.path]
        case .system(let tap):
            pipe = tap.input
            args += ["-probesize", "32", "-f", "f32le", "-ar", String(tap.rate), "-ac", "2", "-i", "pipe:0"]
        }
        // Downmix and resample in floating point before limiting both channels
        // together. Delay compensation keeps the first and last frames aligned.
        let resample = "aresample=\(PCM.sampleRate):ochl=stereo:osf=flt:filter_size=128:cutoff=0.97:exact_rational=1"
        args += [
            "-map", "0:a:0", "-vn", "-af", resample + ",alimiter=limit=0.999:level=false:latency=true",
            "-f", "s16le", "-flush_packets", "1", "pipe:1",
        ]
        let p = Process()
        p.executableURL = executable
        p.arguments = ["-nostdin", "-hide_banner", "-loglevel", "error"] + args
        p.currentDirectoryURL = directory
        p.standardInput = pipe ?? FileHandle.nullDevice
        p.standardOutput = output
        let log = directory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        p.standardError = try FileHandle(forUpdating: log)
        try FileManager.default.removeItem(at: log)  // Keep the descriptor only.
        try p.run()
        return p
    }

    func succeeded(_ task: Process, _ label: String) throws -> Bool {
        if task.isRunning { return false }
        guard task.terminationStatus == 0 else {
            let log = task.standardError as? FileHandle
            let length = (try? log?.seekToEnd()) ?? 0
            try? log?.seek(toOffset: length > 4096 ? length - 4096 : 0)
            let detail = (try? log?.read(upToCount: 4096)).flatMap { String(data: $0, encoding: .utf8) }?
                .split(separator: "\n").last.map { String($0.prefix(240)) }
            throw AudioFailure(detail ?? label)
        }
        return true
    }
}
