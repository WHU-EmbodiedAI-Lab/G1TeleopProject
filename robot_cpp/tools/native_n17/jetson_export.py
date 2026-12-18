"""Cross-export our fixed MPS Stage C TorchScript to Jetson using PyTorch 2.5.1.

Only trusted, locally exported archives are supported. Never run on arbitrary
models. The C++ loader moves registered CPU buffers to CUDA on the robot.
"""
import argparse
import json
from pathlib import Path

import torch


def convert(module):
    graph = module.graph
    half = set()
    devices = set()
    count = 0
    for node in list(graph.nodes()):
        if node.kind() == "prim::Constant" and str(node.output().type()) == "Device":
            devices.add(node.s("value"))
            node.s_("value", "cuda:0")
        if node.kind() != "aten::linear":
            continue
        count += 1
        x, weight, bias = node.inputs()
        if weight.node().kind() == "aten::flatten":
            weight = weight.node().inputsAt(0)
        for arg in (weight, bias):
            if arg.node().kind() == "prim::Constant" and arg.toIValue() is None:
                continue
            if arg.node().kind() != "prim::GetAttr":
                raise ValueError("Expected a registered linear parameter")
            half.add(arg.node().s("name"))

        # Only dense projections run in FP16. Keep the residual stream, RMS,
        # attention, input/output contract and small category matmuls in FP32.
        with graph.insert_point_guard(node):
            def cast(value, dtype):
                return graph.insert("aten::to", [value, graph.insertConstant(dtype),
                                    graph.insertConstant(False), graph.insertConstant(False),
                                    graph.insertConstant(None)])

            out = graph.insert("aten::linear", [cast(x, 5), node.inputsAt(1), bias])
            node.output().replaceAllUsesWith(cast(out, 6))
        node.destroy()
    if devices != {"mps", "mps:0"} or count != 1057:
        raise ValueError(f"Unexpected Stage C graph: {devices}, {count} projections")
    for name in sorted(half):
        param = getattr(module, name).half()
        if not torch.isfinite(param).all():
            raise ValueError(f"Out of FP16 range: {name}")
        setattr(module, name, param)
    graph.lint()
    print("Converted", count, "linear operations,", len(half), "buffers", flush=True)


@torch.no_grad()
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True, help="Mac MPS model directory")
    parser.add_argument("--reference", type=Path, required=True, help="FP32 reference manifest.json")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.out.resolve().is_relative_to(Path(__file__).resolve().parents[2]):
        parser.error("Store private model artifacts outside the repository")
    manifest = json.loads((args.source / "manifest.json").read_text())
    reference = json.loads(args.reference.read_text())
    if (manifest["device"] != "mps" or manifest["backend"] != "libtorch"
            or manifest["profile"] != "g1.brainco.stage_c.v1"
            or manifest["side"] not in ("left", "right")
            or any(manifest[k] != reference[k] for k in ("profile", "model", "side", "prompt"))):
        raise ValueError("Mismatched checkpoint or task")
    expected = torch.tensor(reference["synthetic_actions"])
    if expected.shape != (40, 26) or not torch.isfinite(expected).all():
        raise ValueError("Invalid FP32 reference")
    torch.set_num_threads(3)
    module = torch.jit.load(str(args.source / "stage_c.pt"), map_location="cpu").eval()
    convert(module)
    args.out.mkdir(mode=0o700, parents=True, exist_ok=False)
    module.save(str(args.out / "stage_c.pt"))
    manifest.update(device="cuda", torch=str(torch.__version__),
                    compute="fp16_linear_fp32_residual", synthetic_actions=reference["synthetic_actions"])
    (args.out / "manifest.json").write_text(json.dumps(manifest, indent=2, allow_nan=False) + "\n")
    print("Exported", manifest["side"], args.out, flush=True)


if __name__ == "__main__":
    main()
