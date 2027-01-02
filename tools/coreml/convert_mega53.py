"""Convert four stems of MVSep Mega 53 (a band-split RoFormer) to a Core ML model for MIXZA.

Model: "MVSep Mega 53 Stems" by ZFTurbo, weights under the MIT License:
https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/tag/v1.0.21
(see docs/adr/0004-stem-model.md for the license notes and how it was chosen).

Only the neural network goes into Core ML. The STFT / iSTFT, chunking and blending run in Swift
(NeonCueKit `RoFormerSeparator`, Accelerate): complex numbers and torch.stft don't convert cleanly.

    mkdir -p ~/.cache/mega53 && cd ~/.cache/mega53                     # once, 1.4 GB
    R=https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v1.0.21
    curl -fLo mega.ckpt $R/mvsep_mega_model_bs_roformer_53_stems_v1.ckpt
    curl -fLo mega.yaml $R/mvsep_mega_model_bs_roformer_53_stems.yaml

    python3.11 -m venv ~/.venvs/coreml && ~/.venvs/coreml/bin/pip install torch coremltools pyyaml
    ~/.venvs/coreml/bin/python tools/coreml/convert_mega53.py          # → Models/Mega53Stems.mlpackage
    xcodegen generate                                                  # bundles it into the app

Core ML model I/O (one 5 s segment, batch 1, 44.1 kHz stereo):
    in  spec  [1, T, 4100]      STFT as (frequency bin, channel, re/im), 1025 bins
    out mask  [1, S, T, 4100]   complex mask per source, same layout
    source(t) = istft(mask × spec), with the DC bin set to zero. The app makes OTHER = mix − Σ sources.

The network below is a plain rewrite of the published one (lucidrains' BS-RoFormer as used in
Music-Source-Separation-Training) using only operations Core ML supports. It matched the original
code to 104–130 dB per stem. Sources, sample rate, segment length and STFT parameters are stored in
the model's user-defined metadata, which the Swift side reads. Models/ is gitignored (170 MB).
"""

import argparse
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
import yaml
from torch import nn

NFFT, HOP, SAMPLE_RATE = 2048, 512, 44100
FRAMES = 432                       # 5 s. Longer segments need more memory (time attention is FRAMES²).
SEGMENT = (FRAMES - 1) * HOP
# Name in the model → stem name in the app. OTHER is the remainder, so it isn't listed. Drums come
# from SC-Former (convert_scformer.py): this model loses them in dense rock mixes (4 of 7 test songs).
STEMS = {"vocal": "vocals", "bass": "bass", "guitar": "guitar", "piano": "piano"}
DIM, HEADS, DIM_HEAD = 256, 8, 64
ATTENTION_SLICES = 4               # bands per slice: 0.95 GB peak instead of 1.17 GB, same speed


class ConfigLoader(yaml.SafeLoader):
    pass


ConfigLoader.add_constructor("tag:yaml.org,2002:python/tuple", lambda l, n: tuple(l.construct_sequence(n)))


def linear(weight, bias=None):
    layer = nn.Linear(weight.shape[1], weight.shape[0], bias=bias is not None)
    layer.weight.data = weight.contiguous().clone()
    if bias is not None:
        layer.bias.data = bias.clone()
    return layer


class RMSNorm(nn.Module):
    def __init__(self, gamma):
        super().__init__()
        self.scale = nn.Parameter(gamma * gamma.numel() ** 0.5)

    def forward(self, x):
        return x / torch.sqrt((x * x).sum(-1, keepdim=True) + 1e-20) * self.scale


