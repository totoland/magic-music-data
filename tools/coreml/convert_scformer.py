"""Convert the drums of SC-Former Small to a Core ML model for MIXZA.

Model: "SC Former Small", MUSDB18-only variant, by ZFTurbo, weights under the MIT License:
https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/tag/v1.0.24
(The other variant was also trained on MoisesDB, which is non-commercial: don't use it.)

MVSep Mega 53 (convert_mega53.py) makes the other stems. It loses the drums in dense rock mixes, so
they come from this model.

    mkdir -p ~/.cache/scformer && cd ~/.cache/scformer                 # once, 40 MB
    R=https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v1.0.24
    curl -fLo scformer.ckpt $R/scformer_fp16_musdb_only_sdr_9.0584.ckpt
    curl -fLo scformer.yaml $R/scformer_fp16_musdb_only_sdr_9.0584.yaml

    ~/.venvs/coreml/bin/python tools/coreml/convert_scformer.py        # → Models/SCFormerDrums.mlpackage
    xcodegen generate

Core ML model I/O (one 5 s segment, the same samples as Mega 53, batch 1, 44.1 kHz stereo):
    in  spec  [1, T, 8192]      STFT as (frequency bin, channel, re/im), 2048 bins (no Nyquist)
    out mask  [1, 1, T, 8192]   complex mask, same layout

The STFT is not torch's centred one: see "zero-padded" framing in NeonCueKit `RoFormerSpectrogram`.
Module names below follow the published code, so its weights load by name. The FFTs along time are
written as matrix products, which Core ML supports.
"""

import argparse
import math
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
import yaml
from torch import nn

from convert_mega53 import SAMPLE_RATE, SEGMENT, ConfigLoader, register_fp16_storage, snr_db

STEM = "drums"


class RMSNorm(nn.Module):
    def __init__(self, dim):
        super().__init__()
        self.gamma = nn.Parameter(torch.ones(dim))

    def forward(self, x):
        return x / torch.sqrt((x * x).mean(-1, keepdim=True) + 1e-8) * self.gamma


