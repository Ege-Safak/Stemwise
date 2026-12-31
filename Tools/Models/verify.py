"""Optional Full audit against Meta's v1-Small. See Docs/Benchmarks.md."""
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from safetensors import safe_open
from stem_fission import StemSeparator, load_audio
import torch

ROOT = Path(__file__).resolve().parents[2]


def check_weights(folder, component, module):
    file = folder / f"stem_fission_v1_small_{component}.safetensors"
    state = module.state_dict()
    with safe_open(file, framework="pt") as weights:
        if set(weights.keys()) != set(state):
            raise ValueError(f"Unexpected {component} tensor names")
        for name, tensor in state.items():
            # PyTorch convolutions are channels-first. MLX stores channels last.
            if tensor.ndim == 4 or (tensor.ndim == 3 and name.endswith("conv.weight")):
                tensor = tensor.movedim(1, -1)
            actual = weights.get_tensor(name)
            if actual.dtype != torch.float16 or not torch.equal(actual, tensor.half()):
                raise ValueError(f"{component}.{name} differs from Meta's FP16 weights")
    print(f"{component} matched {len(state)} tensors")


def check_audio(model, folder):
    mixture, rate = load_audio(folder / "Source.wav")
    reference = model.separate(mixture, rate)
    for name, expected in reference.items():
        actual, sample_rate = load_audio(folder / f"{name.capitalize()}.wav")
        if sample_rate != rate or actual.shape != expected.shape:
            raise ValueError(f"{name} sample rate or shape changed")
        rms = (actual - expected).square().mean().sqrt().item()
        signal = expected.square().mean().sqrt().item()
        print(f"{name} RMS difference {rms * 32768:.3f} PCM16 steps")
        # Allow for PCM16 rounding on quiet stems and small runtime differences.
        if not rms <= max(0.5 / 32768, signal * 0.01):
            raise ValueError(f"{name} outside reference tolerance")


if __name__ == "__main__":
    torch.set_num_threads(4)
    with TemporaryDirectory() as work:
        folder = Path(work) / "full"
        subprocess.run(["./test.sh", "--filter", "benchmarkSeparation"], cwd=ROOT, check=True,
                       env=dict(os.environ, STEMWISE_BENCHMARK="full", STEMWISE_VERIFY_DIR=str(folder)))
        model = StemSeparator.from_pretrained("v1-Small", device="cpu", dtype=torch.float32,
                                             weights_dir=sys.argv[1] if len(sys.argv) > 1 else None)
        if (model.passes, model.overlap, model.extend_edges) != (1, 2, True):
            raise ValueError("Meta's Small defaults have changed")
        resources = ROOT / os.environ.get("APP", "Stemwise.app") / "Contents/Resources"
        check_weights(resources, "encoder", model.encoder)
        check_weights(resources, "separator", next(iter(model.separators.values())))
        check_audio(model, folder)