class Block(nn.Module):
    """One attention + feed-forward layer over (batch, length, DIM)."""

    def __init__(self, w, prefix, batch, length, slices):
        super().__init__()
        g = lambda key: w[prefix + key]
        self.batch, self.length, self.slices = batch, length, slices
        self.norm_attention, self.norm_feed = RMSNorm(g("0.norm.gamma")), RMSNorm(g("1.net.0.gamma"))
        # Rotary embedding turns (even, odd) feature pairs. Reordering q and k the same way (evens
        # first) keeps q·k and avoids a rank-5 reshape.
        pairs = torch.cat([torch.arange(0, DIM_HEAD, 2), torch.arange(1, DIM_HEAD, 2)])
        order = torch.cat([h * DIM_HEAD + pairs for h in range(HEADS)])
        q, k, v = g("0.to_qkv.weight").split(HEADS * DIM_HEAD)
        self.q, self.k, self.v = linear(q[order]), linear(k[order]), linear(v)
        self.gate = linear(g("0.to_gates.weight"), g("0.to_gates.bias"))
        self.out = linear(g("0.to_out.0.weight"))
        self.feed_in = linear(g("1.net.1.weight"), g("1.net.1.bias"))
        self.feed_out = linear(g("1.net.4.weight"), g("1.net.4.bias"))
        angles = torch.arange(length).float()[:, None] * g("0.rotary_embed.freqs")
        self.register_buffer("cos", torch.cat([angles.cos()] * 2, -1)[None, None])
        self.register_buffer("sin", torch.cat([angles.sin()] * 2, -1)[None, None])

    def heads(self, x):
        return x.reshape(self.batch, self.length, HEADS, DIM_HEAD).transpose(1, 2)

    def rotate(self, x):
        a, b = x[..., :DIM_HEAD // 2], x[..., DIM_HEAD // 2:]
        return x * self.cos + torch.cat([-b, a], -1) * self.sin

    @staticmethod
    def attend(q, k, v):
        return torch.matmul(torch.softmax(torch.matmul(q * DIM_HEAD ** -0.5, k.transpose(-1, -2)), -1), v)

    def forward(self, x):
        h = self.norm_attention(x)
        q, k, v = self.rotate(self.heads(self.q(h))), self.rotate(self.heads(self.k(h))), self.heads(self.v(h))
        size = -(-self.batch // self.slices)
        parts = [self.attend(q[i:min(i + size, self.batch)], k[i:min(i + size, self.batch)], v[i:min(i + size, self.batch)])
                 for i in range(0, self.batch, size)]
        attended = (parts[0] if len(parts) == 1 else torch.cat(parts, 0)).transpose(1, 2)
        attended = attended * torch.sigmoid(self.gate(h))[..., None]
        x = x + self.out(attended.reshape(self.batch, self.length, HEADS * DIM_HEAD))
        return x + self.feed_out(F.gelu(self.feed_in(self.norm_feed(x))))


class MaskNetwork(nn.Module):
    """spec [1, FRAMES, 4100] → masks [1, stems, FRAMES, 4100]"""

    def __init__(self, weights, config):
        super().__init__()
        model, instruments = config["model"], config["training"]["instruments"]
        w = {k: v.float() for k, v in weights.items()
             if not k.startswith("mask_estimators.") or instruments[int(k.split(".")[1])] in STEMS}
        self.bands = [4 * f for f in model["freqs_per_bands"]]     # stereo × re/im
        count = len(self.bands)
        band = lambda j, key: w[f"band_split.to_features.{j}.{key}"]
        self.band_norm = nn.ModuleList(RMSNorm(band(j, "0.gamma")) for j in range(count))
        self.band_in = nn.ModuleList(linear(band(j, "1.weight"), band(j, "1.bias")) for j in range(count))
        depth = range(model["depth"])
        self.time = nn.ModuleList(Block(w, f"layers.{i}.0.layers.0.", count, FRAMES, ATTENTION_SLICES) for i in depth)
        self.freq = nn.ModuleList(Block(w, f"layers.{i}.1.layers.0.", FRAMES, count, 1) for i in depth)
        self.final_norm = RMSNorm(w["final_norm.gamma"])

        def layer(stem, j, index):
            p = f"mask_estimators.{instruments.index(stem)}.to_freqs.{j}.0.{index}."
            return linear(w[p + "weight"], w[p + "bias"])
        self.mask_in = nn.ModuleList(nn.ModuleList(layer(s, j, 0) for j in range(count)) for s in STEMS)
        self.mask_out = nn.ModuleList(nn.ModuleList(layer(s, j, 2) for j in range(count)) for s in STEMS)

    def forward(self, spec):
        start, features = 0, []
        for norm, project, width in zip(self.band_norm, self.band_in, self.bands):
            features.append(project(norm(spec[:, :, start:start + width])))
            start += width
        x = torch.stack(features, 1).reshape(len(self.bands), FRAMES, DIM)
        for time, freq in zip(self.time, self.freq):
            x = freq(time(x).transpose(0, 1)).transpose(0, 1)
        x = self.final_norm(x)
        masks = []
        for first, second in zip(self.mask_in, self.mask_out):
            parts = []
            for j, width in enumerate(self.bands):
                y = second[j](torch.tanh(first[j](x[j])))
                parts.append(y[:, :width] * torch.sigmoid(y[:, width:]))
            masks.append(torch.cat(parts, -1))
        return torch.stack(masks)[None]


def load_network(folder):
    config = yaml.load((folder / "mega.yaml").read_text(), ConfigLoader)
    weights = torch.load(folder / "mega.ckpt", map_location="cpu", weights_only=True, mmap=True)
    for key in ("state", "state_dict", "model_state_dict"):
        weights = weights.get(key, weights)
    return MaskNetwork(weights, config).eval()


def register_fp16_storage():
    """The weights were published as fp16. Store them that way (half the size) and widen them to
    fp32 on load: same numbers. Values fp16 can't hold exactly (rotary tables) stay fp32."""
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.mil.passes.graph_pass import AbstractGraphPass
    from coremltools.converters.mil.mil.passes.pass_registry import register_pass

    @register_pass(namespace="mixza")
    class store_weights_as_fp16(AbstractGraphPass):
        def apply(self, prog):
            for function in prog.functions.values():
                for op in list(function.operations):
                    value = op.outputs[0].val if op.op_type == "const" else None
                    if not isinstance(value, np.ndarray) or value.dtype != np.float32 or value.size < 2000:
                        continue
                    half = value.astype(np.float16)
                    if not np.array_equal(half.astype(np.float32), value):
                        continue
                    with function:
                        wide = mb.constexpr_cast(source_val=half, output_dtype="fp32", before_op=op, name=op.name + "_fp16")
                    function.replace_uses_of_var_after_op(anchor_op=op, old_var=op.outputs[0], new_var=wide, force_replace=True)
                    function.remove_ops([op])


def snr_db(ref, est):
    ref, est = np.asarray(ref, np.float64), np.asarray(est, np.float64)
    return 10 * np.log10(np.sum(ref ** 2) / max(np.sum((ref - est) ** 2), 1e-20))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--weights", default="~/.cache/mega53", help="folder with mega.ckpt and mega.yaml")
    p.add_argument("--out", default="Models", help="output folder (default Models/, which the app bundles)")
    args = p.parse_args()

    import coremltools as ct

    network = load_network(Path(args.weights).expanduser())
    # Test signal: a few harmonics plus noise, so every band has something in it.
    torch.manual_seed(0)
    t = torch.arange(SEGMENT) / SAMPLE_RATE
    tone = sum(torch.sin(2 * torch.pi * 110 * k * t) / k for k in range(1, 30))
    mix = torch.stack([tone, tone.roll(300)]) * 0.1 + torch.randn(2, SEGMENT) * 0.02
    spec = torch.stft(mix, NFFT, HOP, window=torch.hann_window(NFFT), return_complex=True)
    spec = torch.view_as_real(spec).permute(2, 1, 0, 3).reshape(1, FRAMES, -1).contiguous()

    with torch.no_grad():
        expected = network(spec).numpy()
        traced = torch.jit.trace(network, spec, check_trace=False)

    register_fp16_storage()
    passes = ct.PassPipeline.DEFAULT
    passes.append_pass("mixza::store_weights_as_fp16")
    model = ct.convert(
        traced,
        inputs=[ct.TensorType(name="spec", shape=tuple(spec.shape), dtype=np.float32)],
        outputs=[ct.TensorType(name="mask", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT32,     # fp16 arithmetic broke the drums on the CPU
        minimum_deployment_target=ct.target.iOS17,
        compute_units=ct.ComputeUnit.CPU_AND_GPU,
        pass_pipeline=passes,
    )
    model.author = "ZFTurbo (MVSep)"
    model.license = "MIT License, Copyright (c) 2024 Roman Solovyev (ZFTurbo)"
    model.short_description = "MVSep Mega 53 Stems, reduced to four stems. STFT/iSTFT outside the model."
    model.user_defined_metadata.update({
        "sources": ",".join(STEMS.values()), "samplerate": str(SAMPLE_RATE), "segment_samples": str(SEGMENT),
        "frames": str(FRAMES), "nfft": str(NFFT), "hop": str(HOP), "framing": "centered",
    })

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    package = out / "Mega53Stems.mlpackage"
    model.save(str(package))
    print(f"saved {package}")

    predicted = model.predict({"spec": spec.numpy()})["mask"]
    for i, stem in enumerate(STEMS.values()):
        print(f"Core ML vs PyTorch, {stem} mask: {snr_db(expected[0, i], predicted[0, i]):.1f} dB (expect > 80)")


if __name__ == "__main__":
    main()
