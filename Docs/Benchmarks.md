# Stemwise benchmarks

## Default quality benchmark

Run [`./benchmark.sh`](../benchmark.sh) after building the app. It compares the release Full worker with Meta’s unmodified Stem Fission v1-Small on the [AirLab Zeno – Signs demo](https://airlabur.github.io/gss/#audio-samples). The four Ground Truth files are isolated references from the MUSDB18 test split. This is a single mono excerpt with a reconstructed mix. Its scores are specific to this protocol.

For setup, place your local copies of `vocals_cut.wav`, `drums_cut.wav`, `bass_cut.wav`, `other_cut.wav` and `mixture-1.wav` in `Tests/Fixtures/Zeno/`. The [scorer](../Tools/Models/benchmark.py) checks all five SHA-256 hashes. Git ignores the audio. Use the following commands from the repository root on Apple silicon. The original FP32 weights download once into `.build/reference/weights` (about 1.8 GB).

```sh
python3.12 -m venv .build/reference
.build/reference/bin/python -m pip install numpy==2.6.0 torch==2.16.0 torchaudio==2.11.1 safetensors \
  git+https://github.com/facebookresearch/stem-fission.git@68b464ecb92f6d6b60747e52a46279b77e401db5
./benchmark.sh
```

1. **Check the demo.** The mono files are 22,050 Hz. The mix has 220,500 samples and each reference has 221,184. The summed references correlate most strongly at zero lag, so we take the first 10 seconds. Subtracting their unity sum from the demo leaves an RMS residual of +4.777 dB relative to the demo. Even a least-squares gain per reference leaves −33.116 dB. These gains are diagnostic only.
2. **Build an exact reference mix.** Resample each source to 44,100 Hz with the same Kaiser settings (width 64, rolloff 0.95, beta 14.77). Apply one common gain for a 0.8 peak on the sum, round each source to PCM16 and sum in a wider integer type. Duplicate the mono sum into both channels. The benchmark aborts unless the four references cancel the app’s decoded input exactly across all 441,000 frames.
3. **Separate and score.** Both engines receive that same PCM. Meta runs PyTorch on CPU at its default FP32 Medium settings. Stemwise uses MLX FP16 and includes its limiter and PCM16 storage. Waveform SDR is `10 log10(sum(reference²) / sum((reference − prediction)²))` across both channels and the entire clip. No prediction is shifted or gain-matched. The mean weights each stem equally. Differences use unrounded scores.

The README converts the mean SDR gap to a linear percentage with `100 × (1 − 10^(−0.00144 / 10))`. This describes the signal-to-distortion ratio, not perceived audio quality.

To check the model weights and synthetic output separately, run `.build/reference/bin/python Tools/Models/verify.py .build/reference/weights` after the benchmark.

The script also reports the residual when each model’s four outputs are summed and subtracted from its input. Small predicts every stem independently, so this diagnostic can be nonzero even when the reference null test passes.

## Resource measurement

Run the [benchmark test](../Tests/StemwiseCoreTests/BenchmarkTests.swift) in a separate process for each mode. Repeat the pair three times for the README measurements.

```sh
STEMWISE_BENCHMARK=draft ./test.sh --filter benchmarkSeparation
STEMWISE_BENCHMARK=full ./test.sh --filter benchmarkSeparation
```

The release test generates 28 seconds of seeded mono noise as 96 kHz FLAC. The bundled FFmpeg decodes it to 1,234,800 stereo frames at 44.1 kHz before timing starts. Draft uses a fixed 9,427-frame prefix for repeatability. Draft makes five predictions and Full makes eight, including the reflected edges.

The timer starts before model loading and stops after all four WAV headers are finalized. It includes processing, crossfades, peak generation and file writes. First playable means the worker published its first complete block, sampled every 5 ms. UI rendering, playback, Library checkpoints, decoding, build time and output hashing are excluded.

Speed is input duration divided by elapsed time. Peak footprint comes from macOS `proc_pid_rusage` for the release test process over its lifetime, including the test harness. MLX peak counts active allocations. The metrics overlap and should never be added. Neither includes the separate decoder process. The table reports median times and the highest peaks of three fresh processes per mode on an Apple M4 with 16 GB, macOS 27.3.1, Swift 6.4.4, with populated Metal caches.

| Mode | First block | Total | Range | Speed | Peak process | Peak active MLX |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Draft | 0.324 s | 1.357 s | 1.311–1.389 s | 20.63× | 748 MiB | 618 MiB |
| Full | 5.127 s | 19.695 s | 18.722–19.858 s | 1.42× | 2,098 MiB | 1,869 MiB |

The pre-refactor implementation ran once per mode with the same benchmark harness. Peak footprint was 2,025 MiB for Draft and 2,860 MiB for Full. Peak active MLX memory was 1,711 MiB and 2,733 MiB respectively. Elapsed times were 1.482 s and 21.048 s. The single control is useful for checking regressions, but too small a sample to claim a precise speedup.

The test hashes the four complete WAV files in mixer order. The before and after hashes matched in each mode. Each process reported less than 1 MiB of MLX active memory once the inference worker drained.
