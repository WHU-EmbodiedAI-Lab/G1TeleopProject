"""Windows PyTorch equivalent of native_n17/engine.cpp for the exported Stage C graph."""

import base64
import json
import re
from pathlib import Path

import numpy as np
import torch

from stage_support import PROFILE, SCHEMA, read_json, require


LAYOUT = "instruction_incompatible"
MODEL = "model_incompatible"
INVALID = "invalid_instruction"
TABLE = "instruction_table_unavailable"
PAD = 151655


def manifest(args):
    data, _ = read_json(args.model / "manifest.json", "model_unavailable")
    require((args.model / "stage_c.pt").is_file(), "model_unavailable")
    require(data.get("side") == args.expected_side, "model_side_mismatch")
    views = data.get("num_images", 1)
    require(data.get("profile") == SCHEMA and data.get("backend") == "libtorch" and
            data.get("device") in ("cuda", "cpu", "mps") and type(views) is int and views in (1, 3), MODEL)
    if views == 3:
        meta = data["model"]
        require(data.get("checkpoint", PROFILE) == PROFILE and data["image_width"] == 448 and
                data["image_height"] == 256 and meta["image_slots"] == 3 and
                meta["visual_inputs"] == ["ego_view", "wrist_left", "wrist_right"], MODEL)
        require(data["side"] != "left" or args.instruction_b64 or data.get("default_instruction_b64"), INVALID)
    return data


def instruction(encoded, views, cells):
    require(isinstance(encoded, str) and 4 <= len(encoded) <= 3200, INVALID)
    body = json.loads(base64.b64decode(encoded, validate=True))
    require(isinstance(body, dict) and set(body) == {"text", "ids"}, INVALID)
    text, ids = body["text"], body["ids"]
    require(isinstance(text, str) and text.strip() and len(text.encode()) <= 512 and
            "<|" not in text and "|>" not in text and
            all(c == "\n" or ord(c) >= 32 and ord(c) != 127 for c in text), INVALID)
    require(isinstance(ids, list) and 72 <= len(ids) <= 199 and all(type(i) is int for i in ids) and
            ids[:69] == [151644, 872, 198, 151652] + [PAD]*64 + [151653] and
            ids[-2:] == [151645, 198] and all(0 <= i < 151643 for i in ids[69:-2]), INVALID)
    expanded = ids[:3] + ([151652] + [PAD]*cells + [151653])*views + ids[69:]
    return text, expanded


def embeddings(data, ids):
    digest = data["model"].get("language")
    require(isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest), LAYOUT)
    path = Path.home() / ".local/share/g1-stage-c/language" / (digest + ".bf16")
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == 151936*4096, TABLE)
    # Only the selected vocabulary rows are read into RAM.
    raw = bytearray(len(ids)*4096)
    with path.open("rb") as table:
        for n, idx in enumerate(ids):
            if idx != PAD:
                table.seek(idx*4096)
                require(table.readinto(memoryview(raw)[n*4096:(n+1)*4096]) == 4096, TABLE)
    inputs = torch.frombuffer(raw, dtype=torch.bfloat16).reshape(len(ids), 2048).float()
    require(bool(torch.isfinite(inputs).all()), TABLE)
    return inputs


def image_mask(length, views, cells):
    mask = torch.zeros(length, dtype=torch.bool)
    for j in range(views):
        start = 4 + j*(cells+2)
        mask[start:start+cells] = True
    return mask


def rotary(length, views, cells):
    # Position axes are temporal, height, width interleaved in the first 60 channels.
    cols = cells // 8
    pos = torch.empty((length, 64), dtype=torch.float32)
    shift = 0
    for i in range(length):
        cell = (i-4) % (cells+2)
        if 4 <= i < 3 + views*(cells+2) and cell < cells:
            pos[i].fill_(i - shift - cell)
            pos[i, 1:60:3] += cell // cols
            pos[i, 2:60:3] += cell % cols
            if cell+1 == cells:
                shift += cells - max(8, cols)
        else:
            pos[i].fill_(i - shift)
    inv = torch.pow(5_000_000.0, torch.arange(64, dtype=torch.float32) / 64).reciprocal()
    return (pos * inv).repeat(1, 2)


