import CoreAudio
import Foundation
import Synchronization

// One tap producer, one serial pipe writer. A slot is reusable only after its
// write completes. Backpressure stops the take instead of dropping samples.
final class CaptureWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "stemwise.pipe", qos: .userInitiated)
    private let sink: FileHandle
    private let slots: Int
    private let stride = 8192 * 2
    private let samples: UnsafeMutablePointer<Float>
    private let pending = Atomic<Int>(0)
    private var next = 0
    private let problem = Atomic<Int32>(0)

    var failure: AudioFailure? {
        switch problem.load(ordering: .acquiring) {
        case 0: return nil
        case ENOBUFS: return AudioFailure("Recording stopped because the audio writer fell behind.")
        case EINVAL: return AudioFailure("Recording stopped because the audio format changed.")
        case let code: return AudioFailure("Recording stopped. " + String(cString: strerror(code)))
        }
    }

    init(_ sink: FileHandle, slots: Int = 64) {
        self.sink = sink
        self.slots = slots
        samples = .allocate(capacity: slots * stride)
        let fd = sink.fileDescriptor
        if fcntl(fd, F_SETNOSIGPIPE, 1) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 { fail(errno) }
    }

    deinit { samples.deallocate() }

    private func fail(_ code: Int32) {
        _ = problem.compareExchange(expected: 0, desired: code, ordering: .releasing)
    }

    func append(_ input: UnsafePointer<AudioBufferList>) {
        guard problem.load(ordering: .acquiring) == 0 else { return }
        guard pending.load(ordering: .acquiring) < slots else {
            fail(ENOBUFS)
            return
        }
        let slot = next
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard !buffers.isEmpty, let first = buffers[0].mData else { return }
        let bytes = Int(buffers[0].mDataByteSize)
        guard bytes > 0 else { return }
        let dst = samples + slot * stride
        let length: Int
        if buffers.count == 1, buffers[0].mNumberChannels == 2,
            bytes.isMultiple(of: PCM.floatStereoBytes), bytes <= stride * 4
        {
            memcpy(dst, first, bytes)
            length = bytes
        } else if buffers.count == 2, buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
            let second = buffers[1].mData, buffers[1].mDataByteSize == bytes,
            bytes.isMultiple(of: 4), bytes * 2 <= stride * 4
        {
            let left = first.assumingMemoryBound(to: Float.self)
            let right = second.assumingMemoryBound(to: Float.self)
            for i in 0..<(bytes / 4) {
                dst[2 * i] = left[i]
                dst[2 * i + 1] = right[i]
            }
            length = bytes * 2
        } else {
            fail(EINVAL)
            return
        }
        next = (next + 1) % slots
        pending.add(1, ordering: .relaxed)
        queue.async { [self] in
            defer { pending.subtract(1, ordering: .releasing) }
            if !pipeFailed { write(slot, length) }
        }
    }

    private var pipeFailed = false  // Writer queue only.

    private func write(_ slot: Int, _ length: Int) {
        let bytes = UnsafeRawPointer(samples + slot * stride)
        var offset = 0
        while offset < length {
            let n = Darwin.write(sink.fileDescriptor, bytes + offset, length - offset)
            if n > 0 {
                offset += n
                continue
            }
            if errno == EINTR { continue }
            if errno == EAGAIN {
                var fd = pollfd(fd: sink.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                if poll(&fd, 1, 1000) > 0 { continue }
                fail(ETIMEDOUT)
            } else {
                fail(errno)
            }
            pipeFailed = true
            return
        }
    }

    func finish() {
        queue.async { [sink] in try? sink.close() }
    }
}
