import Accelerate
import Foundation

// All working WAVs are stereo PCM16. Reserve a ds64-sized chunk so a growing
// recording can become RF64 at EOF without moving any samples.
enum WAV {
    static let headerBytes = 80
    static let frameBytes = 2 * MemoryLayout<Int16>.stride

    static func offset(_ frame: Int) -> Int { headerBytes + frame * frameBytes }

    static func header(frames: Int) -> Data {
        let bytes = frames * frameBytes
        let size = headerBytes - 8 + bytes
        let large = size > UInt32.max
        var data = Data(capacity: headerBytes)
        func tag(_ value: String) { data.append(contentsOf: value.utf8) }
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        tag(large ? "RF64" : "RIFF")
        put(large ? UInt32.max : UInt32(size))
        tag("WAVE")
        tag(large ? "ds64" : "JUNK")
        put(UInt32(28))
        put(UInt64(large ? size : 0))
        put(UInt64(large ? bytes : 0))
        put(UInt64(large ? frames : 0))
        put(UInt32(0))
        tag("fmt ")
        put(UInt32(16))
        put(UInt16(1))  // PCM
        put(UInt16(2))
        put(UInt32(PCM.sampleRate))
        put(UInt32(PCM.sampleRate * frameBytes))
        put(UInt16(frameBytes))
        put(UInt16(16))
        tag("data")
        put(large ? UInt32.max : UInt32(bytes))
        return data
    }

    static func matches(_ file: FileHandle, frames: Int) throws -> Bool {
        guard try file.seekToEnd() == UInt64(offset(frames)) else { return false }
        try file.seek(toOffset: 0)
        return try file.read(upToCount: headerBytes) == header(frames: frames)
    }

    static func recover(_ url: URL, frames: Int) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let stored = try file.read(upToCount: headerBytes)
        if stored == header(frames: frames) { return }
        // An interrupted capture still has its initial header. Recover only
        // complete frames, without interpreting arbitrary WAVs as our format.
        guard stored == header(frames: 0) else { throw AudioFailure("Invalid recording header.") }
        try finish(url, frames: frames)
    }

    static func finish(_ url: URL, frames: Int) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try finish(file, frames: frames)
    }

    static func finish(_ file: FileHandle, frames: Int) throws {
        let length = Int(try file.seekToEnd())
        guard length >= offset(frames), length < offset(frames + 1) else {
            throw AudioFailure("Incomplete WAV data.")
        }
        if length != offset(frames) { try file.truncate(atOffset: UInt64(offset(frames))) }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: header(frames: frames))
    }

    // The model returns frame-major floats. Store the final stereo files once,
    // including when the playhead causes windows to arrive out of order.
    static func writeStems(_ samples: [Float], at start: Int, count: Int, to files: [FileHandle]) throws {
        var stereo = [Int16](repeating: 0, count: count * 2)
        for (stem, file) in files.enumerated() {
            for frame in 0..<count {
                let index = frame * PCM.channels + stem * 2
                stereo[frame * 2] = try sample(samples[index])
                stereo[frame * 2 + 1] = try sample(samples[index + 1])
            }
            try file.seek(toOffset: UInt64(offset(start)))
            try stereo.withUnsafeBytes { try file.write(contentsOf: $0) }
        }
    }

    private static func sample(_ value: Float) throws -> Int16 {
        guard let pcm = Int16(exactly: (value * 32768).rounded()) else {
            throw AudioFailure("Stem sample exceeds the 16-bit range.")
        }
        return pcm
    }

    static func stemURLs(in directory: URL) -> [URL] {
        Stem.allCases.map { directory.appendingPathComponent($0.name + ".wav") }
    }
}

struct StereoInput {
    private let file: FileHandle
    let url: URL

    init(_ url: URL) throws {
        self.url = url
        file = try FileHandle(forReadingFrom: url)
    }

    func close() throws { try file.close() }

    func frames() throws -> Int {
        let bytes = Int(try file.seekToEnd())
        return max(0, bytes - WAV.headerBytes) / WAV.frameBytes
    }

    func read(at start: Int, count: Int) throws -> Data {
        let bytes = count * WAV.frameBytes
        try file.seek(toOffset: UInt64(WAV.offset(start)))
        guard let data = try file.read(upToCount: bytes), data.count == bytes else {
            throw AudioFailure("Incomplete stereo input.")
        }
        var floats = Data(count: count * PCM.floatStereoBytes)
        floats.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Float.self).baseAddress!
            data.withUnsafeBytes { src in
                vDSP_vflt16(src.bindMemory(to: Int16.self).baseAddress!, 1, dst, 1, vDSP_Length(count * 2))
            }
            var scale: Float = 1 / 32768
            vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(count * 2))
        }
        return floats
    }
}
