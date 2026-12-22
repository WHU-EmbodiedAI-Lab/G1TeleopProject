"""Install private Qwen prompt resources for the Stage C LibTorch client."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import tempfile

from safetensors import safe_open
import torch


PREFIX = "backbone.model.model.language_model."
TOKENIZER = "a5d85b6dcc535e6b93115a9ef287e6132fdbf30270da6218194ba742261173c7"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", required=True, type=Path)
    parser.add_argument("--tokenizer", required=True, type=Path)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--out", type=Path, default=Path.home() / ".local/share/g1-stage-c/language")
    args = parser.parse_args()
    if Path(__file__).resolve().parents[3] in (args.out.resolve(), *args.out.resolve().parents):
        parser.error("Store model weights outside the repository")
    tokenizer = args.tokenizer.read_bytes()
    if hashlib.sha256(tokenizer).hexdigest() != TOKENIZER:
        parser.error("Expected the N1.7 Qwen3-VL tokenizer")
    info = json.loads(args.manifest.read_text())
    if info["profile"] != "g1.brainco.stage_c.v1" or info["backend"] != "libtorch":
        parser.error("A Stage C LibTorch manifest is required")
    index = json.loads((args.checkpoint / "model.safetensors.index.json").read_text())["weight_map"]
    names = sorted(name for name in index if name.startswith(PREFIX))
    embed = PREFIX + "embed_tokens.weight"
    if len(names) != 178 or embed not in names:
        parser.error("Expected the 16-block N1.7 backbone")

    # Match language.load_language's canonical BF16 fingerprint. Check the
    # entire language checkpoint, not just its vocabulary or directory name.
    digest = hashlib.sha256()
    os.umask(0o077)
    torch.set_num_threads(3)
    args.out.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out) as tmp, contextlib.ExitStack() as stack:
        files = {shard: stack.enter_context(safe_open(str(args.checkpoint / shard), framework="pt", device="cpu"))
                 for shard in {index[name] for name in names}}
        table = Path(tmp) / "embedding.bf16"
        with table.open("wb") as output:
            for name in names:
                digest.update(name.encode() + b"\0")
                source = files[index[name]].get_slice(name)
                shape = source.get_shape()
                if name == embed and shape != [151936, 2048]:
                    parser.error("Unexpected embedding table")
                for start in range(0, shape[0], 2048):
                    rows = source[start:start+2048].to(torch.bfloat16).contiguous()
                    raw = rows.view(torch.int16).numpy().astype("<i2", copy=False).tobytes()
                    digest.update(raw)
                    if name == embed:
                        output.write(raw)
        if digest.hexdigest() != info["model"]["language"]:
            parser.error("The checkpoint does not match this model's language backbone")
        manifest_table = args.out / (digest.hexdigest() + ".bf16")
        (Path(tmp) / "tokenizer.json").write_bytes(tokenizer)
        table.replace(manifest_table)
        (Path(tmp) / "tokenizer.json").replace(args.out / "tokenizer.json")
        print(manifest_table, manifest_table.stat().st_size)


if __name__ == "__main__":
    main()
