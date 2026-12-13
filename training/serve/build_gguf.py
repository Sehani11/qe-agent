"""Merge a PEFT LoRA adapter into its base and write ONE servable GGUF.

Ollama 0.40 removed LoRA adapter support (`ADAPTER` in a Modelfile, `adapters`
on /api/create both answer "LoRA adapters are no longer supported"), so the
adapter can no longer be layered over a pulled base at load time. Instead the
LoRA is merged into the fp16 base weights here and the result converted to a
self-contained GGUF that Ollama imports with no base tag at all.

Q8_0, not Q4_K_M: llama.cpp's converter writes Q8_0 directly, while Q4_K_M
needs the compiled `llama-quantize` binary, which this toolchain does not build
(and Ollama 0.40 only quantizes safetensors imports, to int4/int8 formats it
runs through a different engine). Q8_0 is near-lossless; the cost is size
(~1.6 GB for a 1.5B) and some speed against a 4-bit model.

Runs in convert-venv (needs torch, transformers, peft, and llama.cpp's gguf),
never in backend/.venv. Same CLI shape as llama.cpp's convert_lora_to_gguf.py,
which it replaces in model_serving_service:

    convert-venv/Scripts/python.exe training/serve/build_gguf.py \\
        training/outputs/run-xxxx --base-model-id Qwen/Qwen2.5-1.5B-Instruct \\
        --outfile training/outputs/bdd-lora-1.5b-q8_0.gguf
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HF_TO_GGUF = REPO / "llama.cpp" / "convert_hf_to_gguf.py"


def merge(adapter: Path, base_id: str, out_dir: Path) -> None:
    import torch
    from peft import PeftModel
    from transformers import AutoModelForCausalLM, AutoTokenizer

    print(f"merging {adapter.name} into {base_id}", flush=True)
    base = AutoModelForCausalLM.from_pretrained(base_id, torch_dtype=torch.float16)
    merged = PeftModel.from_pretrained(base, str(adapter)).merge_and_unload()
    merged.save_pretrained(out_dir, safe_serialization=True)
    # The tokenizer comes from the BASE, not the adapter dir: the adapter's
    # tokenizer_config.json is written by Kaggle's newer transformers and does
    # not load in the converter venv's pinned one. The chat template is the
    # same either way, and the serving shim verifies that byte for byte.
    AutoTokenizer.from_pretrained(base_id).save_pretrained(out_dir)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("adapter", type=Path)
    ap.add_argument("--base-model-id", required=True)
    ap.add_argument("--outfile", type=Path, required=True)
    args = ap.parse_args()

    if not HF_TO_GGUF.exists():
        print(f"ERROR: {HF_TO_GGUF} not found (clone llama.cpp beside the repo)", file=sys.stderr)
        return 1

    # The merged fp16 model is ~3 GB and only an intermediate, so it lives in a
    # temp dir on the same drive as the output and is always removed.
    work = Path(tempfile.mkdtemp(prefix="merge-", dir=args.outfile.parent))
    try:
        merge(args.adapter, args.base_model_id, work)
        print("converting to GGUF (q8_0)", flush=True)
        done = subprocess.run(
            [sys.executable, str(HF_TO_GGUF), str(work),
             "--outfile", str(args.outfile), "--outtype", "q8_0"],
            check=False,
        )
        return done.returncode
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
