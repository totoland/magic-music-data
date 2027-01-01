"""Compares stems from NeonCueStemSplit with Deezer's Spleeter maths run in TensorFlow.

    pip install tensorflow numpy soundfile
    python tools/coreml/check_spleeter.py 4stems.tar.gz song.wav stems-folder

`stems-folder` must come from `NeonCueStemSplit … --margin 0 --extension 0`, which turns off MIXZA's
two differences from the reference. Prints the agreement per stem in dB (higher is closer).
"""

import io
import os
import sys
import tarfile

os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import numpy as np
import soundfile as sf
import tensorflow as tf

from convert_spleeter import BINS, FRAMES, STEMS, named, read_checkpoint

NFFT, HOP = 4096, 1024


def unet(x, source, w):
    conv, norm, up = 7 * source, 12 * source, 6 * source

    def batch_norm(h, i):
        n = named("batch_normalization", i)
        return (h - w[f"{n}/moving_mean"]) / tf.sqrt(w[f"{n}/moving_variance"] + 1e-3) * w[f"{n}/gamma"] + w[f"{n}/beta"]

    skips, h = [], x
    for level in range(6):
        n = named("conv2d", conv + level)
        h = h if level == 0 else tf.nn.elu(batch_norm(h, norm + level - 1))
        h = tf.nn.conv2d(h, w[f"{n}/kernel"], 2, "SAME") + w[f"{n}/bias"]
        skips.append(h)
    for level in range(6):
        n, size = named("conv2d_transpose", up + level), h.shape
        kernel = w[f"{n}/kernel"]
        h = tf.nn.conv2d_transpose(h, kernel, [1, size[1] * 2, size[2] * 2, kernel.shape[2]], 2, "SAME") + w[f"{n}/bias"]
        h = batch_norm(tf.nn.elu(h), norm + 6 + level)
        if level < 5:
            h = tf.concat([skips[4 - level], h], -1)
    n = named("conv2d", conv + 6)
    return (tf.sigmoid(tf.nn.conv2d(h, w[f"{n}/kernel"], 1, "SAME", dilations=2) + w[f"{n}/bias"]) * x).numpy()


def reference(x, w):
    window = lambda length, dtype: tf.signal.hann_window(length, periodic=True, dtype=dtype)
    padded = np.concatenate([np.zeros((NFFT, 2), "f4"), x]).T
    spectrum = tf.transpose(tf.signal.stft(padded, NFFT, HOP, window_fn=window, pad_end=True), [1, 2, 0]).numpy()
    frames = len(spectrum)
    total = -(-frames // FRAMES) * FRAMES
    magnitude = np.abs(np.pad(spectrum, ((0, total - frames), (0, 0), (0, 0))))[:, :BINS].reshape(-1, FRAMES, BINS, 2).astype("f4")
    estimates = [np.concatenate([unet(magnitude[i:i + 1], s, w) for i in range(len(magnitude))]) for s in range(4)]
    power = sum(e ** 2 for e in estimates) + 1e-10
    for name, e in zip(STEMS, estimates):
        mask = ((e ** 2 + 2.5e-11) / power).reshape(-1, BINS, 2)[:frames]
        masked = spectrum * np.pad(mask, ((0, 0), (0, NFFT // 2 + 1 - BINS), (0, 0)))
        y = tf.signal.inverse_stft(tf.transpose(masked.astype("c8"), [2, 0, 1]), NFFT, HOP, window_fn=window).numpy().T * (2 / 3)
        yield name, y[NFFT:NFFT + len(x)]


def main():
    archive, song, folder = sys.argv[1:4]
    with tarfile.open(fileobj=io.BytesIO(open(archive, "rb").read())) as tar:
        files = {m.name.split("/")[-1]: tar.extractfile(m).read() for m in tar.getmembers() if m.isfile()}
    weights = read_checkpoint(files["model.index"], files["model.data-00000-of-00001"])
    x, rate = sf.read(song, dtype="float32", always_2d=True)
    assert rate == 44100 and x.shape[1] == 2, "use a 44.1 kHz stereo file"
    worst = 999.0
    for name, expected in reference(x, weights):
        got, _ = sf.read(f"{folder}/{name}.wav", dtype="float32", always_2d=True)
        assert len(got) == len(expected), f"{name}: {len(got)} samples, expected {len(expected)}"
        db = 10 * np.log10((expected ** 2).sum() / max(((expected - got) ** 2).sum(), 1e-20))
        worst = min(worst, db)
        print(f"{name:<7} {db:6.1f} dB against TensorFlow")
    sys.exit(0 if worst > 30 else 1)


if __name__ == "__main__":
    main()
