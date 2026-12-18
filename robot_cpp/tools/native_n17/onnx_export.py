"""Fixed-shape GR00T export. Keep the multi-GiB weights outside protobuf."""
from pathlib import Path

import onnx
import torch


def export_graph(module, sample, folder: Path):
    # Legacy PyTorch 2.5 exporter. Export without weights to stay below protobuf's
    # 2 GiB message limit, then stream registered buffers to one external file.
    graph = folder / "stage_c.onnx"
    torch.onnx.export(module, sample, str(graph), export_params=False,
                      do_constant_folding=False, opset_version=16,
                      input_names=["image", "state"], output_names=["actions"],
                      dynamo=False)
    model = onnx.load(str(graph), load_external_data=False)
    buffers = dict(module.named_buffers())
    inputs = {v.name: v for v in model.graph.input}
    if not {"image", "state"} <= inputs.keys():
        raise ValueError("Export lost an observation input")
    weights = folder / "stage_c.weights"
    with weights.open("xb") as fp:
        for name, spec in inputs.items():
            if name in ("image", "state"):
                continue
            array = buffers[name].detach().contiguous().numpy()
            if (tuple(d.dim_value for d in spec.type.tensor_type.shape.dim) != array.shape
                    or spec.type.tensor_type.elem_type != onnx.helper.np_dtype_to_tensor_dtype(array.dtype)):
                raise ValueError(f"Invalid parameter layout: {name}")
            if array.nbytes < 65536:
                tensor = onnx.numpy_helper.from_array(array, name)
                model.graph.initializer.append(tensor)
            else:
                offset = fp.tell()
                array.tofile(fp)
                tensor = model.graph.initializer.add()
                tensor.name = name
                tensor.data_type = spec.type.tensor_type.elem_type
                tensor.dims.extend(array.shape)
                tensor.data_location = onnx.TensorProto.EXTERNAL
                for key, value in (("location", weights.name), ("offset", offset), ("length", array.nbytes)):
                    tensor.external_data.add(key=key, value=str(value))
    del model.graph.input[:]
    model.graph.input.extend([inputs["image"], inputs["state"]])
    expected = {"image": [1, 256, 256, 3], "state": [1, 1, 132], "actions": [1, 40, 26]}
    for v in [*model.graph.input, *model.graph.output]:
        t = v.type.tensor_type
        if t.elem_type != onnx.TensorProto.FLOAT or [d.dim_value for d in t.shape.dim] != expected[v.name]:
            raise ValueError(f"Unexpected TensorRT binding: {v}")
    onnx.save(model, str(graph))
    onnx.checker.check_model(str(graph))
