"""Default Full quality benchmark. See Docs/Benchmarks.md for fixture setup."""
import hashlib
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import wave

import torch
import torchaudio
from stem_fission import StemSeparator, load_audio

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "Tests/Fixtures/Zeno"
RATE = 44100
NAMES = ("vocals", "drums", "bass", "other")
HASHES = {
    "bass_cut.wav": "48677452dcdcd4aa15de4df6b2b2de6abe2cd541c5e9626dd23e5e36a8655744",
    "drums_cut.wav": "3076cd98fa257bf866705541d0c8cf2341ec7c0f5a6c09d9104166e7f4a39089",
    "mixture-1.wav": "ba03fdea3340833e51edf4f3fbd9f7113333c3fd8eaadda3119c27d75f34f8a3",
    "other_cut.wav": "39c145ba025802bfb608586c56ff969d119cfe9ffc06a177c58a3e45e8cab0ff",
    "vocals_cut.wav": "7f60dd6203cf943299bc675e49c8e7ceffa594a7a453ceb37217b0a2609f4aa7",
}


def read_clip(filename):
    path = FIXTURE / filename
    if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != HASHES[filename]:
        raise ValueError(f"Missing or changed Zeno fixture: {path}. See Docs/Benchmarks.md")
    audio, rate = load_audio(path)
    if rate != 22050 or audio.shape[0] != 1 or audio.shape[1] < 220500:
        raise ValueError(f"Unexpected format: {path}")
    return audio[0, :220500].double()


def prepare(path):
    stems = torch.stack([read_clip(f"{name}_cut.wav") for name in NAMES])
    demo = read_clip("mixture-1.wav")
    gains = torch.linalg.lstsq(stems.T, demo).solution
    for label, residual in (("unity", demo - stems.sum(0)), ("fitted", demo - stems.T @ gains)):
        print(f"Demo residual ({label}): {20 * torch.log10(residual.norm() / demo.norm()):.3f} dB relative to mix")

    # The demo does not null. Preserve the source balance, round once per stem,
    # then sum integers so the references cancel the actual input exactly.
    up = torchaudio.functional.resample(stems, 22050, RATE, lowpass_filter_width=64,
                                       rolloff=0.95, resampling_method="sinc_interp_kaiser", beta=14.77)
    gain = 0.8 / up.sum(0).abs().max()
    pcm = (up * gain * 32768).round().int()
    mix = pcm.sum(0)
    if max(pcm.abs().max(), mix.abs().max()) > 32767:
        raise ValueError("Reference or input would clip")
    with wave.open(str(path), "wb") as output:
        output.setparams((2, 2, RATE, 0, "NONE", ""))
        output.writeframes(mix[:, None].expand(-1, 2).numpy().astype("<i2").tobytes())
    return pcm[:, None, :].expand(-1, 2, -1).float() / 32768


def run_full(work):
    mix = work / "mix.wav"
    targets = prepare(mix)
    folder = work / "full"
    subprocess.run(["./test.sh", "--filter", "benchmarkSeparation"], cwd=ROOT, check=True,
                   env=dict(os.environ, STEMWISE_BENCHMARK="full", STEMWISE_VERIFY_DIR=str(folder),
                            STEMWISE_QUALITY_MIX=str(mix)))
    audio, rate = load_audio(folder / "Source.wav")
    if rate != RATE or not torch.equal(audio, targets.sum(0)):
        raise ValueError("Decoded input failed the exact null test")
    print(f"Null verified for {audio.shape[1]} stereo frames, zero residual")
    return targets, audio, folder


def sdr(target, estimate):
    if estimate.shape != target.shape or not torch.isfinite(estimate).all():
        raise ValueError("Invalid prediction")
    return (20 * torch.log10(target.double().norm() / (target.double() - estimate).norm())).item()


def compare(targets, audio, folder):
    model = StemSeparator.from_pretrained("v1-Small", weights_dir=ROOT / ".build/reference/weights")
    if (model.device.type, next(model.encoder.parameters()).dtype, model.passes,
            model.overlap, model.extend_edges) != ("cpu", torch.float32, 1, 2, True):
        raise ValueError("Expected Meta's v1-Small CPU FP32 defaults")
    original = model.separate(audio, RATE)
    scores = []
    full_sum = torch.zeros_like(audio)
    print("| Stem | Meta FP32 (dB) | Full (dB) | Full − Meta (dB) |")
    print("| --- | ---: | ---: | ---: |")
    for name, target in zip(NAMES, targets, strict=True):
        full, rate = load_audio(folder / f"{name.capitalize()}.wav")
        if rate != RATE:
            raise ValueError("Unexpected sample rate")
        full_sum += full
        scores.append((sdr(target, original[name]), sdr(target, full)))
    scores.append(tuple(sum(column) / len(NAMES) for column in zip(*scores)))
    for name, (a, b) in zip((*NAMES, "mean"), scores, strict=True):
        print(f"| {name.capitalize()} | {a:.5f} | {b:.5f} | {b-a:+.5f} |")
    for name, total in (("Meta", sum(original.values())), ("Full", full_sum)):
        print(f"{name} output sum residual: {-sdr(audio, total):.3f} dB relative to input")


if __name__ == "__main__":
    with TemporaryDirectory() as work:
        compare(*run_full(Path(work)))
