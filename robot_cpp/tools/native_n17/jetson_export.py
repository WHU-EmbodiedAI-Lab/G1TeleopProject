"""Cross-export our fixed MPS Stage C TorchScript to Jetson using PyTorch 2.5.1.

Only trusted, locally exported archives are supported. Never run on arbitrary
models. The C++ loader moves registered CPU buffers to CUDA on the robot.
"""
import argparse
import json
from pathlib import Path

import torch


def _attention_input(value):
    """An expert projection used only by SDPA, possibly in all four steps."""
    for kind in ("aten::unflatten", "aten::transpose"):
        uses = value.uses()
        if len(uses) != 1 or uses[0].user.kind() != kind or uses[0].offset != 0:
            return False
        value = uses[0].user.output()
    return all(use.user.kind() == "aten::scaled_dot_product_attention" and use.offset < 3
               for use in value.uses())


def _batch_condition(graph):
    """Apply each time-only AdaLN projection once to the four time embeddings.

    The sequential action updates and all state-dependent work stay in the
    original order. Only the conditioning path is independent across steps.
    """
    by_weight = {}
    for node in graph.nodes():
        if node.kind() != "aten::linear":
            continue
        uses = node.output().uses()
        if len(uses) == 1 and uses[0].user.kind() == "aten::chunk":
            by_weight.setdefault(node.inputsAt(1), []).append(node)
    if len(by_weight) != 33 or any(len(v) != 4 for v in by_weight.values()):
        raise ValueError("Unexpected timestep projection shape")
    first = next(iter(by_weight.values()))
    inputs = [node.inputsAt(0) for node in first]
    if any([node.inputsAt(0) for node in group] != inputs for group in by_weight.values()):
        raise ValueError("AdaLN projections do not share time embeddings")

    def hoist(node):
        if node.isBefore(first[0]):
            return
        if node.kind() not in {"aten::silu", "aten::linear", "aten::expand", "aten::select",
                                "prim::ListConstruct", "prim::Constant", "aten::Int"}:
            raise ValueError(f"Unexpected time embedding dependency: {node.kind()}")
        for argument in node.inputs():
            hoist(argument.node())
        node.moveBefore(first[0])

    for item in inputs:
        hoist(item.node())
    with graph.insert_point_guard(first[0]):
        tensors = graph.create("prim::ListConstruct", inputs)
        tensors.output().setType(torch._C.ListType.ofTensors())
        graph.insertNode(tensors)
        batch = graph.insert("aten::cat", [tensors.output(), graph.insertConstant(0)])
    for weight, nodes in by_weight.items():
        with graph.insert_point_guard(nodes[0]):
            result = graph.insert("aten::linear", [batch, weight, nodes[0].inputsAt(2)])
            for index, node in enumerate(nodes):
                fields = [graph.insertConstant(i) for i in (0, index, index + 1, 1)]
                node.output().replaceAllUsesWith(graph.insert("aten::slice", [result, *fields]))
        for node in nodes:
            node.destroy()
    graph.lint()


def convert(module, *, trace_device="mps", multiview=False, compact_weights=None):
    if trace_device not in {"mps", "cpu"}:
        raise ValueError("Unknown Stage C graph origin")
    graph = module.graph
    if compact_weights:
        _batch_condition(graph)
    half = set()
    devices = set()
    count = 0
    attention = causal = gelu = 0
    # Q/K/V and gate/up projections consume the same immutable activation.
    # Reuse its FP16 representation for this fixed graph.
    casts = {}

    def cast(value, dtype):
        if multiview and dtype == 5 and value in casts:
            return casts[value]
        result = graph.insert("aten::to", [value, graph.insertConstant(dtype),
                              graph.insertConstant(False), graph.insertConstant(False),
                              graph.insertConstant(None)])
        if multiview and dtype == 5:
            casts[value] = result
        return result

    for node in list(graph.nodes()):
        if node.kind() == "prim::Constant" and str(node.output().type()) == "Device":
            devices.add(node.s("value"))
            node.s_("value", "cuda:0")
        if compact_weights and node.kind() == "aten::repeat_interleave":
            with graph.insert_point_guard(node):
                node.replaceInput(0, cast(node.inputsAt(0), 5))
        if multiview and node.kind() == "aten::scaled_dot_product_attention":
            # Preserve the trained expert masks and dropout.
            with graph.insert_point_guard(node):
                for i in range(3):
                    node.replaceInput(i, cast(node.inputsAt(i), 5))
            attention += 1
            causal += int(node.inputsAt(5).toIValue())
            continue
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

        # Keep the residual stream, RMS and category matmuls in FP32. The
        # single-image export also keeps all attention and GELU in FP32.
        with graph.insert_point_guard(node):
            out = graph.insert("aten::linear", [cast(x, 5), node.inputsAt(1), bias])
            uses = node.output().uses()
            fast_gelu = multiview and len(uses) == 1 and uses[0].user.kind() == "aten::gelu"
            gelu += int(fast_gelu)
            keep_half = fast_gelu or (multiview and _attention_input(node.output()))
            if compact_weights:
                # The other operand is the FP32 residual. PyTorch promotes
                # the sum without a separate full-size cast of this operand.
                residual = len(uses) == 1 and uses[0].user.kind() == "aten::add" and uses[0].offset == 1
                keep_half |= residual or weight.node().s("name") in compact_weights
            node.output().replaceAllUsesWith(out if keep_half else cast(out, 6))
        node.destroy()
    expected = {"mps", "mps:0"} if trace_device == "mps" else {"cpu"}
    if devices != expected or count != (958 if compact_weights else 1057):
        raise ValueError(f"Unexpected Stage C graph: {devices}, {count} projections")
    if multiview and (attention, causal, gelu) != (172, 16, 160):
        raise ValueError(f"Unexpected three-view attention or GELU count: {attention}, {causal}, {gelu}")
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
