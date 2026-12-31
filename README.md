<p align="center">
  <img src="Resources/Stemwise.png" width="128" height="128" alt="Stemwise app icon">
</p>

<p align="center">
  <img src="Docs/Preview.png" width="1057" alt="Stemwise in Full mode with five library tracks and separate waveforms for vocals, drums, bass and other">
</p>

<p align="center">
  <a href="https://buymeacoffee.com/egesafak"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" width="132" alt="Buy me a coffee"></a>
</p>

# Stemwise

Stemwise is a music separation app built around **Meta’s Stem Fission**, optimized for Apple silicon with MLX and Metal. Split songs into **vocals, drums, bass and other** entirely on your Mac.

## Features

- Drop in an audio or video file, or record system audio.
- Start listening with **Draft (HTDemucs)** and switch to **Full (Stem Fission v1-Small)** for higher-quality separation. Seek to process any section first.
- Mix with synchronized waveforms, solo, mute and independent gain controls.
- Resume either pass from the Library, or export four stereo WAVs at 44.1 kHz and 16 bits.

## Resource use

Apple M4, 16 GB, macOS 27.3.1. Each run separates the same 28 seconds of generated audio in a fresh release test process. Times are medians of three runs per mode. Memory is the highest process footprint observed.

| Mode | First playable block | Total | Speed | Peak process memory |
| --- | ---: | ---: | ---: | ---: |
| Draft · HTDemucs | 0.32 s | 1.36 s | 20.63× | 748 MiB |
| Full · Stem Fission v1-Small | 5.13 s | 19.70 s | 1.42× | 2,098 MiB |

[Method, MLX memory and reproduction steps](Docs/Benchmarks.md)

## Benchmark

Stemwise Full averaged **0.00144 dB below Meta’s FP32 reference** (≈0.033% lower linear signal-to-distortion ratio) on a 10-second mix rebuilt from the reference stems of [Zeno – Signs](https://airlabur.github.io/gss/#audio-samples). Both ran Stem Fission v1-Small with the default Medium preset. Measured waveform SDR against each Ground Truth stem.

| Stem | Meta FP32 (dB) | Ours (dB) | Diff (dB) |
| --- | ---: | ---: | ---: |
| Vocals | 14.32954 | 14.32948 | -0.00006 |
| Drums | 12.63378 | 12.63199 | -0.00179 |
| Bass | 14.89545 | 14.89237 | -0.00308 |
| Other | 12.34972 | 12.34887 | -0.00084 |
| Mean | 13.55212 | 13.55068 | -0.00144 |

The measured loss was negligible on this clip. This single example does not establish performance across the full MUSDB18 test set. Run `./benchmark.sh` to repeat the comparison. [Fixture setup and scoring method](Docs/Benchmarks.md#default-quality-benchmark)

## How we optimized Stem Fission for Apple silicon

- Keep [Meta’s default Medium preset](https://github.com/facebookresearch/stem-fission#quality-settings) with 8-second windows, 50% overlap and all four stems in one pass.
- Run the network in FP16 with MLX Swift and Metal. Keep spectral analysis, reconstruction and crossfades in FP32.
- Compile fixed-size operations and batch attention without shortening its context.
- Skip silent windows, load only the active model and cap the MLX buffer cache at 128 MiB.
- Decode once at 44.1 kHz and limit peaks before blending. Stemwise saves 16-bit PCM WAVs (half the audio storage of 32-bit float WAVs).

## Library and storage

The Library keeps its own audio in `~/Library/Application Support/Stemwise/Library/`. Right-click a track to rename it, remove either set of stems immediately, or delete the entire entry. Original files and earlier exports stay untouched. If the recording writer falls behind, Stemwise stops and keeps the audio already received.

The source uses about 10 MiB per minute. Each separation adds about 40 MiB per minute, or about 91 MiB total with both versions. Stemwise reserves 512 MiB of free space when processing. Exports on the same APFS volume can share storage with the Library.

## Build

Use an Apple silicon Mac running macOS 15 or later, Xcode with Swift 6.3+ and the **Metal Toolchain** in Xcode → Settings → Components. Initial model setup needs Python 3.12 and about 1 GiB of weights.

```sh
./build.sh --models
open Stemwise.app
```

After setup, use `./build.sh` to rebuild and `./test.sh` to run the release suite. Both accept `APP` to override the bundle path. Set `PYTHON` for another Python 3.12 executable or `CHECKPOINTS` for cached `draft/` and `full/` downloads.

The bundled [FFmpeg 9.1 decoder](Tools/FFmpeg.sh) supports common audio formats and audio streams in MOV, MP4, MKV and WebM. The helper reads only local files and pipes. To supply a standalone arm64 build, set `FFMPEG`.

## Support

If you enjoy using Stemwise, you can [buy me a coffee](https://buymeacoffee.com/egesafak).

## Licensing

Stemwise’s original code is licensed under [GPL-3.0-only](LICENSE).

The [HTDemucs](https://huggingface.co/ssmall256/demucs-mlx/blob/35ecb1a906ec420b1a28069db575ad070d35860e/README.md) and [Stem Fission](https://huggingface.co/jasperketon3/stem-fission-mlx/blob/13c6bd8271cbbaa522d45b256bee8717399398bd/README.md) weights are MIT-licensed. The Stem Fission encoder also carries the [PupuM2D MIT notice](Docs/StemFission-LICENSE.txt).

The bundled FFmpeg helper is licensed under [LGPL-2.1-or-later](Docs/FFmpeg-LICENSE.txt). The [GitHub release](https://github.com/Ege-Safak/Stemwise/releases/tag/0.1) includes the matching FFmpeg source archive. See the [build script](Tools/FFmpeg.sh) for configuration details.

The mixer icons come from Olivier Cléro’s [Qlementine Icons](https://github.com/oclero/qlementine-icons/tree/e4379c4aa703e1950e3846009af64e760dfe7b34/sources/resources/icons/16) and are included under the [MIT license](Sources/Stemwise/Qlementine/LICENSE.txt).
