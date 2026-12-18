"""Offline, fixed-task GR00T Stage C TorchScript or ONNX export. Never export actual observations."""
import argparse
import json
from pathlib import Path
import sys

import torch

ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lab-root", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--side", choices=["right", "left"], default="right")
    parser.add_argument("--device", choices=["mps", "cuda"], default="mps")
    parser.add_argument("--format", choices=["torchscript", "onnx"], default="torchscript",
                        help="ONNX uses CPU only. Build the plan on the target NVIDIA system.")
    args = parser.parse_args()
    onnx = args.format == "onnx"
    sys.dont_write_bytecode = True
    if ROOT in args.out.resolve().parents or args.out.resolve() == ROOT:
        parser.error("Use a new private directory outside the repository")
    sys.path.insert(0, str(ROOT / "tools"))
    sys.path.insert(0, str(args.lab_root.resolve()/"G1Cola"))
    import n17_infer
    import shadow
    import vision
    import language
    import expert

    if shadow.io.STATS != json.loads((ROOT/"config/n17_stats.json").read_text()):
        parser.error("Unexpected statistics")
    args.out.mkdir(mode=0o700, parents=True, exist_ok=False)
    cola = n17_infer.model(shadow, "cpu" if onnx else args.device)
    task = cola.set_task(args.side)
    net = cola.net

    class FixedTask(torch.nn.Module):
        def __init__(self):
            super().__init__()
            # Register buffers so traced operations refer to parameters, not inline
            # copies of the checkpoint. No archived state or image enters the graph.
            tensors = [*net.tower.weights.values(), net.tower.position, net.tower.cos, net.tower.sin,
                       *net.language.weights.values(), net.language.inputs, net.language.image_mask,
                       net.language.causal, net.language.cos, net.language.sin,
                       *net.w.values(), net.noise]
            for i, value in enumerate(tensors):
                self.register_buffer("tensor_" + str(i), value)

        def forward(self, image, state):
            tokens, deep = vision.all_features(net.tower, image)
            vl, mask = language.forward(net.language, tokens, deep)
            actions, _ = expert.forward(net.w, vl, mask, state, net.noise)
            return actions[:, :, :26].contiguous()

    def tensor_patches(rgb):
        # The caller already did the center crops and all OpenCV INTER_AREA resizes.
        x = (rgb.float() / 255.0 - 0.5) / 0.5
        x = x.view(1, 8, 2, 16, 8, 2, 16, 3).permute(0, 1, 4, 2, 5, 7, 3, 6)
        if onnx:
            # Keep all ranks <= 8 for TensorRT. Duplicate the temporal slice of
            # each channel after collapsing spatial patch indices.
            x = x.reshape(1, 256, 3, 1, 16, 16)
            return torch.cat([x, x], 3).reshape(1, 256, 1536)
        return x.unsqueeze(-3).expand(-1, -1, -1, -1, -1, -1, 2, -1, -1).reshape(1, 256, 1536)

    sample = (torch.zeros(1, 256, 256, 3, dtype=torch.float32 if onnx else torch.uint8), torch.zeros(1, 1, 132))
    original = vision._patchify
    try:
        vision._patchify = tensor_patches
        with torch.no_grad():
            if onnx:
                from onnx_export import export_graph
                module = FixedTask().eval()
                export_graph(module, sample, args.out)
                # Same deterministic inputs as C++ --benchmark. No camera data is persisted.
                rgb = ((torch.arange(256 * 256 * 3) * 37 + 13) % 256).float().reshape(1, 256, 256, 3)
                state = torch.zeros(1, 1, 132)
                state[0, 0, :26] = (torch.arange(26) - 13) / 16.0
                reference = module(rgb, state)[0].tolist()
            else:
                module = torch.jit.trace(FixedTask().eval(), sample, check_trace=False)
    finally:
        vision._patchify = original
    if not onnx:
        module.save(str(args.out/"stage_c.pt"))
    info = {"side": args.side, "prompt": task["text"], "model": cola.config,
            "profile": "g1.brainco.stage_c.v1", "torch": str(torch.__version__), "device": "cuda" if onnx else args.device,
            "backend": "tensorrt" if onnx else "libtorch"}
    if onnx:
        info["synthetic_actions"] = reference
    (args.out/"manifest.json").write_text(json.dumps(info, indent=2, allow_nan=False)+"\n")
    print("Export complete", flush=True)


if __name__ == "__main__":
    main()
