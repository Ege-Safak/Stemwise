import AVFoundation
import StemwiseCore

final class Playback {
    let io: SessionIO

    init(_ io: SessionIO) { self.io = io }

    // Editing a mix or recording the system output doesn't need an output device.
    private lazy var engine: AVAudioEngine = {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(PCM.sampleRate), channels: 2)!
        let source = AVAudioSourceNode(format: format) { [buffer = io.buffer] _, _, count, audio in
            let out = UnsafeMutableAudioBufferListPointer(audio)
            guard out.count == 2, let l = out[0].mData, let r = out[1].mData else { return kAudio_ParamError }
            buffer.render(Int(count), l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        return engine
    }()

    func setPlaying(_ active: Bool) throws {
        if active { try resumeIfNeeded() }
        io.play(active)
        if !active && engine.isRunning { engine.pause() }
    }

    func resumeIfNeeded() throws {
        if !engine.isRunning { try engine.start() }
    }
}