def specialize(graph, old, length, views):
    # Only rewrite the four sequence reshapes of each language attention layer.
    qkv, output = [1, old, -1, 128], [1, old, 2048]
    uses = {f"tensor_{i}": 0 for i in range(495, 500)}
    layers, causal = [], 0
    for node in graph.nodes():
        if node.kind() == "prim::GetAttr" and node.s("name") in uses:
            uses[node.s("name")] += len(node.output().uses())
        elif node.kind() == "aten::scaled_dot_product_attention" and node.inputsSize() >= 6:
            causal += int(node.inputsAt(5).toIValue() is True)
        elif node.kind() == "aten::reshape":
            value = node.inputsAt(1)
            shape = value.toIValue()
            if value.node().kind() == "prim::ListConstruct":
                shape = [v.toIValue() for v in value.node().inputs()]
            if shape == qkv or shape == output:
                require(shape == (output if len(layers) % 4 == 3 else qkv), LAYOUT)
                layers.append((node, shape))
    counts = list(uses.values())
    explicit = causal == 0 and counts == [1, 1, 16, 32, 32]
    fused = views == 3 and causal == 16 and counts in ([1, 1, 0, 32, 32], [1, 1, 0, 32, 1])
    require(len(layers) == 64 and (explicit or fused), LAYOUT)
    if old != length:
        for node, shape in layers:
            with graph.insert_point_guard(node):
                node.replaceInput(1, graph.insertConstant([1, length, *shape[2:]]))
        graph.lint()


def configure(module, data, encoded, views):
    buffers = dict(module.named_buffers())
    mask = buffers.get("tensor_496")
    require(mask is not None and mask.dtype == torch.bool and mask.ndim == 1, MODEL)
    cells = 112 if views == 3 else 64
    prefix = 3 + views*(cells+2)
    old = len(mask)
    require(1 <= old-prefix-2 <= 128 and torch.equal(mask, image_mask(old, views, cells)), MODEL)
    if encoded is None:
        return data.get("prompt")
    text, ids = instruction(encoded, views, cells)
    for i, shape in enumerate(((old, 2048), (old,), (old, old), (old, 128), (old, 128)), 495):
        value = buffers.get(f"tensor_{i}")
        dtype = torch.bool if i in (496, 497) else torch.float32
        require(value is not None and value.dtype == dtype and tuple(value.shape) == shape, LAYOUT)
    inputs = embeddings(data, ids)
    original = buffers["tensor_495"]
    require(torch.equal(inputs[:prefix], original[:prefix]) and torch.equal(inputs[-2:], original[-2:]), LAYOUT)
    length = len(ids)
    angles = rotary(length, views, cells)
    specialize(module.graph, old, length, views)
    module.tensor_495 = inputs
    module.tensor_496 = image_mask(length, views, cells)
    module.tensor_497 = torch.ones(length, length, dtype=torch.bool).triu(1)
    module.tensor_498 = angles.cos()
    module.tensor_499 = angles.sin()
    return text


class StageC:
    def __init__(self, args, data):
        torch.set_num_threads(min(torch.get_num_threads(), 6))
        self.device = args.device
        if self.device == "auto":
            self.device = "cuda" if torch.cuda.is_available() else "cpu"
        require(self.device != "cuda" or torch.cuda.is_available(), "cuda_unavailable")
        self.views = data.get("num_images", 1)
        module = torch.jit.load(str(args.model / "stage_c.pt"), map_location="cpu").eval()
        # map_location remaps stored buffers only. Exported aten::to/arange
        # operations also contain Device literals. Never modify the archive.
        for node in module.graph.nodes():
            if node.kind() == "prim::Constant" and str(node.output().type()) == "Device":
                require(node.s("value") in ("cpu", "cuda", "cuda:0", "mps", "mps:0"), MODEL)
                node.s_("value", "cuda:0" if self.device == "cuda" else "cpu")
        module.graph.lint()
        encoded = args.instruction_b64
        if encoded is None and self.views == 3:
            encoded = data.get("default_instruction_b64")
        self.prompt = configure(module, data, encoded, self.views)
        self.module = module.to(self.device)
        self.shape = (self.views, 256, 448 if self.views == 3 else 256, 3)

    def infer(self, rgb, state):
        require(rgb.shape == self.shape and rgb.dtype == np.uint8, MODEL)
        result = self.module(torch.from_numpy(rgb), torch.from_numpy(state)).cpu().contiguous()
        require(result.shape == (1, 40, 26) and result.dtype == torch.float32 and
                bool(torch.isfinite(result).all()), "inference_failed")
        return result[0].numpy()

    def warm(self):
        for _ in range(2):
            self.infer(np.zeros(self.shape, dtype=np.uint8), np.zeros((1, 1, 132), dtype=np.float32))
