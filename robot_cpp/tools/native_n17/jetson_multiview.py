"""Cross-export one trusted three-view GR00T N1.7 checkpoint for the G1 Jetson.

The two task folders hard-link a single graph. On the left the native client
installs the corresponding prompt before the first forward pass.

Run from the lab directory with its pinned PyTorch environment:
    gr00t-n17-mac/simulation/.venv/bin/python -B \
        遥操程序/robot_cpp/tools/native_n17/jetson_multiview.py \
        --checkpoint Models/checkpoint-12000 --lab-root . \
        --out ~/.local/share/g1-stage-c/checkpoint-12000
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
SLOT = "new_embodiment"
VIEWS = ["ego_view", "wrist_left", "wrist_right"]
LENGTH = 365
SLICES = tuple(slice(i, i + 112) for i in (4, 118, 232))
SEED = 91407


def require(cond, message):
    if not cond:
        raise ValueError(message)


def load(path):
    return json.loads(path.read_text())


def write(path, value):
    with path.open("x") as out:
        json.dump(value, out, indent=2, allow_nan=False)
        out.write("\n")


def statistics(checkpoint):
    cfg = load(checkpoint / "config.json")
    proc = load(checkpoint / "processor_config.json")["processor_kwargs"]
    modalities = proc["modality_configs"][SLOT]
    require(load(checkpoint / "embodiment_id.json")[SLOT] == 10 and
            cfg["select_layer"] == 16 and cfg["backbone_embedding_dim"] == 2048 and
            cfg["diffusion_model_cfg"]["num_layers"] == 32 and
            cfg["num_inference_timesteps"] == 4 and cfg["action_horizon"] == 40 and
            cfg["max_action_dim"] == cfg["max_state_dim"] == 132, "Incompatible model")
    require(proc["use_percentiles"] and proc["clip_outliers"] and not proc["use_mean_std"] and
            not proc["apply_sincos_state_encoding"] and not proc["exclude_state"] and
            proc["shortest_image_edge"] == 256 and proc["crop_fraction"] == .95 and
            not proc["letter_box_transform"] and proc["formalize_language"], "Incompatible processor")
    require(modalities["video"]["modality_keys"] == VIEWS and
            modalities["video"]["delta_indices"] == modalities["state"]["delta_indices"] == [0] and
            modalities["action"]["delta_indices"] == list(range(16)) and
            [m["rep"] for m in modalities["action"]["action_configs"]] == ["ABSOLUTE"] * 2 and
            modalities["state"]["modality_keys"] == modalities["action"]["modality_keys"] == ["arms", "hands"],
            "Expected head, left wrist, right wrist and absolute 26-axis commands")
    data = load(checkpoint / "experiment_cfg/dataset_statistics.json")[SLOT]
    require(data == load(checkpoint / "statistics.json")[SLOT], "Statistics disagree")
    # Reuse only the G1-29 motor names and rate, never another model's
    # percentiles. This training set has all twelve active finger channels.
    layout = load(ROOT / "config/n17_stats.json")
    profile = {key: layout[key] for key in ("slot", "source_sha256", "joint_names", "action_rep", "control_hz",
                                           "valid_horizon", "padded_horizon", "clip_outliers")}
    require(profile["slot"] == SLOT and profile["control_hz"] == 20 and
            profile["valid_horizon"] == 16 and profile["padded_horizon"] == 40 and
            profile["action_rep"] == ["ABSOLUTE"] * 2 and profile["clip_outliers"],
            "Unexpected G1 controller profile")
    profile["source_sha256"] = {key: hashlib.sha256((checkpoint / key).read_bytes()).hexdigest()
                                for key in ("processor_config.json", "experiment_cfg/dataset_statistics.json")}
    for kind in ("state", "action"):
        profile[kind] = {}
        for p in ("q01", "q99"):
            a, h = (data[kind][k][p] for k in ("arms", "hands"))
            require(len(a) == 14 and len(h) == 12, "Unexpected controller dimensions")
            profile[kind][p] = a + h
        require(all(lo <= hi for lo, hi in zip(profile[kind]["q01"], profile[kind]["q99"])),
                "Invalid normalization bounds")
    return profile


def prompt(side, tokenizer, views):
    text = f"pick up the coca cola bottle with your {side} hand and place it on the white plate"
    images = "<|vision_start|><|image_pad|><|vision_end|>" * views
    template = f"<|im_start|>user\n{images}{text}<|im_end|>\n"
    ids = []
    # The console passes the original 64-cell single-image format. The
    # Jetson runner expands those delimiters to the model's actual layout.
    cells = 64 if views == 1 else 112
    for ident in tokenizer.encode(template, add_special_tokens=False).ids:
        ids.extend([ident] * (cells if ident == 151655 else 1))
    require(len(ids) == 23 + views * (cells + 2) and
            all(ids[group.start:group.start+cells] == [151655] * cells for group in SLICES[:views]),
            "Image tokens mismatch")
    return dict(text=text, ids=ids)


def tower_and_expert(checkpoint):
    from contextlib import ExitStack
    import torch
    from safetensors import safe_open
    import vision

    index = load(checkpoint / "model.safetensors.index.json")["weight_map"]
    visual, action = {}, {}
    image_digest, expert_digest = hashlib.sha256(), hashlib.sha256()
    with ExitStack() as stack:
        files = {shard: stack.enter_context(safe_open(str(checkpoint / shard), framework="pt", device="cpu"))
                 for shard in set(index.values())}
        for name in sorted(index):
            if name.startswith(vision.PREFIX):
                dest, key, digest = visual, name[len(vision.PREFIX):], image_digest
            elif name.startswith("action_head."):
                dest, key, digest = action, name, expert_digest
            else:
                continue
            src = files[index[name]]
            if name.endswith((".W", ".b")):
                data = src.get_slice(name)
                require(data.get_shape()[0] == 32, "Invalid embodiment axis")
                value = data[10:11][0].clone()
            else:
                value = src.get_tensor(name)
            require(value.dtype == torch.float32 and value.is_contiguous(), f"Unexpected storage for {name}")
            digest.update(name.encode() + b"\0")
            digest.update(memoryview(value.numpy()).cast("B"))
            dest[key] = value
    require(len(visual) == 315 and len(action) == 537, "Unexpected network layout")
    pos = wide_position(visual["pos_embed.weight"])
    tower = vision.Tower(visual, torch.device("cpu"), image_digest.hexdigest(), *pos)
    return tower, action, expert_digest.hexdigest()


def three_view_language(checkpoint, ids):
    import dataclasses
    import torch
    from safetensors import safe_open
    import language

    # The frozen language backbone must match the tokenizer table used by
    # the native launcher. Unlike the vision and action layers it was not tuned.
    base = language.load_language(checkpoint, "cpu")
    key = language.PREFIX + "embed_tokens.weight"
    shard = load(checkpoint / "model.safetensors.index.json")["weight_map"][key]
    features = torch.zeros(LENGTH, language.DIM)
    mask = torch.tensor(ids) == 151655
    with safe_open(str(checkpoint / shard), framework="pt", device="cpu") as src:
        table = src.get_slice(key)
        for i, ident in enumerate(ids):
            if not mask[i]:
                features[i] = table[ident:ident+1][0].bfloat16().float()

    # Each spatial 8x14 block consumes only fourteen text positions, with
    # independent start/end markers and a new T/H/W grid at each view.
    coords = torch.arange(LENGTH)[:, None].expand(-1, 3).clone()
    cell = torch.arange(112)
    grid = torch.stack((torch.zeros_like(cell), cell // 14, cell % 14), -1)
    for index, group in enumerate(SLICES):
        coords[group] = group.start - 98 * index + grid
        coords[group.stop:] -= 98
    f = torch.arange(64)
    axis = torch.where(f < 60, f % 3, 0)
    freq = 1.0 / 5000000.0 ** (f.float() / 64)
    angle = (coords[:, axis].float() * freq).repeat(1, 2)
    return dataclasses.replace(base, inputs=features, image_mask=mask,
                               causal=torch.ones(LENGTH, LENGTH, dtype=torch.bool).triu(1),
                               cos=angle.cos(), sin=angle.sin())


def wide_position(table):
    """Bilinearly resample the 48×48 Qwen table at 16×28 patch centers."""
    import torch

    def axis(n):
        t = torch.linspace(0., 47., n)
        lo = t.long()
        return ((lo, 1 - (t - lo)), ((lo + 1).clamp_max(47), t - lo))

    grid = sum(table[r[:, None] * 48 + c[None, :]] * (wr[:, None] * wc[None, :])[..., None]
               for r, wr in axis(16) for c, wc in axis(28))
    order = torch.arange(448).reshape(8, 2, 14, 2).transpose(1, 2).reshape(-1)
    coords = torch.stack((order // 28, order % 28), dim=1)
    frequency = 10000.0 ** (-torch.arange(0, 32, 2).float() / 32)
    angle = (coords[..., None] * frequency).flatten(1).repeat(1, 2)
    return grid.reshape(448, 1024)[order], angle.cos(), angle.sin()


def visual_patches(rgb):
    x = rgb.float() / 255.0 * 2 - 1
    x = x.view(3, 8, 2, 16, 14, 2, 16, 3).permute(0, 1, 4, 2, 5, 7, 3, 6)
    return x.unsqueeze(-3).expand(-1, -1, -1, -1, -1, -1, 2, -1, -1).reshape(3, 448, 1536)


def signed_sine(sin):
    import torch

    a, b = sin.chunk(2, dim=-1)
    return torch.cat((-a, b), dim=-1)


def rotate(x, cos, sin):
    import torch

    a, b = x.chunk(2, dim=-1)
    return torch.addcmul(x * cos, torch.cat((b, a), dim=-1), sin)


def wide_features(tower, images, compact):
    """Compute attention within each camera and concatenate only after merging."""
    import torch.nn.functional as F
    import vision

    w = tower.weights

    def linear(x, name):
        return F.linear(x, w[name + ".weight"], w[name + ".bias"])

    def norm(x, name):
        return F.layer_norm(x, (x.shape[-1],), w[name + ".weight"], w[name + ".bias"], 1e-6)

    def merge(x, name, grouped):
        x = norm(x.reshape(3, 112, 4096) if grouped else x, name + ".norm")
        y = linear(x.reshape(3, 112, 4096), name + ".linear_fc1")
        return linear(F.gelu(y), name + ".linear_fc2")

    if compact:
        # Upload uint8 once, before normalization and temporal expansion.
        data = visual_patches(images.to(tower.device))
        cos = tower.cos.half()[:, None, None, :]
        sin = signed_sine(tower.sin).half()[:, None, None, :]
    else:
        data = visual_patches(images).to(tower.device)
    x = F.linear(data, w["patch_embed.proj.weight"].flatten(1),
                 w["patch_embed.proj.bias"]) + tower.position
    deep = []
    for i in range(24):
        prefix = f"blocks.{i}."
        qkv = linear(norm(x, prefix + "norm1"), prefix + "attn.qkv")
        qkv = qkv.reshape(3, 448, 3, 16, 64)
        if compact:
            # Rotate both projections in the native patch-major order, with
            # no FP32 copy of the triple-sized tensor and no work on V.
            qk = rotate(qkv[:, :, :2], cos, sin)
            q, k = qk.permute(2, 0, 3, 1, 4).unbind(0)
            v = qkv[:, :, 2].transpose(1, 2)
        else:
            q, k, v = qkv.permute(2, 0, 3, 1, 4).unbind(0)
            q, k = vision._rotate(q, tower), vision._rotate(k, tower)
        value = F.scaled_dot_product_attention(q, k, v).transpose(1, 2).reshape(3, 448, 1024)
        x = x + linear(value, prefix + "attn.proj")
        h = F.gelu(linear(norm(x, prefix + "norm2"), prefix + "mlp.linear_fc1"), approximate="tanh")
        x = x + linear(h, prefix + "mlp.linear_fc2")
        if i in vision.DEEPSTACK_LAYERS:
            deep.append(merge(x, f"deepstack_merger_list.{len(deep)}", True))
    return merge(x, "merger", False), tuple(deep)


def multimodal(model, images, deep, compact):
    import language
    import torch.nn.functional as F

    # Insert all three image grids into the same language sequence.
    # Keep the original language graph's five registered buffer identifiers.
    h = model.inputs.expand(1, -1, -1).clone()
    for j, section in enumerate(SLICES):
        h[:, section] = images[j:j+1]
    if compact:
        signed = signed_sine(model.sin)
    for i in range(language.DEPTH):
        def weight(name):
            return model.weights[f"layers.{i}.{name}.weight"]

        def project(x, name):
            w = weight("self_attn." + name + "_proj")
            return F.linear(x, w).reshape(1, LENGTH, -1, 128)

        x = language._rms(h, weight("input_layernorm"))
        q = language._rms(project(x, "q"), weight("self_attn.q_norm")).transpose(1, 2)
        k = language._rms(project(x, "k"), weight("self_attn.k_norm")).transpose(1, 2)
        v = project(x, "v").transpose(1, 2)
        if compact:
            q = rotate(q, model.cos, signed)
            k = rotate(k, model.cos, signed)
        else:
            q, k = language._rotate(q, model), language._rotate(k, model)
        k = k.repeat_interleave(2, dim=1)
        v = v.repeat_interleave(2, dim=1)
        # The three grids and text form one causal sequence. A materialized
        # mask would prevent use of the fused causal attention kernel.
        attn = F.scaled_dot_product_attention(q, k, v, is_causal=True)
        context = attn.transpose(1, 2).reshape(1, LENGTH, 2048)
        h = h + F.linear(context, weight("self_attn.o_proj"))
        x = language._rms(h, weight("post_attention_layernorm"))
        gated = F.silu(F.linear(x, weight("mlp.gate_proj"))) * F.linear(x, weight("mlp.up_proj"))
        h = h + F.linear(gated, weight("mlp.down_proj"))
        if i < len(deep):
            for j, section in enumerate(SLICES):
                h[:, section] += deep[i][j:j+1]
    return h, model.image_mask.expand(1, -1)


def export(checkpoint, lab, out, compact):
    import numpy as np
    import torch
    from tokenizers import Tokenizer
    import expert
    import jetson_export
    from export_language import TOKENIZER

    require(torch.__version__.split("+", 1)[0] == "2.5.1", "Use the pinned PyTorch 2.5.1 environment")
    torch.set_num_threads(3)
    path = lab / "gr00t-n17-mac/simulation/tokenizer/tokenizer.json"
    require(hashlib.sha256(path.read_bytes()).hexdigest() == TOKENIZER, "Wrong Qwen3-VL tokenizer")
    tokenizer = Tokenizer.from_file(str(path))
    default = prompt("right", tokenizer, 3)
    profile = statistics(checkpoint)
    for side in ("left", "right"):
        folder = out / side
        folder.mkdir(parents=True, exist_ok=True)
        stats = folder / "n17_stats.json"
        if stats.exists():
            require(load(stats) == profile, "Statistics mismatch")
        else:
            write(stats, profile)
        for name in ("stage_c.pt", "manifest.json"):
            require(not (folder / name).exists(), "Use a fresh output directory")
    lang = three_view_language(checkpoint, default["ids"])
    print("Language", lang.sha256, flush=True)
    tower, actions, expert_sha = tower_and_expert(checkpoint)
    print("Vision", tower.sha256, "expert", expert_sha, flush=True)
    noise = torch.from_numpy(np.random.default_rng(SEED).standard_normal((1, 40, 132), dtype=np.float32))

    class ThreeViews(torch.nn.Module):
        def __init__(self):
            super().__init__()
            values = [*tower.weights.values(), tower.position, tower.cos, tower.sin,
                      *lang.weights.values(), lang.inputs, lang.image_mask, lang.causal, lang.cos, lang.sin,
                      *actions.values(), noise]
            for i, v in enumerate(values):
                self.register_buffer(f"tensor_{i}", v)

        def forward(self, images, state):
            tokens, deep = wide_features(tower, images, compact)
            vl, mask = multimodal(lang, tokens, deep, compact)
            result, _ = expert.forward(actions, vl, mask, state, noise)
            return result[:, :, :26].contiguous()

    sample = torch.zeros(3, 256, 448, 3, dtype=torch.uint8), torch.zeros(1, 1, 132)
    with torch.no_grad():
        module = torch.jit.trace(ThreeViews().eval(), sample, check_trace=False)
        print("Traced three cameras", flush=True)
        keep_half = set()
        if compact:
            # Avoid materializing FP32 copies between FP16 kernels. Inputs
            # to all normalizations and the residual stream remain FP32.
            for index, name in enumerate(tower.weights):
                if name.endswith(".attn.qkv.weight"):
                    keep_half.add(f"tensor_{index}")
            for index, name in enumerate(lang.weights, start=len(tower.weights) + 3):
                if name.endswith((".v_proj.weight", ".gate_proj.weight", ".up_proj.weight")):
                    keep_half.add(f"tensor_{index}")
            require(len(keep_half) == 24 + 3 * 16, "Unexpected QKV or gate count")
        jetson_export.convert(module, trace_device="cpu", multiview=True, compact_weights=keep_half)
        require(tuple(module.tensor_495.shape) == (LENGTH, 2048) and
                torch.equal(module.tensor_496, lang.image_mask) and
                tuple(module.tensor_497.shape) == (LENGTH, LENGTH) and
                tuple(module.tensor_498.shape) == tuple(module.tensor_499.shape) == (LENGTH, 128),
                "C++ dynamic prompt buffer layout changed")
        for name, value in module.named_buffers():
            # FP16 projections were already checked by jetson_export.convert.
            if value.dtype == torch.float32:
                require(bool(torch.isfinite(value).all()), f"Invalid FP32 buffer {name}")
    info = dict(vision=tower.sha256, language=lang.sha256, expert=expert_sha,
                noise_seed=SEED, precision="fp16_linear_fp32_residual",
                attention="fp16_sdpa", activation="fp16_gelu",
                visual_inputs=VIEWS, architecture="GR00T N1.7 G1 + BrainCo Revo2 Stage C", image_slots=3)
    if compact:
        info.update(vision_rotary="fp16", activation="fp16_gelu_swiglu")
    graph = out / "right/stage_c.pt"
    module.save(str(graph))
    os.link(graph, out / "left/stage_c.pt")
    for side in ("right", "left"):
        task = prompt(side, tokenizer, 1)
        manifest = dict(side=side, prompt=task["text"], model=info, profile="g1.brainco.stage_c.v1",
                        torch=str(torch.__version__), device="cuda", backend="libtorch",
                        compute="fp16_linear_fp32_residual", num_images=3, checkpoint=checkpoint.name,
                        image_width=448, image_height=256)
        if side == "left":
            body = json.dumps(task, separators=(",", ":")).encode()
            manifest["default_instruction_b64"] = base64.b64encode(body).decode()
        write(out / side / "manifest.json", manifest)
    print("Exported", graph, graph.stat().st_size, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--lab-root", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--compact", action="store_true",
                        help="Use FP16 visual rotary and language feedforward intermediates")
    args = parser.parse_args()
    os.umask(0o077)
    sys.dont_write_bytecode = True
    require(not args.out.resolve().is_relative_to(ROOT.parent), "Keep artifacts outside the repository")
    sys.path.insert(0, str(args.lab_root.resolve() / "gr00t-n17-mac/g1-revo2/photo_lab/n17"))
    export(args.checkpoint.resolve(), args.lab_root.resolve(), args.out.resolve(), args.compact)
