# iPhone（Core ML）版換聲流程的「標準答案」：用 PyTorch 跑跟 App 完全相同的步驟
# （YIN 音高、外部正弦波音源、固定長度分段），確認拆開後聲音仍然正確。
#   cd /content/Applio && .venv/bin/python ref_coreml.py 模型.pth 模型資料夾 輸入.wav 輸出.wav [index_rate] [pitch]
import json
import os
import sys
import time

import numpy as np
import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from export_coreml import load_synth, load_contentvec, load_rmvpe, mel_frames  # noqa: E402

SR = 16000
HOP = 160
PAD = SR
F0_MIN, F0_MAX = 50.0, 1100.0
MEL_MIN = 1127 * np.log(1 + F0_MIN / 700)
MEL_MAX = 1127 * np.log(1 + F0_MAX / 700)
YIN_W = 640                    # 積分窗
TAU_MIN = int(SR // F0_MAX)    # 14
TAU_MAX = int(np.ceil(SR / F0_MIN))  # 320
YIN_TH = 0.15


def reflect_pad(x, n):
    n = min(n, len(x) - 1)
    return np.concatenate([x[1:n + 1][::-1], x, x[-n - 1:-1][::-1]])


def yin(x, p_len):
    """每 10ms 一格的 YIN 音高；跟 VoiceEngine.swift 的 yin() 一模一樣。"""
    x = x.astype(np.float64)
    scale = np.quantile(np.abs(x), 0.999)
    gate = (0.02 * scale) ** 2
    span = YIN_W + TAU_MAX
    half = span // 2
    xp = np.concatenate([np.zeros(half), x, np.zeros(span)])
    f0 = np.zeros(p_len)
    for i in range(p_len):
        seg = xp[i * HOP: i * HOP + span]
        base = seg[:YIN_W]
        if np.mean(base ** 2) < gate:
            continue
        d = np.array([np.sum((base - seg[t:t + YIN_W]) ** 2) for t in range(TAU_MAX + 1)])
        cm = np.ones_like(d)
        cs = np.cumsum(d[1:])
        cm[1:] = d[1:] * np.arange(1, TAU_MAX + 1) / np.maximum(cs, 1e-12)
        tau = -1
        t = TAU_MIN
        while t < TAU_MAX:
            if cm[t] < YIN_TH:
                while t + 1 < TAU_MAX and cm[t + 1] < cm[t]:
                    t += 1
                tau = t
                break
            t += 1
        if tau < 0:
            continue
        a, b, c = cm[tau - 1], cm[tau], cm[tau + 1]
        den = a - 2 * b + c
        shift = (a - c) / (2 * den) if abs(den) > 1e-12 else 0.0
        f = SR / (tau + shift)
        if F0_MIN <= f <= F0_MAX:
            f0[i] = f
    # 中位數濾波（3 格）去掉零星跳動
    out = f0.copy()
    for i in range(1, p_len - 1):
        out[i] = np.median(f0[i - 1:i + 2])
    return out


def swift_f0(x, p_len):
    """比較用：Applio 的 SWIFT 音高（手機上沒有，只拿來找問題）。"""
    import onnxruntime as ort
    from rvc.lib.predictors.Swift import SwiftPredictor

    hop_s = 256
    sess = ort.InferenceSession(SwiftPredictor().model_path)
    scale = np.quantile(np.abs(x), 0.999)
    xs = (x / scale if scale > 0 else x).astype(np.float32)
    pitch, conf = sess.run(["pitch", "confidence"], {
        "audio": xs[None, :], "fmin": np.asarray(F0_MIN, dtype=np.float32), "fmax": np.asarray(F0_MAX, dtype=np.float32)})
    pitch, conf = pitch[0].astype(np.float64), conf[0].astype(np.float64)
    n = len(conf)
    if len(xs) >= n * hop_s:
        conf[np.abs(xs[: n * hop_s].reshape(n, hop_s)).max(axis=1) < 1e-3] = 0.0
    ts = np.arange(n) * (hop_s / SR)
    tt = np.arange(p_len) * (HOP / SR)
    voiced = (conf >= 0.5) & np.isfinite(pitch) & (pitch > 0)
    if not voiced.any():
        return np.zeros(p_len)
    f0 = np.exp2(np.interp(tt, ts[voiced], np.log2(pitch[voiced])))
    f0[np.interp(tt, ts, conf, left=0, right=0) < 0.5] = 0.0
    return f0


_RMVPE = {}


def mel_spec(x, basis):
    """RMVPE 的 log-mel（跟 VoiceEngine.swift 的 melSpec() 一樣）：1024 點、每 160 點一格、前後反射補 512。"""
    n, hop = 1024, 160
    xp = np.pad(x.astype(np.float64), (n // 2, n // 2), mode="reflect")
    frames = 1 + len(x) // hop
    idx = np.arange(n)[None, :] + hop * np.arange(frames)[:, None]
    w = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / n)
    spec = np.abs(np.fft.rfft(xp[idx] * w, axis=1))           # [frames, 513]
    return np.log(np.maximum(basis.astype(np.float64) @ spec.T, 1e-5))  # [128, frames]


def rmvpe_decode(hidden, thred=0.03):
    cents_map = np.pad(20 * np.arange(360) + 1997.3794084376191, (4, 4))
    center = np.argmax(hidden, axis=1) + 4
    sal = np.pad(hidden, ((0, 0), (4, 4)))
    idx = center[:, None] + np.arange(-4, 5)[None, :]
    local = sal[np.arange(len(sal))[:, None], idx]
    cents = (local * cents_map[idx]).sum(1) / np.maximum(local.sum(1), 1e-12)
    cents[hidden.max(1) <= thred] = 0
    f0 = 10 * 2 ** (cents / 1200)
    f0[cents == 0] = 0
    return f0


def rmvpe(x, p_len, model_dir=None, buckets=None):
    """手機版的 RMVPE 流程：補零到固定長度 → mel → 模型 → 解碼。"""
    if "m" not in _RMVPE:
        _RMVPE["m"] = load_rmvpe()
        _RMVPE["basis"] = np.fromfile(os.path.join(_RMVPE["dir"], "mel.bin"), dtype=np.float32).reshape(128, 513)
    sec = next(s for s in _RMVPE["buckets"] if s * SR >= len(x))
    xin = np.zeros(sec * SR)
    xin[:len(x)] = x
    mel = mel_spec(xin, _RMVPE["basis"])
    T = mel_frames(sec)
    mel = np.pad(mel, ((0, 0), (0, T - mel.shape[1])), mode="reflect")
    with torch.no_grad():
        hidden = _RMVPE["m"](torch.from_numpy(mel.astype(np.float32))[None])[0].numpy()
    f0 = rmvpe_decode(hidden[:p_len])
    if len(f0) < p_len:
        f0 = np.pad(f0, (0, p_len - len(f0)))
    return f0


def coarse(f0):
    mel = 1127 * np.log(1 + f0 / 700)
    pos = mel > 0
    mel[pos] = (mel[pos] - MEL_MIN) * 254 / (MEL_MAX - MEL_MIN) + 1
    mel = np.clip(mel, 1, 255)
    return np.rint(mel).astype(np.int64)


def harmonic_source(f0, cfg, rng):
    """NSF 的正弦波音源（原本在模型裡），跟 VoiceEngine.swift 的 harmonic() 一樣。"""
    sr, upp = cfg["sr"], cfg["upp"]
    inc = f0.astype(np.float64) / sr
    rem = np.fmod(inc[:-1] * upp + 0.5, 1.0) - 0.5
    cum = np.concatenate([[0.0], np.fmod(np.cumsum(rem), 1.0)])
    k = np.arange(1, upp + 1)
    phase = (inc[:, None] * k[None, :] + cum[:, None]).reshape(-1)
    uv = np.repeat((f0 > 0).astype(np.float64), upp)
    sine = np.sin(2 * np.pi * phase) * cfg["sine_amp"]
    amp = uv * cfg["noise_std"] + (1 - uv) * cfg["sine_amp"] / 3
    wave = sine * uv + amp * rng.standard_normal(len(sine))
    return np.tanh(cfg["har_w"] * wave + cfg["har_b"])


def blend_index(feats, index, rate):
    if index is None or rate <= 0:
        return feats
    d = (feats ** 2).sum(1)[:, None] - 2 * feats @ index.T + (index ** 2).sum(1)[None, :]
    d = np.maximum(d, 1e-12)
    ix = np.argpartition(d, 8, axis=1)[:, :8]
    sd = np.take_along_axis(d, ix, axis=1)
    w = 1 / np.square(sd)
    w /= w.sum(1, keepdims=True)
    return rate * (index[ix] * w[:, :, None]).sum(1) + (1 - rate) * feats


def convert(synth, cv, cfg, index, audio16, index_rate=0.75, pitch_shift=0, seed=0, f0_fn=None):
    rng = np.random.default_rng(seed)
    x = reflect_pad(audio16.astype(np.float32), PAD)
    sec = next(s for s in cfg["buckets"] if s * SR >= len(x))
    T = sec * 100
    xin = np.zeros(sec * SR, dtype=np.float32)
    xin[:len(x)] = x
    p_len = len(x) // HOP
    f0 = (f0_fn or yin)(x, p_len) * 2 ** (pitch_shift / 12)
    v = f0[f0 > 0]
    print(f"=== 　音高（{(f0_fn or yin).__name__}）：有聲 {len(v) / max(1, len(f0)):.0%}，中位數 {np.median(v) if len(v) else 0:.0f} Hz ===", flush=True)
    with torch.no_grad():
        feats = cv(torch.from_numpy(xin)[None])[0].numpy()
    valid = min(len(feats), p_len // 2 + 1)
    feats = blend_index(feats[:valid], index, index_rate)
    feats = np.repeat(feats, 2, axis=0)
    p_len = min(p_len, len(feats))
    phone = np.zeros((1, T, cfg["hidden"]), dtype=np.float32)
    phone[0, :p_len] = feats[:p_len]
    pitch = np.ones((1, T), dtype=np.int64)
    pitch[0, :p_len] = coarse(f0[:p_len].copy())
    f0T = np.zeros(T)
    f0T[:p_len] = f0[:p_len]
    har = harmonic_source(f0T, cfg, rng).astype(np.float32)[None, None, :]
    noise = rng.standard_normal((1, cfg["inter"], T)).astype(np.float32)
    args = (torch.from_numpy(phone), torch.from_numpy(pitch), torch.LongTensor([p_len]),
            torch.from_numpy(noise), torch.from_numpy(har))
    with torch.no_grad():
        # 跟轉換時一樣用 trace 跑（Applio 的 onnx 版 attention 只能在 trace 模式下執行）
        traced = torch.jit.trace(synth, args, check_trace=False)
        out = traced(*args)[0, 0].numpy()
    out = out[:p_len * cfg["upp"]]
    cut = cfg["sr"] * PAD // SR
    return out[cut:-cut] if len(out) > 2 * cut else out


if __name__ == "__main__":
    import librosa
    import soundfile as sf

    pth, model_dir, src, dst = sys.argv[1:5]
    rate = float(sys.argv[5]) if len(sys.argv) > 5 else 0.75
    shift = float(sys.argv[6]) if len(sys.argv) > 6 else 0
    cfg = json.load(open(os.path.join(model_dir, "config.json")))
    index = None
    if cfg.get("index_n"):
        index = np.fromfile(os.path.join(model_dir, "index.bin"), dtype=np.float16)
        index = index.reshape(cfg["index_n"], cfg["index_dim"]).astype(np.float32)
    _RMVPE["dir"], _RMVPE["buckets"] = model_dir, cfg["buckets"]
    synth, _ = load_synth(pth)
    cv = load_contentvec()
    audio, _ = librosa.load(src, sr=SR, mono=True)
    for tag, fn in [("rmvpe", rmvpe), ("swift", swift_f0)]:
        t = time.time()
        try:
            out = convert(synth, cv, cfg, index, audio, rate, shift, f0_fn=fn)
        except Exception as e:  # noqa: BLE001
            print(f"=== {tag} 失敗：{e} ===")
            continue
        peak = np.abs(out).max()
        if peak > 0:
            out = out / peak * 0.9
        path = dst.replace(".wav", f"_{tag}.wav")
        sf.write(path, out, cfg["sr"])
        print(f"=== {tag}：{len(audio) / SR:.1f} 秒的聲音，花了 {time.time() - t:.1f} 秒 → {os.path.basename(path)} ===")
