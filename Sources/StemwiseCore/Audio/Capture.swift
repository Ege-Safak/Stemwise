import CoreAudio
import Foundation

package protocol AudioSource {
    var rate: Int { get }
    var input: Pipe { get }
    var failure: AudioFailure? { get }
    func start() throws
    func stop()
}

// A private, audio-only tap. Playback is disabled while capturing to keep the
// mix out of its own input. No microphone or display stream is created.
package final class Capture: AudioSource {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "stemwise.tap", qos: .userInitiated)
    private var writer: CaptureWriter?
    package var failure: AudioFailure? { writer?.failure }
    package let input = Pipe()
    private var closed = false
    package private(set) var rate = 0

    private func check(_ status: OSStatus) throws {
        if status != noErr {
            throw AudioFailure(
                "Cannot record system audio (\(status)). Check System Settings → Privacy & Security → Screen & System Audio Recording."
            )
        }
    }

    package init() throws {
        do {
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.name = "Stemwise"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try check(AudioHardwareCreateProcessTap(description, &tap))
            let options: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Stemwise",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ]
                ],
            ]
            try check(AudioHardwareCreateAggregateDevice(options as CFDictionary, &device))
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: format))
            try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format))
            guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2,
                format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                format.mBitsPerChannel == 32, format.mSampleRate > 0
            else {
                throw AudioFailure("System capture requires a stereo floating-point output device.")
            }
            rate = Int(format.mSampleRate.rounded())
        } catch {
            stop()
            throw error
        }
    }

    package func start() throws {
        let writer = CaptureWriter(input.fileHandleForWriting)
        self.writer = writer
        if let failure = writer.failure { throw failure }
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, _, _ in
                writer.append(input)
            })
        try check(AudioDeviceStart(device, proc))
    }

    package func stop() {
        guard !closed else { return }
        closed = true
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        writer?.finish()
    }
    deinit { stop() }
}
