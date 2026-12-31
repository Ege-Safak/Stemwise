"""Export one HTDemucs prediction and package the native Stem Fission weights."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

import mlx.core as mx
import numpy as np

DRAFT = "ssmall256/demucs-mlx/resolve/35ecb1a906ec420b1a28069db575ad070d35860e"
FULL = "jasperketon3/stem-fission-mlx/resolve/13c6bd8271cbbaa522d45b256bee8717399398bd"


def checkpoint(folder, repo, name, sha):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / name
    candidate = path if path.exists() else path.with_suffix(".part")
    if candidate != path:
        url = f"https://huggingface.co/{repo}/{name}"
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", candidate, url], check=True)
    with candidate.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != sha:
            raise ValueError(f"Wrong checkpoint or configuration: {candidate}")
    if candidate != path:
        candidate.replace(path)
    return path


def draft(folder, dest, manifest):
    checkpoint(folder, DRAFT, "htdemucs.safetensors", manifest["draftWeights"])
    checkpoint(folder, DRAFT, "htdemucs_config.json", manifest["draftConfig"])
    os.environ.update(DEMUCS_MLX_CACHE_DIR=str(folder), DEMUCS_MLX_NO_DOWNLOAD="1")
    from demucs_mlx.api import Separator

    # Swift handles the single random shift and overlapping windows.
    separator = Separator(model="htdemucs", shifts=0, split=False, attention_precision="fp32")
    model, = separator.model.models
    frames = round(float(model.segment) * separator.samplerate)
    stems = manifest["stems"]
    if frames != 343980 or separator.samplerate != manifest["sampleRate"] or sorted(model.sources) != sorted(stems):
        raise ValueError("Incompatible HTDemucs configuration")
    order = mx.array([model.sources.index(s) for s in stems])

    def separate(stereo):
        y = model(mx.contiguous(stereo.T)[None])[0]
        return y[order].transpose(2, 0, 1).reshape(frames, 2 * len(stems))

    # Warm the spectral transforms and compare a non-silent stereo window
    # to the upstream model before accepting the exported graph.
    audio = np.random.default_rng(37).normal(0, 0.04, (frames, 2)).astype("f")
    x = mx.array(audio)
    reference = np.asarray(separate(x))
    target = dest / "draft.mlxfn"
    # MLX 0.32 cannot serialize Contiguous. Express these layout conversions
    # as reshape operations only during tracing, including inside mlx-spectro.
    with patch.object(mx, "contiguous", lambda a: a.reshape(-1).reshape(a.shape)):
        mx.export_function(str(target), separate, x)
    run = mx.compile(mx.import_function(str(target)))
    actual = np.asarray(run(x)[0])
    error = np.linalg.norm(actual - reference) / np.linalg.norm(reference)
    if actual.shape != (frames, 2 * len(stems)) or actual.dtype != np.float32 or not error < 0.0001:
        raise ValueError(f"HTDemucs export failed validation, relative error {error}")
    print(f"HTDemucs export relative RMS error {error:.6g}")
    # MLX serializes process-local array IDs. The reference export's digest
    # identifies compatible passes, while each new graph gets its own checksum.
    with target.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    (dest / "draft.sha256").write_text(digest + "\n")


if __name__ == "__main__":
    src, resources = (Path(arg).resolve() for arg in sys.argv[1:])
    manifest = json.loads((resources / "manifest.json").read_text())
    if mx.__version__ != manifest["mlx"]:
        raise RuntimeError(f"Use MLX {manifest['mlx']} to match the Swift runtime.")
    mx.set_cache_limit(128 * 1024**2)
    with TemporaryDirectory(dir=resources) as temp:
        dest = Path(temp)
        draft(src / "draft", dest, manifest)
        for component in ["encoder", "separator"]:
            name = f"stem_fission_v1_small_{component}.safetensors"
            file = checkpoint(src / "full", FULL, name, manifest[component])
            shutil.copyfile(file, dest / name)
        for artifact in dest.iterdir():
            artifact.replace(resources / artifact.name)
