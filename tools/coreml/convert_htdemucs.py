"""Convert Demucs HTDemucs (default htdemucs_6s) to a Core ML model for NEON//CUE.

Only the neural network goes into Core ML. The STFT / iSTFT, chunking and overlap-add run in
Swift (NeonCueKit `StemSeparator`, Accelerate). Complex numbers and torch.stft don't convert
cleanly, and the same split is what demucs.onnx does.

    ~/.venvs/demucs/bin/python -m pip install coremltools    # once, into the Demucs venv
    ~/.venvs/demucs/bin/python tools/coreml/convert_htdemucs.py      # → Models/HTDemucs6s.mlpackage
    xcodegen generate                                                 # bundles it into the app

Core ML model I/O (one 7.8 s segment, batch 1, 44.1 kHz stereo):
    in  mix       [1, 2, L]            time-domain segment, L = int(segment * 44100)
    in  spec      [1, 4, 2048, T]      STFT of `mix` as channels [L.re, L.im, R.re, R.im], T = ceil(L / 1024)
    out spec_out  [1, S, 4, 2048, T]   per-source spectrogram, same channel layout
    out wave_out  [1, S, 2, L]         per-source time-branch output
    source(t) = wave_out + istft(spec_out)

Sources, sample rate, segment length and STFT parameters are stored in the model's
user-defined metadata, which the Swift side reads. Models/ is gitignored (146 MB).
"""

import argparse
import math
import sys
from pathlib import Path

import numpy as np
import torch
from torch import nn


class HTDemucsCore(nn.Module):
    """HTDemucs.forward between the STFT and the iSTFT (inference, fixed training-length input)."""

    def __init__(self, model):
        super().__init__()
        self.m = model

    def forward(self, mix, mag):
        m = self.m
        x = mag
        B, C, Fq, T = x.shape
        mean = x.mean(dim=(1, 2, 3), keepdim=True)
        std = x.std(dim=(1, 2, 3), keepdim=True)
        x = (x - mean) / (1e-5 + std)

        xt = mix
        meant = xt.mean(dim=(1, 2), keepdim=True)
        stdt = xt.std(dim=(1, 2), keepdim=True)
        xt = (xt - meant) / (1e-5 + stdt)

        saved, saved_t, lengths, lengths_t = [], [], [], []
        for idx, encode in enumerate(m.encoder):
            lengths.append(x.shape[-1])
            inject = None
            if idx < len(m.tencoder):
                lengths_t.append(xt.shape[-1])
                tenc = m.tencoder[idx]
                xt = tenc(xt)
                if not tenc.empty:
                    saved_t.append(xt)
                else:
                    inject = xt
            x = encode(x, inject)
            if idx == 0 and m.freq_emb is not None:
                frs = torch.arange(x.shape[-2], device=x.device)
                emb = m.freq_emb(frs).t()[None, :, :, None].expand_as(x)
                x = x + m.freq_emb_scale * emb
            saved.append(x)

        if m.crosstransformer:
            if m.bottom_channels:
                b, c, f, t = x.shape
                x = x.reshape(b, c, f * t)
                x = m.channel_upsampler(x)
                x = x.reshape(b, -1, f, t)
                xt = m.channel_upsampler_t(xt)
            x, xt = m.crosstransformer(x, xt)
            if m.bottom_channels:
                b, c, f, t = x.shape
                x = x.reshape(b, c, f * t)
                x = m.channel_downsampler(x)
                x = x.reshape(b, -1, f, t)
                xt = m.channel_downsampler_t(xt)

        for idx, decode in enumerate(m.decoder):
            skip = saved.pop(-1)
            x, pre = decode(x, skip, lengths.pop(-1))
            offset = m.depth - len(m.tdecoder)
            if idx >= offset:
                tdec = m.tdecoder[idx - offset]
                length_t = lengths_t.pop(-1)
                if tdec.empty:
                    pre = pre[:, :, 0]
                    xt, _ = tdec(pre, None, length_t)
                else:
                    skip = saved_t.pop(-1)
                    xt, _ = tdec(xt, skip, length_t)

        S = len(m.sources)
        x = x.view(B, S, -1, Fq, T)
        x = x * std[:, None] + mean[:, None]
        xt = xt.view(B, S, -1, mix.shape[-1])
        xt = xt * stdt[:, None] + meant[:, None]
        return x, xt


