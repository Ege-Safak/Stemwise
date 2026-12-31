import Foundation
import os
import simd

// SessionIO is the sole producer. The render callback never does I/O,
// waits for a lock, or advances the playhead into an unprocessed section.
package final class MixBuffer: @unchecked Sendable {
    static let capacity = PCM.sampleRate * 2
    private let data = UnsafeMutablePointer<Float>.allocate(capacity: capacity * PCM.channels)
    private var stereo = [Int16](repeating: 0, count: capacity * 2)

    private struct State {
        var generation = 0
        var cursor = 0
        var end = 0
        var playing = false
        var levels = SIMD4<Float>.zero
        var targets = SIMD4<Float>(repeating: 1)
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    package var cursor: Int { state.withLock { $0.cursor } }
    var generation: Int { state.withLock { $0.generation } }
    var playing: Bool { state.withLock { $0.playing } }

    deinit { data.deallocate() }

    @discardableResult
    func seek(_ to: Int) -> Int {
        state.withLock {
            $0.generation += 1
            $0.cursor = to
            $0.end = to
            $0.levels = .zero
            return $0.generation
        }
    }

    func play(_ active: Bool) { state.withLock { $0.playing = active } }

    package func update(_ strips: [Strip]) {
        precondition(strips.count == Stem.allCases.count)
        let anySolo = strips.contains(where: \.solo)
        var targets = SIMD4<Float>.zero
        for i in strips.indices { targets[i] = strips[i].gain(anySolo: anySolo) }
        state.withLock { [targets] in $0.targets = targets }
    }

    // A seek empties the ring immediately. Discard a read that crossed a seek.
    func prefetch(_ files: [FileHandle], ranges: IndexSet) throws {
        let (start, cursor, generation) = state.withLock { ($0.end, $0.cursor, $0.generation) }
        // Refill in roughly one-second reads during steady playback. Seeks
        // and newly playable sections still refill an empty ring immediately.
        guard start - cursor <= Self.capacity / 2 else { return }
        guard let range = ranges.rangeView.first(where: { $0.contains(cursor) }) else { return }
        let end = min(range.upperBound, cursor + Self.capacity)
        var next = start
        while next < end {
            let slot = next % Self.capacity
            let count = min(end - next, Self.capacity - slot)
            let size = count * WAV.frameBytes
            for (stem, file) in files.enumerated() {
                let bytes = pread(file.fileDescriptor, &stereo, size, off_t(WAV.offset(next)))
                if bytes < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard bytes == size else { throw AudioFailure("Incomplete stem buffer.") }
                let dst = data + slot * PCM.channels + 2 * stem
                for frame in 0..<count {
                    dst[frame * PCM.channels] = Float(stereo[frame * 2]) / 32768
                    dst[frame * PCM.channels + 1] = Float(stereo[frame * 2 + 1]) / 32768
                }
            }
            next += count
        }
        if next > start {
            state.withLock { [next] in
                if $0.generation == generation { $0.end = next }
            }
        }
    }

    package func render(_ n: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        let used =
            state.withLockIfAvailableUnchecked { state -> Int in
                guard state.playing else { return 0 }
                let count = min(n, state.end - state.cursor)
                var levels = state.levels
                let targets = state.targets
                var smoothing = levels != targets
                for i in 0..<count {
                    if smoothing {
                        let delta = targets - levels
                        levels += delta * 0.015
                        levels.replace(with: targets, where: simd_abs(delta) .< 0.00001)
                        smoothing = levels != targets
                    }
                    let samples = data + ((state.cursor + i) % Self.capacity) * PCM.channels
                    var l: Float = 0
                    var r: Float = 0
                    for s in 0..<4 {
                        l += samples[2 * s] * levels[s]
                        r += samples[2 * s + 1] * levels[s]
                    }
                    left[i] = min(1, max(-1, l))
                    right[i] = min(1, max(-1, r))
                }
                state.levels = levels
                state.cursor += count
                return count
            } ?? 0
        if used < n {
            (left + used).update(repeating: 0, count: n - used)
            (right + used).update(repeating: 0, count: n - used)
        }
    }
}
