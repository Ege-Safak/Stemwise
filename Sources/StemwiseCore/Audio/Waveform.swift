import Accelerate
import Foundation

struct Waveform {
    // Roughly one peak per point in the mixer. Short clips keep only their actual blocks.
    static let maxWidth = 512
    private var block = PCM.peakFrames
    private var displayedBlocks = 0
    private(set) var liveBarFrames = 0
    private(set) var coveredFrames = 0
    private(set) var peaks = [Float]()
    private(set) var bars = [Float]()

    init(bars: [Float] = []) { self.bars = bars }

    static func thumbnail(_ bars: [Float]) -> [Float] {
        guard !bars.isEmpty else { return [] }
        let count = 13
        let means = (0..<count).map { i -> Float in
            let start = i * bars.count / count
            let end = max(start + 1, (i + 1) * bars.count / count)
            // Undo the mixer's square-root display curve before averaging peaks.
            return bars[start..<end].reduce(Float.zero) { $0 + $1 * $1 } / Float(end - start)
        }
        // Keep one loud hit or a silent intro from setting the whole scale.
        let sorted = means.sorted()
        let low = sorted[1], high = sorted[count - 2]
        let center = (low + high) / 2
        let spread = max(high - low, center * 0.04, 0.001)
        let floor = max(0, center - spread * 0.7)
        let ceiling = center + spread * 0.6
        return means.map { min(1, max(0, ($0 - floor) / (ceiling - floor))) }
    }

    // Live capture can extend the last peak on every poll, even inside a block.
    mutating func read(from input: StereoInput, frames: Int, decoded: Bool, live: Bool = false) throws {
        let stride = PCM.peakFrames
        let available = min(frames - coveredFrames, 512 * stride)
        let count = live || decoded ? available : available / stride * stride
        guard count > 0 else { return }

        let start = coveredFrames
        let data = try input.read(at: start, count: count)
        data.withUnsafeBytes { append($0.bindMemory(to: Float.self)) }
        if live {
            updateLiveBars(from: start)
        } else {
            updateBars(frames: frames, changed: start..<coveredFrames)
        }
    }

    // Anchor live peaks to audio time. Only regroup when the display reaches
    // two peaks per point, so growth normally changes just the last bar.
    mutating func updateLiveBars(from start: Int) {
        let group = peaks.count > Self.maxWidth * 2 ? 2 : 1
        let step = group * block
        if step != liveBarFrames {
            liveBarFrames = step
            bars.removeAll(keepingCapacity: true)
        } else {
            bars.removeLast(bars.count - start / step)
        }
        for i in stride(from: bars.count * group, to: peaks.count, by: group) {
            let peak = group == 2 && i + 1 < peaks.count ? max(peaks[i], peaks[i + 1]) : peaks[i]
            bars.append(sqrt(min(1, peak)))
        }
    }

    // Keep at most four peaks per display bar, even when the recording grows for hours.
    private mutating func compact(for frames: Int) {
        while frames > Self.maxWidth * 4 * block {
            peaks = stride(from: 0, to: peaks.count, by: 2).map { i in
                max(peaks[i], peaks[min(i + 1, peaks.count - 1)])
            }
            block *= 2
            displayedBlocks = 0
        }
    }

    mutating func append(_ samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress else { return }
        add(base, channels: 2, start: coveredFrames, count: samples.count / 2)
    }

    mutating func addStem(_ samples: [Float], stem: Int, start: Int, count: Int) {
        samples.withUnsafeBufferPointer { buffer in
            add(buffer.baseAddress! + stem * 2, channels: PCM.channels, start: start, count: count)
        }
    }

    // Absolute positions keep split blocks and out-of-order model windows aligned.
    private mutating func add(_ base: UnsafePointer<Float>, channels: Int, start: Int, count: Int) {
        let end = start + count
        compact(for: end)
        coveredFrames = max(coveredFrames, end)
        let needed = (end + block - 1) / block
        if needed > peaks.count { peaks.append(contentsOf: repeatElement(0, count: needed - peaks.count)) }
        var frame = start
        while frame < end {
            let index = frame / block
            let length = min(end, (index + 1) * block) - frame
            let pair = base + (frame - start) * channels
            var peak: Float = 0
            if channels == 2 {
                vDSP_maxmgv(pair, 1, &peak, vDSP_Length(length * 2))
            } else {
                var right: Float = 0
                vDSP_maxmgv(pair, vDSP_Stride(channels), &peak, vDSP_Length(length))
                vDSP_maxmgv(pair + 1, vDSP_Stride(channels), &right, vDSP_Length(length))
                peak = max(peak, right)
            }
            if peak.isFinite { peaks[index] = max(peaks[index], peak) }
            frame += length
        }
    }

    mutating func updateBars(frames: Int, changed: Range<Int>? = nil) {
        liveBarFrames = 0
        compact(for: frames)
        // Calculate boundaries on the original timeline so a partial final group
        // cannot move earlier peaks when we compact a long recording.
        let blocks = (frames + PCM.peakFrames - 1) / PCM.peakFrames
        let width = min(blocks, Self.maxWidth)
        let scale = width * (block / PCM.peakFrames)
        var indices = 0..<width
        // Once the duration is fixed only the bars touched by this read can change.
        if let changed, blocks == displayedBlocks, blocks > 0 {
            let first = changed.lowerBound / block
            let end = (changed.upperBound + block - 1) / block
            indices = (first * scale / blocks)..<min(width, (end * scale + blocks - 1) / blocks)
        } else {
            bars = Array(repeating: 0, count: width)
            displayedBlocks = blocks
        }
        for i in indices {
            let start = min(peaks.count, i * blocks / scale)
            let next = i == width - 1 ? peaks.count : (i + 1) * blocks / scale
            let end = min(peaks.count, max(start + 1, next))
            bars[i] = sqrt(min(1, peaks[start..<end].max() ?? 0))
        }
    }
}