def patch_coremltools_scalar_cast():
    """coremltools 9 + NumPy 2: aten::Int on a traced shape value holds a (1,) array, and
    int(np.array([n])) raises in NumPy 2. Unwrap single-element constants before casting."""
    from coremltools.converters.mil.frontend.torch import ops
    from coremltools.converters.mil import Builder as mb

    original = ops._cast

    def _cast(context, node, dtype, dtype_name):
        x = ops._get_inputs(context, node, expected=1)[0]
        if x.can_be_folded_to_const() and isinstance(x.val, np.ndarray) and x.val.size == 1:
            context.add(mb.const(val=dtype(x.val.reshape(-1)[0]), name=node.name), node.name)
            return
        original(context, node, dtype, dtype_name)

    ops._cast = _cast


def snr_db(ref, est):
    ref, est = np.asarray(ref, np.float64), np.asarray(est, np.float64)
    return 10 * np.log10(np.sum(ref ** 2) / max(np.sum((ref - est) ** 2), 1e-20))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--model", default="htdemucs_6s")
    p.add_argument("--out", default="Models", help="output folder (default Models/, which the app bundles)")
    p.add_argument("--precision", choices=["fp32", "fp16"], default="fp32",
                   help="fp32 (default, 146 MB) matches PyTorch to ~110 dB. fp16 (74 MB) measured "
                        "~53 dB on GPU but ~16 dB (piano −4 dB) on the Neural Engine: not shipped.")
    p.add_argument("--name", default=None, help="output base name (default HTDemucs6s for htdemucs_6s)")
    args = p.parse_args()

    import coremltools as ct
    from demucs.pretrained import get_model

    patch_coremltools_scalar_cast()
    bag = get_model(args.model)
    model = bag.models[0] if hasattr(bag, "models") else bag
    if hasattr(bag, "models") and len(bag.models) > 1:
        sys.exit(f"{args.model} is a bag of {len(bag.models)} models; pick a single-model variant")
    model.eval()

    sr = model.samplerate
    L = int(model.segment * sr)
    hop, nfft = model.hop_length, model.nfft
    T = math.ceil(L / hop)
    S = len(model.sources)
    print(f"{args.model}: sources={model.sources} segment={float(model.segment)}s L={L} T={T} nfft={nfft} hop={hop}")

    core = HTDemucsCore(model).eval()
    torch.manual_seed(0)
    mix = torch.randn(1, 2, L) * 0.1

    # 1) The core split must reproduce the full model exactly.
    with torch.no_grad():
        z = model._spec(mix)
        mag = model._magnitude(z)
        x, xt = core(mix, mag)
        zout = model._mask(z, x)
        split = xt + model._ispec(zout, L)
        full = model(mix)
    print(f"core split vs full model: {snr_db(full.numpy(), split.numpy()):.1f} dB SNR (expect > 100)")

    # 2) Trace + convert. The fused MHA fast path (_native_multi_head_attention) has no Core ML
    # converter; the plain path is numerically the same.
    torch.backends.mha.set_fastpath_enabled(False)
    with torch.no_grad():
        traced = torch.jit.trace(core, (mix, mag), check_trace=False)
    precision = ct.precision.FLOAT32 if args.precision == "fp32" else ct.precision.FLOAT16
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="mix", shape=(1, 2, L), dtype=np.float32),
                ct.TensorType(name="spec", shape=(1, 4, nfft // 2, T), dtype=np.float32)],
        outputs=[ct.TensorType(name="spec_out", dtype=np.float32),
                 ct.TensorType(name="wave_out", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=precision,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = f"Demucs {args.model} (MIT) core network, STFT/iSTFT outside the model"
    mlmodel.user_defined_metadata.update({
        "sources": ",".join(model.sources), "samplerate": str(sr), "segment_samples": str(L),
        "frames": str(T), "nfft": str(nfft), "hop": str(hop),
    })

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    name = args.name or ("HTDemucs6s" if args.model == "htdemucs_6s" else "".join(w.capitalize() for w in args.model.split("_")))
    pkg = out / f"{name}.mlpackage"
    mlmodel.save(str(pkg))
    print(f"saved {pkg}")

    # 3) Core ML vs PyTorch on the same segment.
    pred = mlmodel.predict({"mix": mix.numpy(), "spec": mag.numpy()})
    print(f"Core ML vs torch: spec_out {snr_db(x.numpy(), pred['spec_out']):.1f} dB, "
          f"wave_out {snr_db(xt.numpy(), pred['wave_out']):.1f} dB SNR")


if __name__ == "__main__":
    main()
