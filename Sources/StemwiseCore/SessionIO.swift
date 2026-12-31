import Foundation
import Synchronization

package struct SessionStatus: Sendable, Equatable {
    package let entry: Separation
    package let quality: Quality
    package var hasSource: Bool { entry.hasSource }
    package let capturing, decoded, running, complete, separationFailed, needsPolling: Bool
    package var recording: Bool { entry.recording }
    package var frames: Int { entry.frames }
    package let ranges: IndexSet
    package let processing: Range<Int>?
    package let bars: [Float]
    package let liveBarFrames: Int?
    package let stemBars: [[Float]]
    package let displayFrames: Int
    package let warning: String?

    package var ready: Int { ranges.count }
    package func canPlay(at frame: Int) -> Bool {
        !capturing && (complete || running || ranges.contains(frame))
    }

    package func canSelect(_ mode: Quality) -> Bool {
        if entry.isStopped(mode) { return quality != mode && (entry[mode]?.ready ?? 0) > 0 }
        return (quality != mode || separationFailed) && (entry.finished(mode) || (hasSource && decoded))
    }

    package func canRestart(_ mode: Quality) -> Bool {
        hasSource && (decoded || (!recording && mode == .draft))
            && (entry.isStopped(mode) || (mode != quality && entry[mode]?.complete == false))
    }

    package func canExport(_ export: Export) -> Bool {
        !capturing && (export == .recording ? recording && hasSource && decoded : complete)
    }

    init(_ session: Session) {
        entry = session.entry
        quality = session.quality
        capturing = session.capturing
        decoded = session.decoded
        running = session.running
        complete = session.complete
        separationFailed = session.separationFailed
        needsPolling = session.needsPolling
        ranges = session.ranges
        processing = session.processing
        bars = session.bars
        liveBarFrames = session.liveBarFrames
        stemBars = session.stemBars
        displayFrames = session.displayFrames
        warning = session.warning
    }
}

// The serial queue owns Session and every file read. The UI samples an immutable
// snapshot, so a stalled main thread cannot starve playback or inference.
package final class SessionIO: @unchecked Sendable {
    private let queue = DispatchQueue(label: "stemwise.io", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let session: Session
    private let latest: Mutex<Result<SessionStatus, Error>>
    package let buffer = MixBuffer()
    package let id: UUID

    package init(_ source: AudioInput, resources: URL, library: Library) throws {
        session = try Session(source, resources: resources, library: library)
        id = session.entry.id
        latest = Mutex(.success(SessionStatus(session)))
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.activate()
        wake()
    }

    package func status() throws -> SessionStatus {
        try latest.withLock { try $0.get() }
    }

    private func wake() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(session.needsPolling ? 25 : 100))
    }

    private func publish() {
        guard !timer.isCancelled else { return }
        let status = SessionStatus(session)
        latest.withLock { $0 = .success(status) }
        if !status.needsPolling {
            if buffer.playing { wake() } else { timer.schedule(deadline: .distantFuture) }
        }
    }

    private func tick() {
        guard !timer.isCancelled else { return }
        do {
            if session.needsPolling {
                let previous = session.quality
                try session.poll()
                if session.quality != previous { buffer.seek(buffer.cursor) }
                publish()
            } else if !buffer.playing {
                timer.schedule(deadline: .distantFuture)
                return
            }
            if buffer.playing { try session.fill(buffer) }
        } catch {
            timer.cancel()
            latest.withLock { $0 = .failure(error) }
        }
    }

    package func stopCapture() {
        queue.sync {
            session.stopCapture()
            publish()
        }
    }

    package func select(_ mode: Quality, position: Int, restart: Bool = false) throws {
        try queue.sync {
            defer { publish() }
            try session.begin(mode, position: position, restart: restart)
            buffer.seek(position)
            wake()
        }
    }

    package func stopProcessing(_ mode: Quality) throws {
        try queue.sync {
            try session.stopProcessing(mode)
            publish()
        }
    }

    package func deleteStems(_ mode: Quality) throws {
        try queue.sync {
            let selected = session.quality == mode
            defer {
                if selected { buffer.seek(buffer.cursor) }
                publish()
            }
            try session.deleteStems(mode)
        }
    }

    package func seek(_ frame: Int) {
        let generation = buffer.seek(frame)
        queue.async { [self] in
            // Playback can advance before this runs. Only a newer seek supersedes this one.
            guard buffer.generation == generation else { return }
            session.prioritize(frame)
            if buffer.playing { tick() }
        }
    }

    package func play(_ value: Bool) {
        buffer.play(value)
        if value { queue.async { self.wake() } }
    }

    package func export(_ export: Export, to url: URL) async throws {
        let write = try queue.sync { try session.exporter(export) }
        try await write(url)
    }

    package func rename(to name: String) throws {
        try queue.sync {
            try session.rename(to: name)
            publish()
        }
    }

    // Once all sessions are closed, let the current Metal command finish
    // before MLX tears down its process-wide GPU state. Never block a switch.
    package static func waitForInference() {
        InferenceThread.jobs.wait()
    }

    package func close() -> Separation? {
        queue.sync {
            timer.cancel()
            session.close()
            return session.invalidInput ? nil : session.entry
        }
    }
}
