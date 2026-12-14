# 給網站用的語音伺服器（RVC 版）：英文 TTS（Aria）→ Applio RVC 換成 Isla 的音色
# 由 rvc.sh 用 Applio 的 Python 啟動，連接埠和 /tts 介面跟 GPT-SoVITS 版一樣，網站不用改
import inspect
import io
import os
import sys
import threading
import wave

import numpy as np
from fastapi import FastAPI, Request, Response
from fastapi.middleware.cors import CORSMiddleware

APPLIO = os.environ.get("APPLIO_DIR", "/content/Applio")
KEY = os.environ["VOICE_KEY"]
PTH = os.environ["RVC_PTH"]
INDEX = os.environ.get("RVC_INDEX", "")
DRIVE = os.environ.get("DRIVE_DIR", "/content/drive/MyDrive")
OUT = "/tmp/rvc_out"
os.makedirs(OUT, exist_ok=True)

app = FastAPI()
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])
_lock = threading.Lock()
_core = None


def core():
    # Applio 要在自己的資料夾裡執行
    global _core
    if _core is None:
        os.chdir(APPLIO)
        sys.path.insert(0, APPLIO)
        import core as c

        _core = c
    return _core


def setting(name, default):
    # 雲端硬碟上的設定檔（rvc.sh voice / rate / vol 會寫），每次都重新讀
    try:
        v = open(os.path.join(DRIVE, name)).read().strip()
        return v or default
    except Exception:
        return default


def has_cjk(text):
    return any("一" <= c <= "鿿" for c in text)


def read_wav(path):
    try:
        import soundfile as sf

        a, sr = sf.read(path, dtype="float32", always_2d=False)
    except ImportError:
        with wave.open(path) as w:
            sr = w.getframerate()
            ch = w.getnchannels()
            a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768
            if ch > 1:
                a = a.reshape(-1, ch)
    if a.ndim > 1:
        a = a.mean(axis=1)
    return a, sr


def tidy(a, sr, vol, max_gap=0.28, edge=0.05):
    # 1) 把太長的停頓縮短 2) 每句音量拉到差不多（最多放大 2 倍）3) 乘上音量設定
    if a.size == 0:
        return a
    hop = max(1, int(sr * 0.02))
    n = a.size // hop
    if n > 0:
        frames = a[: n * hop].reshape(n, hop)
        rms = np.sqrt(np.mean(frames**2, axis=1))
        thr = max(1e-4, float(rms.max()) * 0.03)  # 比最大聲小約 30 dB 算安靜
        loud = rms > thr
        keep = np.ones(n, dtype=bool)
        gap_max = max(1, int(max_gap / 0.02))
        edge_n = max(1, int(edge / 0.02))
        i = 0
        while i < n:
            if not loud[i]:
                j = i
                while j < n and not loud[j]:
                    j += 1
                limit = edge_n if (i == 0 or j == n) else gap_max
                if j - i > limit:
                    keep[i + limit : j] = False
                i = j
            else:
                i += 1
        a = np.concatenate([frames[keep].reshape(-1), a[n * hop :]])
    loud = np.abs(a) > 0.02
    rms = float(np.sqrt(np.mean(a[loud] ** 2))) if loud.any() else 0.0
    if rms > 1e-4:
        a = a * min(2.0, max(0.25, 0.1 / rms))
    a = a * vol
    peak = float(np.max(np.abs(a))) if a.size else 0.0
    if peak > 0.95:
        a = a * (0.95 / peak)
    return a


def to_wav_bytes(a, sr):
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(int(sr))
        w.writeframes((np.clip(a, -1, 1) * 32767).astype(np.int16).tobytes())
    return out.getvalue()


def synth(text):
    c = core()
    voice = setting("lilith_rvc_voice_zh.txt", "zh-TW-HsiaoChenNeural") if has_cjk(text) else setting(
        "lilith_rvc_voice.txt", "en-US-AriaNeural"
    )
    tts_path = os.path.join(OUT, "tts.wav")
    rvc_path = os.path.join(OUT, "rvc.wav")
    for p in (tts_path, rvc_path):
        if os.path.exists(p):
            os.remove(p)
    want = dict(
        tts_file="",
        tts_text=text,
        tts_voice=voice,
        tts_rate=int(float(setting("lilith_rvc_rate.txt", "0"))),
        pitch=int(float(setting("lilith_rvc_pitch.txt", "0"))),
        index_rate=float(setting("lilith_rvc_index_rate.txt", "0.75")),
        volume_envelope=1.0,
        protect=0.5,
        f0_method="rmvpe",
        output_tts_path=tts_path,
        output_rvc_path=rvc_path,
        pth_path=PTH,
        index_path=INDEX,
        f0_autotune=False,
        f0_autotune_strength=1.0,
        proposed_pitch=False,
        proposed_pitch_threshold=155.0,
        export_format="WAV",
        embedder_model="contentvec",
        embedder_model_custom=None,
        sid=0,
        split_audio=False,
        clean_audio=False,
        clean_strength=0.5,
        upscale_audio=False,
        cleanup_mode="off",
        cleanup_strength=12,
        formant_shifting=False,
        formant_qfrency=1.0,
        formant_timbre=1.0,
    )
    # 只傳這個版本的 Applio 認得的參數（不同版本的參數不太一樣）
    params = inspect.signature(c.run_tts_script).parameters
    kwargs = {k: v for k, v in want.items() if k in params}
    result = c.run_tts_script(**kwargs)
    path = rvc_path
    if isinstance(result, tuple) and len(result) > 1 and isinstance(result[1], str) and os.path.exists(result[1]):
        path = result[1]
    if not os.path.exists(path):
        raise RuntimeError(f"沒有產生音檔：{result}")
    a, sr = read_wav(path)
    return to_wav_bytes(tidy(a, sr, float(setting("lilith_vol.txt", "1"))), sr)


@app.get("/health")
def health():
    return {"ok": True, "engine": "rvc"}


@app.get("/tts")
def tts(text: str, request: Request, key: str = ""):
    if (request.headers.get("x-key") or key) != KEY:
        return Response("金鑰不對", status_code=403)
    text = text.strip()[:600]
    if not text:
        return Response("沒有文字", status_code=400)
    try:
        with _lock:  # 一次只做一句，避免 GPU 打架
            data = synth(text)
    except Exception as e:
        return Response(f"生成失敗：{e}", status_code=500)
    return Response(data, media_type="audio/wav")