class Attention(nn.Module):
    def __init__(self, dim, heads, dim_head, batch, length):
        super().__init__()
        self.heads, self.dim_head, self.batch, self.length = heads, dim_head, batch, length
        self.norm = RMSNorm(dim)
        self.to_qkv = nn.Linear(dim, heads * dim_head * 3, bias=False)
        self.to_gates = nn.Linear(dim, heads)
        self.to_out = nn.Sequential(nn.Linear(heads * dim_head, dim, bias=False))
        freqs = 1 / 10000 ** (torch.arange(0, dim_head, 2).float() / dim_head)
        angles = torch.arange(length).float()[:, None] * freqs
        self.register_buffer("cos", torch.cat([angles.cos()] * 2, -1)[None, None], persistent=False)
        self.register_buffer("sin", torch.cat([angles.sin()] * 2, -1)[None, None], persistent=False)

    def reorder(self):
        """Put the rotary pairs' even features first (q·k is unchanged); see convert_mega53.py."""
        size, d = self.heads * self.dim_head, self.dim_head
        pairs = torch.cat([torch.arange(0, d, 2), torch.arange(1, d, 2)])
        order = torch.cat([h * d + pairs for h in range(self.heads)])
        self.to_qkv.weight.data = self.to_qkv.weight.data[torch.cat([order, size + order, torch.arange(2 * size, 3 * size)])]

    def split(self, x):
        return x.reshape(self.batch, self.length, self.heads, self.dim_head).transpose(1, 2)

    def rotate(self, x):
        a, b = x[..., :self.dim_head // 2], x[..., self.dim_head // 2:]
        return x * self.cos + torch.cat([-b, a], -1) * self.sin

    def forward(self, x):
        x = self.norm(x)
        size = self.heads * self.dim_head
        qkv = self.to_qkv(x)
        q, k = self.rotate(self.split(qkv[..., :size])), self.rotate(self.split(qkv[..., size:2 * size]))
        v = self.split(qkv[..., 2 * size:])
        out = torch.matmul(torch.softmax(torch.matmul(q * self.dim_head ** -0.5, k.transpose(-1, -2)), -1), v)
        out = out.transpose(1, 2) * torch.sigmoid(self.to_gates(x))[..., None]
        return self.to_out(out.reshape(self.batch, self.length, size))


class FeedForward(nn.Module):
    def __init__(self, dim, mult):
        super().__init__()
        self.net = nn.Sequential(RMSNorm(dim), nn.Linear(dim, dim * mult), nn.GELU(), nn.Identity(), nn.Linear(dim * mult, dim))

    def forward(self, x):
        return self.net(x)


class Transformer(nn.Module):
    def __init__(self, dim, heads, dim_head, mult, batch, length):
        super().__init__()
        self.layers = nn.ModuleList([nn.ModuleList([Attention(dim, heads, dim_head, batch, length), FeedForward(dim, mult)])])
        self.norm = RMSNorm(dim)

    def forward(self, x):
        for attention, feed in self.layers:
            x = attention(x) + x
            x = feed(x) + x
        return self.norm(x)


class DualPath(nn.Module):
    def __init__(self, dim, heads, dim_head, mult, bins, frames):
        super().__init__()
        self.shape = (dim, bins, frames)
        self.norm_layers = nn.ModuleList([nn.GroupNorm(1, dim) for _ in range(2)])
        self.freq_layer = Transformer(dim, heads, dim_head, mult, frames, bins)
        self.time_layer = Transformer(dim, heads, dim_head, mult, bins, frames)

    def forward(self, x):
        dim, bins, frames = self.shape
        y = self.norm_layers[0](x).permute(0, 3, 2, 1).reshape(frames, bins, dim)
        x = x + self.freq_layer(y).reshape(1, frames, bins, dim).permute(0, 3, 2, 1)
        y = self.norm_layers[1](x).permute(0, 2, 3, 1).reshape(bins, frames, dim)
        return x + self.time_layer(y).reshape(1, bins, frames, dim).permute(0, 3, 1, 2)


class TimeFFT(nn.Module):
    """rfft along time (real and imaginary parts stacked as channels) or its inverse, orthonormal."""

    def __init__(self, channels, frames, inverse):
        super().__init__()
        self.channels, self.inverse = channels, inverse       # fixed sizes: coremltools trips on x.shape
        angle = 2 * math.pi * torch.outer(torch.arange(frames).double(), torch.arange(frames // 2 + 1).double()) / frames
        re, im = angle.cos() / math.sqrt(frames), -angle.sin() / math.sqrt(frames)
        if inverse:                     # every bin but DC and Nyquist stands for two
            weight = torch.full((frames // 2 + 1,), 2.0, dtype=torch.float64)
            weight[0] = weight[-1] = 1
            re, im = (re * weight).T, (im * weight).T
        self.register_buffer("re", re.float().contiguous(), persistent=False)
        self.register_buffer("im", im.float().contiguous(), persistent=False)

    def forward(self, x):
        if not self.inverse:
            return torch.cat([torch.matmul(x, self.re), torch.matmul(x, self.im)], 1)
        return torch.matmul(x[:, :self.channels], self.re) + torch.matmul(x[:, self.channels:], self.im)


class ConvNeXt(nn.Module):
    def __init__(self, channels, expansion, kernel):
        super().__init__()
        self.dwconv = nn.Conv1d(channels, channels, kernel, padding=kernel // 2, groups=channels)
        self.norm = nn.LayerNorm(channels, eps=1e-6)
        self.pwconv1 = nn.Linear(channels, channels * expansion)
        self.pwconv2 = nn.Linear(channels * expansion, channels)
        self.gamma = nn.Parameter(torch.ones(channels))

    def forward(self, x):
        y = self.norm(self.dwconv(x).transpose(1, 2))
        return x + (self.gamma * self.pwconv2(F.gelu(self.pwconv1(y)))).transpose(1, 2)


class ConvStack(nn.Module):
    def __init__(self, channels, depth, expansion, kernel):
        super().__init__()
        self.layers = nn.ModuleList([ConvNeXt(channels, expansion, kernel) for _ in range(depth)])

    def forward(self, x):
        for layer in self.layers:
            x = layer(x)
        return x


class Down(nn.Module):
    """Splits `bins` into bands and shrinks each by its stride. `lengths`: band sizes after that."""

    def __init__(self, cin, cout, bins, c):
        super().__init__()
        rates = [sum(c["band_SR"][:i + 1]) for i in range(len(c["band_SR"]) - 1)]
        edges = [0] + [math.ceil(bins * rate) for rate in rates] + [bins]
        self.bands, self.pads, self.lengths = list(zip(edges[:-1], edges[1:])), [], []
        for (start, end), stride, kernel in zip(self.bands, c["band_stride"], c["band_kernel"]):
            total = kernel - 1 if stride == 1 else -(end - start) % stride
            self.pads.append((0, 0, total // 2, total - total // 2))
            self.lengths.append((end - start + total - kernel) // stride + 1)
        self.convs = nn.ModuleList(nn.Conv2d(cin, cout, (k, 1), (s, 1)) for k, s in zip(c["band_kernel"], c["band_stride"]))

    def forward(self, x):
        return [conv(F.pad(x[:, :, a:b], pad)) for conv, (a, b), pad in zip(self.convs, self.bands, self.pads)]


class Encoder(nn.Module):
    def __init__(self, cin, cout, bins, frames, c):
        super().__init__()
        self.frames, self.channels = frames, cout
        self.SDlayer = Down(cin, cout, bins, c)
        self.conv_modules = nn.ModuleList(ConvStack(cout, d, c["conv_expansion"], c["conv_kernel"]) for d in c["conv_depths"])
        self.globalconv = nn.Conv2d(cout, cout, 3, 1, 1)

    def forward(self, x):
        bands = []
        for conv, band, bins in zip(self.conv_modules, self.SDlayer(x), self.SDlayer.lengths):
            y = conv(band.permute(0, 2, 1, 3).reshape(bins, self.channels, self.frames))
            bands.append(F.gelu(y.reshape(1, bins, self.channels, self.frames).permute(0, 2, 1, 3)))
        skip = torch.cat(bands, 2)
        return self.globalconv(skip), skip


class Fusion(nn.Module):
    def __init__(self, channels):
        super().__init__()
        self.conv = nn.Conv2d(channels, channels * 2, 3, 1, 1)

    def forward(self, x):
        return F.glu(self.conv(x), 1)


class Up(nn.Module):
    def __init__(self, cin, cout, down, frames, c):
        super().__init__()
        self.cout, self.frames, self.strides = cout, frames, c["band_stride"]
        self.lengths, self.original = down.lengths, [b - a for a, b in down.bands]
        self.pads = [(0, 0, (k - 1) // 2, k - 1 - (k - 1) // 2) for k in c["band_kernel"]]
        self.up_convs = nn.ModuleList(nn.Conv2d(cin, cout * s, (k, 1)) for k, s in zip(c["band_kernel"], c["band_stride"]))

    def forward(self, x):
        out, start = [], 0
        for conv, stride, pad, bins, original in zip(self.up_convs, self.strides, self.pads, self.lengths, self.original):
            y = conv(F.pad(x[:, :, start:start + bins], pad))
            start += bins
            # batch 1: (cout, stride, bins, frames) → (cout, bins · stride, frames)
            y = y.reshape(self.cout, stride, bins, self.frames).transpose(1, 2).reshape(1, self.cout, bins * stride, self.frames)
            trim = (bins * stride - original) // 2
            out.append(y[:, :, trim:trim + original])
        return torch.cat(out, 2)


class SeparationNet(nn.Module):
    def __init__(self, channels, bins, frames, c):
        super().__init__()
        sizes = [(channels, frames) if i % 2 == 0 else (channels * 2, frames // 2 + 1) for i in range(c["num_dplayer"])]
        self.dp_modules = nn.ModuleList(DualPath(d, c["heads"], c["dim_head"], c["ff_mult"], bins, t) for d, t in sizes)
        self.feature_conversion = nn.ModuleList(TimeFFT(channels, frames, i % 2 == 1) for i in range(c["num_dplayer"]))

    def forward(self, x):
        for path, fft in zip(self.dp_modules, self.feature_conversion):
            x = fft(path(x))
        return x


class DrumMask(nn.Module):
    """spec [1, frames, bins · 4] → mask [1, 1, frames, bins · 4]"""

    def __init__(self, c):
        super().__init__()
        dims, self.bins = c["dims"], c["nfft"] // 2
        frames = math.ceil(SEGMENT / c["hop_size"]) + c["nfft"] // c["hop_size"] - 1
        self.frames = frames + frames % 2
        self.first_conv = nn.Conv2d(4, dims[0], 1, bias=False)
        self.encoder, bins = nn.ModuleList(), self.bins
        for cin, cout in zip(dims[:-1], dims[1:]):
            self.encoder.append(Encoder(cin, cout, bins, self.frames, c))
            bins = sum(self.encoder[-1].SDlayer.lengths)
        self.separation_net = SeparationNet(dims[-1], bins, self.frames, c)
        levels = reversed(range(len(dims) - 1))
        self.decoders = nn.ModuleDict({STEM: nn.ModuleList(
            nn.Sequential(Fusion(dims[i + 1]), Up(dims[i + 1], dims[i] if i else 8, self.encoder[i].SDlayer, self.frames, c))
            for i in levels)})

    def forward(self, spec):
        x = self.first_conv(spec.reshape(1, self.frames, self.bins, 4).permute(0, 3, 2, 1))
        skips = []
        for encoder in self.encoder:
            x, skip = encoder(x)
            skips.append(skip)
        x = self.separation_net(x)
        for decoder, skip in zip(self.decoders[STEM], reversed(skips)):
            x = decoder(x + skip)
        return F.glu(x, 1).permute(0, 3, 2, 1).reshape(1, 1, self.frames, self.bins * 4)


def load_network(folder):
    config = yaml.load((folder / "scformer.yaml").read_text(), ConfigLoader)["model"]
    weights = torch.load(folder / "scformer.ckpt", map_location="cpu", weights_only=True)
    for key in ("state", "state_dict"):
        weights = weights.get(key, weights)
    network = DrumMask(config)
    network.load_state_dict({k: v.float() for k, v in weights.items()
                             if not k.startswith("decoders.") or k.startswith(f"decoders.{STEM}.")}, strict=True)
    for module in network.modules():
        if isinstance(module, Attention):
            module.reorder()
    return network.eval(), config


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--weights", default="~/.cache/scformer", help="folder with scformer.ckpt and scformer.yaml")
    p.add_argument("--out", default="Models", help="output folder (default Models/, which the app bundles)")
    args = p.parse_args()

    import coremltools as ct

    network, config = load_network(Path(args.weights).expanduser())
    torch.manual_seed(0)
    spec = torch.randn(1, network.frames, network.bins * 4) * 2      # pink-ish noise, every band in use
    spec = spec / torch.linspace(1, 20, network.bins).repeat_interleave(4)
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
        compute_precision=ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
        compute_units=ct.ComputeUnit.CPU_AND_GPU,
        pass_pipeline=passes,
    )
    model.author = "ZFTurbo"
    model.license = "MIT License, Copyright (c) 2024 Roman Solovyev (ZFTurbo)"
    model.short_description = "SC Former Small (MUSDB18), drums only. STFT/iSTFT outside the model."
    model.user_defined_metadata.update({
        "sources": STEM, "samplerate": str(SAMPLE_RATE), "segment_samples": str(SEGMENT), "frames": str(network.frames),
        "nfft": str(config["nfft"]), "hop": str(config["hop_size"]), "framing": "zero-padded",
    })
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    package = out / "SCFormerDrums.mlpackage"
    model.save(str(package))
    print(f"saved {package}")
    print(f"Core ML vs PyTorch, {STEM} mask: {snr_db(expected, model.predict({'spec': spec.numpy()})['mask']):.1f} dB (expect > 80)")


if __name__ == "__main__":
    main()
