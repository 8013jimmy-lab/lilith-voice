# iPhone 版換聲流程的「標準答案」：只用 numpy + onnxruntime，步驟跟 App 裡的 Swift 程式一模一樣。
# 用來確認轉出來的 ONNX 模型聲音正確，之後也拿來對照 App 的結果。
#   python ref_infer.py 模型資料夾 輸入.wav 輸出.wav [index_rate] [pitch]
import json
import os
import sys

import numpy as np
import onnxruntime as ort

SR = 16000
HOP = 160          # RVC 每一格 10ms
PAD = SR           # 前後各補 1 秒
F0_MIN, F0_MAX = 50.0, 1100.0
SWIFT_HOP = 256    # SWIFT 每一格 16ms
MEL_MIN = 1127 * np.log(1 + F0_MIN / 700)
MEL_MAX = 1127 * np.log(1 + F0_MAX / 700)


def reflect_pad(x, n):
    n = min(n, len(x) - 1)
    return np.concatenate([x[1:n + 1][::-1], x, x[-n - 1:-1][::-1]])


def swift_f0(sess, x, p_len):
    """SWIFT 音高：跑一次模型，再對到每 10ms 一格。"""
    scale = np.quantile(np.abs(x), 0.999)
    xs = (x / scale if scale > 0 else x).astype(np.float32)
    pitch, conf = sess.run(["pitch", "confidence"], {
        "audio": xs[None, :], "fmin": np.asarray(F0_MIN, dtype=np.float32), "fmax": np.asarray(F0_MAX, dtype=np.float32)})
    pitch, conf = pitch[0].astype(np.float64), conf[0].astype(np.float64)
    n = len(conf)
    hops = xs[: n * SWIFT_HOP].reshape(n, SWIFT_HOP) if len(xs) >= n * SWIFT_HOP else None
    if hops is not None:
        conf[np.abs(hops).max(axis=1) < 1e-3] = 0.0
    ts = np.arange(n) * (SWIFT_HOP / SR)
    tt = np.arange(p_len) * (HOP / SR)
    voiced = (conf >= 0.5) & np.isfinite(pitch) & (pitch > 0)
    if not voiced.any():
        return np.zeros(p_len)
    f0 = np.exp2(np.interp(tt, ts[voiced], np.log2(pitch[voiced])))
    f0[np.interp(tt, ts, conf, left=0, right=0) < 0.5] = 0.0
    return f0


def coarse(f0):
    mel = 1127 * np.log(1 + f0 / 700)
    pos = mel > 0
    mel[pos] = (mel[pos] - MEL_MIN) * 254 / (MEL_MAX - MEL_MIN) + 1
    mel = np.clip(mel, 1, 255)
    return np.rint(mel).astype(np.int64)


def blend_index(feats, index, rate):
    """每一格找最像她的 8 個代表點，照距離加權後混進去。"""
    if index is None or rate <= 0:
        return feats
    d = (feats ** 2).sum(1)[:, None] - 2 * feats @ index.T + (index ** 2).sum(1)[None, :]
    d = np.maximum(d, 1e-12)
    ix = np.argpartition(d, 8, axis=1)[:, :8]
    sd = np.take_along_axis(d, ix, axis=1)
    w = 1 / np.square(sd)
    w /= w.sum(1, keepdims=True)
    near = (index[ix] * w[:, :, None]).sum(1)
    return rate * near + (1 - rate) * feats


def convert(model_dir, audio16, index_rate=0.75, pitch_shift=0):
    cfg = json.load(open(os.path.join(model_dir, "config.json")))
    opt = ort.SessionOptions()
    cv = ort.InferenceSession(os.path.join(model_dir, "contentvec.onnx"), opt)
    sw = ort.InferenceSession(os.path.join(model_dir, "swift.onnx"), opt)
    gen = ort.InferenceSession(os.path.join(model_dir, "lilith.onnx"), opt)
    index = None
    if cfg.get("index_n"):
        index = np.fromfile(os.path.join(model_dir, "index.bin"), dtype=np.float16)
        index = index.reshape(cfg["index_n"], cfg["index_dim"]).astype(np.float32)

    x = reflect_pad(audio16.astype(np.float32), PAD)
    p_len = len(x) // HOP
    f0 = swift_f0(sw, x, p_len) * 2 ** (pitch_shift / 12)
    feats = cv.run(["feats"], {"audio": x[None, :]})[0][0]          # [F, 768]
    feats = blend_index(feats, index, index_rate)
    feats = np.repeat(feats, 2, axis=0)                              # 放大成每 10ms 一格
    p_len = min(p_len, len(feats))
    out = gen.run(["audio"], {
        "phone": feats[None, :p_len].astype(np.float32),
        "phone_lengths": np.array([p_len], dtype=np.int64),
        "sid": np.array([0], dtype=np.int64),
        "rate": np.array([1.0], dtype=np.float32),
        "pitch": coarse(f0[:p_len].copy())[None, :],
        "nsff0": f0[None, :p_len].astype(np.float32),
    })[0].reshape(-1)
    cut = cfg["sr"] * PAD // SR
    return out[cut:-cut] if len(out) > 2 * cut else out, cfg["sr"]


if __name__ == "__main__":
    import librosa
    import soundfile as sf

    model_dir, src, dst = sys.argv[1:4]
    rate = float(sys.argv[4]) if len(sys.argv) > 4 else 0.75
    pitch = float(sys.argv[5]) if len(sys.argv) > 5 else 0
    audio, _ = librosa.load(src, sr=SR, mono=True)
    import time

    t = time.time()
    out, sr = convert(model_dir, audio, rate, pitch)
    peak = np.abs(out).max()
    if peak > 0:
        out = out / peak * 0.9
    sf.write(dst, out, sr)
    print(f"=== 完成：{len(audio) / SR:.1f} 秒的聲音，花了 {time.time() - t:.1f} 秒 → {dst} ===")
