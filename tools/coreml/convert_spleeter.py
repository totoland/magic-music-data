"""Convert Deezer's Spleeter (4 stems) to a Core ML model for MIXZA's AI SPLIT.

Spleeter's code and pretrained models are MIT licensed (paper.md in github.com/deezer/spleeter:
"source code and pre-trained models are available on github and distributed under a MIT license").
The weights come from Deezer's own v1.4.0 release, checked against a fixed SHA-256.

    ~/.venvs/demucs/bin/python tools/coreml/convert_spleeter.py     # → Models/Spleeter4.mlpackage
    xcodegen generate                                               # bundles it into the app

Needs only coremltools and numpy: the TensorFlow checkpoint is read directly. Only the four U-Nets go
into Core ML. STFT, masking and overlap-add run in Swift (NeonCueKit `SpleeterSeparator`).

Core ML model I/O (512 STFT frames = 11.9 s, 44.1 kHz stereo):
    in  magnitude  [1, 2, 512, 1024]   |STFT| (Hann 4096, hop 1024), bins 0..1023, channels L, R
    out masks      [4, 2, 512, 1024]   sigmoid masks for vocals, drums, bass, other
"""

import argparse
import hashlib
import io
import struct
import tarfile
import urllib.request
from pathlib import Path

import numpy as np

URL = "https://github.com/deezer/spleeter/releases/download/v1.4.0/4stems.tar.gz"
SHA256 = "3adb4a50ad4eb18c7c4d65fcf4cf2367a07d48408a5eb7d03cd20067429dfaa8"
STEMS = ["vocals", "drums", "bass", "other"]
FRAMES, BINS = 512, 1024


# --- TensorFlow checkpoint reader (V2 bundle: a LevelDB-style index plus one raw data file) ---

def varint(buf, i):
    value = shift = 0
    while True:
        byte = buf[i]
        i += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, i
        shift += 7


def block(index, offset, size):
    if index[offset + size] != 0:
        raise SystemExit("compressed checkpoint index is not supported")
    data = index[offset:offset + size]
    end = len(data) - 4 - 4 * struct.unpack("<I", data[-4:])[0]
    key, i = b"", 0
    while i < end:
        shared, i = varint(data, i)
        fresh, i = varint(data, i)
        length, i = varint(data, i)
        key = key[:shared] + data[i:i + fresh]
        i += fresh
        yield key.decode(), data[i:i + length]
        i += length


def fields(proto):
    i = 0
    while i < len(proto):
        tag, i = varint(proto, i)
        kind = tag & 7
        if kind == 0:
            value, i = varint(proto, i)
        elif kind == 2:
            length, i = varint(proto, i)
            value, i = proto[i:i + length], i + length
        elif kind == 5:
            value, i = proto[i:i + 4], i + 4
        else:
            raise SystemExit(f"unexpected protobuf field type {kind}")
        yield tag >> 3, value


def read_checkpoint(index, data):
    footer = index[-48:]
    _, i = varint(footer, 0)
    _, i = varint(footer, i)
    offset, i = varint(footer, i)
    size, i = varint(footer, i)
    tensors = {}
    for _, handle in block(index, offset, size):
        start, i = varint(handle, 0)
        length, i = varint(handle, i)
        for name, entry in block(index, start, length):
            if not name:
                continue
            info = dict(fields(entry))
            if info.get(1) != 1:   # float32 only: skips global_step
                continue
            shape = [dict(fields(dim)).get(1, 0) for number, dim in fields(info.get(2, b"")) if number == 2]
            at = info.get(4, 0)
            tensors[name] = np.frombuffer(data[at:at + info[5]], "<f4").reshape(shape)
    return tensors


# --- Network (spleeter/model/functions/unet.py with the 4stems config: ELU everywhere) ---

def named(base, i):
    return base if i == 0 else f"{base}_{i}"


