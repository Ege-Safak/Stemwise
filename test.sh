#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app="${APP:-Stemwise.app}"
if [[ ! -x "$app/Contents/Resources/ffmpeg" ]]; then
    echo "Run ./build.sh before testing the app." >&2
    exit 1
fi
export STEMWISE_RESOURCES="$(cd "$app/Contents/Resources" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/Stemwise-tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export STEMWISE_INPUT="$work/test.flac"
# Make the input outside the app. The bundled decoder has no FLAC encoder.
xcrun swift - "$STEMWISE_INPUT" <<'SWIFT'
import AVFoundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let file = try AVAudioFile(forWriting: url, settings: [
    AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 96_000,
    AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 16
])
let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000)!
audio.frameLength = audio.frameCapacity
var seed: UInt32 = 1
let channel = audio.floatChannelData![0]
for _ in 0..<28 {
    for i in 0..<Int(audio.frameLength) {
        seed = seed &* 1664525 &+ 1013904223
        channel[i] = Float(Int32(bitPattern: seed)) * (0.05 / Float(Int32.max))
    }
    try file.write(from: audio)
}
file.close()
SWIFT
swift test --build-system swiftbuild --force-resolved-versions -c release --disable-xctest --no-parallel "$@"
