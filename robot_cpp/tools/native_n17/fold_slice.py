"""Fold Slice parameter subgraphs to plain initializers for TensorRT 8.5.

The exported ONNX graph feeds Slice starts/ends/axes/steps through chains of
small constant-only ops (Constant -> Unsqueeze -> ...). TensorRT 8.5 refuses
Slice inputs whose values it cannot prove at parse time ("This version of
TensorRT does not support dynamic axes"). This tool evaluates those chains
with numpy and replaces them with initializers, without loading the large
external weight tensors. Run on the machine that produced the export, next to
the onnx and weights files:

    python3 -B tools/native_n17/fold_slice.py MODEL_DIR

Reads MODEL_DIR/stage_c.onnx (+stage_c.weights) and writes
MODEL_DIR/stage_c.trt.onnx (+stage_c.trt.weights).
"""
import argparse
import sys
from pathlib import Path

import numpy as np
import onnx
from onnx import numpy_helper


def load(dirpath: Path):
    model = onnx.load(str(dirpath / "stage_c.onnx"), load_external_data=False)
    init = {i.name: i for i in model.graph.initializer}
    nodes = {}
    for node in model.graph.node:
        for output in node.output:
            nodes[output] = node
    return model, init, nodes


def eval_const(name, init, nodes, depth=0):
    """Evaluate a small constant-only subgraph with numpy. None if data dependent."""
    if depth > 24:
        return None
    if name in init:
        raw = init[name]
        if raw.HasField("data_location") and raw.data_location == onnx.TensorProto.EXTERNAL:
            return None  # never pull large external weights
        try:
            return numpy_helper.to_array(raw)
        except (ValueError, KeyError):
            return None
    node = nodes.get(name)
    if node is None:
        return None
    op = node.op_type
    values = [eval_const(i, init, nodes, depth + 1) for i in node.input]
    if any(v is None for v in values):
        return None
    try:
        if op == "Unsqueeze":
            axes = values[1].astype(int).tolist()
            out = np.asarray(values[0])
            for axis in sorted(axes):
                out = np.expand_dims(out, axis)
            return out
        if op == "Squeeze":
            out = np.asarray(values[0])
            if len(values) == 1:
                return np.squeeze(out)
            axes = values[1].astype(int).tolist()
            for axis in sorted(axes, reverse=True):
                if out.shape[axis] != 1:
                    return None
                out = np.squeeze(out, axis)
            return out
        if op == "Concat":
            axis = next(a.i for a in node.attribute if a.name == "axis")
            return np.concatenate(values, axis=axis)
        if op == "Cast":
            to = next(a.i for a in node.attribute if a.name == "to")
            return values[0].astype(onnx.helper.tensor_dtype_to_np_dtype(to))
        if op == "Gather":
            axis = next((a.i for a in node.attribute if a.name == "axis"), 0)
            return np.take(values[0], values[1].astype(int), axis=axis)
        if op == "Neg":
            return -values[0]
        if op == "Add":
            return values[0] + values[1]
        if op == "Sub":
            return values[0] - values[1]
        if op == "Mul":
            return values[0] * values[1]
        if op == "Constant":
            for attr in node.attribute:
                if attr.name == "value":
                    return numpy_helper.to_array(attr.t)
            return None
        if op == "Shape":
            return np.asarray(values[0].shape, dtype=np.int64)
        if op == "Slice":
            data = values[0]
            starts, ends = values[1].astype(int), values[2].astype(int)
            axes = values[3].astype(int) if len(values) > 3 else np.arange(len(starts))
            steps = values[4].astype(int) if len(values) > 4 else np.ones(len(starts), int)
            index = [slice(None)] * data.ndim
            for axis, s, e, step in zip(axes, starts, ends, steps):
                index[int(axis)] = slice(int(s), int(e), int(step))
            return data[tuple(index)]
        if op == "Range":
            start, limit, delta = values[0], values[1], values[2]
            if not all(np.issubdtype(v.dtype, np.integer) for v in (start, limit, delta)):
                return None
            return np.arange(int(start), int(limit), int(delta))
        if op == "Expand":
            shape = values[1].astype(int)
            if values[0].size != 1 and values[0].size != int(np.prod(shape)):
                return None
            return np.broadcast_to(values[0], tuple(shape))
        if op == "Where":
            if values[0].size == 1 and values[1].size == 1 and values[2].size == 1:
                return values[1] if bool(values[0]) else values[2]
            return None
        if op == "Equal":
            return values[0] == values[1]
        if op == "NonZero":
            return np.argwhere(values[0])
        if op == "Reshape":
            return np.reshape(values[0], values[1].astype(int).tolist())
    except (ValueError, IndexError, TypeError):
        return None
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    model, init, nodes = load(args.directory)
    folded = 0
    for node in model.graph.node:
        if node.op_type != "Slice":
            continue
        params = node.input[1:]  # starts, ends, [axes, [steps]]
        for position, name in enumerate(params, start=1):
            value = eval_const(name, init, nodes)
            if value is None or not isinstance(value, np.ndarray) or value.size == 0:
                continue
            initializer = numpy_helper.from_array(np.ascontiguousarray(value), name=node.name + "_folded_" + str(position))
            # Drop any previous folded duplicate of the same name.
            for existing in list(model.graph.initializer):
                if existing.name == initializer.name:
                    model.graph.initializer.remove(existing)
            model.graph.initializer.append(initializer)
            node.input[position] = initializer.name
            folded += 1
    if not folded:
        print("No foldable Slice parameters found.", file=sys.stderr)
        sys.exit(1)
    out = args.directory / "stage_c.trt.onnx"
    onnx.save(model, str(out), save_as_external_data=True,
              all_tensors_to_one_file=True, location="stage_c.trt.weights",
              size_threshold=1024)
    print(f"Folded {folded} Slice parameters -> {out}")


if __name__ == "__main__":
    main()