def build(tensors, mb, magnitude, source):
    """One U-Net. Keras numbers its layers across the four networks in STEMS order."""
    conv, norm, up = 7 * source, 12 * source, 6 * source

    def batch_norm(x, i):
        n = named("batch_normalization", i)
        return mb.batch_norm(x=x, mean=tensors[f"{n}/moving_mean"], variance=tensors[f"{n}/moving_variance"],
                             gamma=tensors[f"{n}/gamma"], beta=tensors[f"{n}/beta"], epsilon=np.float32(1e-3))

    def conv2d(x, i, **kwargs):
        n = named("conv2d", i)
        return mb.conv(x=x, weight=tensors[f"{n}/kernel"].transpose(3, 2, 0, 1), bias=tensors[f"{n}/bias"], **kwargs)

    def elu(x):
        return mb.elu(x=x, alpha=np.float32(1))

    # TensorFlow "same" with kernel 5, stride 2 pads 1 before and 2 after.
    down = dict(strides=[2, 2], pad_type="custom", pad=[1, 2, 1, 2])
    skips, h = [], None
    for level in range(6):
        h = conv2d(magnitude if level == 0 else elu(batch_norm(h, norm + level - 1)), conv + level, **down)
        skips.append(h)
    for level in range(6):
        n = named("conv2d_transpose", up + level)
        h = mb.conv_transpose(x=h, weight=tensors[f"{n}/kernel"].transpose(3, 2, 0, 1), bias=tensors[f"{n}/bias"],
                              strides=[2, 2], pad_type="custom", pad=[1, 2, 1, 2])
        h = batch_norm(elu(h), norm + 6 + level)
        if level < 5:
            h = mb.concat(values=[skips[4 - level], h], axis=1)
    # Kernel 4, dilation 2: 6 in all, 3 each side.
    return mb.sigmoid(x=conv2d(h, conv + 6, dilations=[2, 2], pad_type="custom", pad=[3, 3, 3, 3]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="Models")
    parser.add_argument("--archive", help="use an already downloaded 4stems.tar.gz")
    parser.add_argument("--precision", choices=["fp16", "fp32"], default="fp16")
    args = parser.parse_args()

    import coremltools as ct
    from coremltools.converters.mil import Builder as mb

    raw = Path(args.archive).read_bytes() if args.archive else urllib.request.urlopen(URL).read()
    if hashlib.sha256(raw).hexdigest() != SHA256:
        raise SystemExit("4stems.tar.gz does not match the expected SHA-256")
    with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
        files = {m.name.split("/")[-1]: archive.extractfile(m).read() for m in archive.getmembers() if m.isfile()}
    tensors = read_checkpoint(files["model.index"], files["model.data-00000-of-00001"])
    print(f"{len(tensors)} tensors, {sum(t.size for t in tensors.values()) / 1e6:.1f} M weights")

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 2, FRAMES, BINS))], opset_version=ct.target.iOS17)
    def program(magnitude):
        return mb.concat(values=[build(tensors, mb, magnitude, s) for s in range(len(STEMS))], axis=0, name="masks")

    precision = ct.precision.FLOAT16 if args.precision == "fp16" else ct.precision.FLOAT32
    model = ct.convert(program, convert_to="mlprogram", compute_precision=precision,
                       inputs=[ct.TensorType(name="magnitude", shape=(1, 2, FRAMES, BINS), dtype=np.float32)],
                       outputs=[ct.TensorType(name="masks", dtype=np.float32)],
                       minimum_deployment_target=ct.target.iOS17)
    model.short_description = "Spleeter 4 stems by Deezer (MIT license), masks only; STFT outside the model"
    model.license = "MIT License, Copyright (c) 2019-present, Deezer SA."
    model.user_defined_metadata.update({
        "sources": ",".join(STEMS), "samplerate": "44100", "frames": str(FRAMES), "bins": str(BINS),
        "nfft": "4096", "hop": "1024",
    })
    package = Path(args.out) / "Spleeter4.mlpackage"
    package.parent.mkdir(parents=True, exist_ok=True)
    model.save(str(package))
    size = sum(f.stat().st_size for f in package.rglob("*") if f.is_file())
    print(f"saved {package} ({size / 1e6:.0f} MB, {args.precision})")


if __name__ == "__main__":
    main()
