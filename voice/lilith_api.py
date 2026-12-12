# 給網站用的語音伺服器：檢查金鑰，再轉給本機的 GPT-SoVITS api_v2
import io
import os
import wave
import urllib.error
import urllib.parse
import urllib.request

from fastapi import FastAPI, Request, Response
from fastapi.middleware.cors import CORSMiddleware

KEY = os.environ["VOICE_KEY"]
REF_WAV = os.environ["REF_WAV"]
REF_TXT = os.environ["REF_TXT"]


VOL_FILE = os.environ.get("VOL_FILE", "/content/drive/MyDrive/lilith_vol.txt")


def volume():
    # 音量倍率（ref.sh vol 0.5 會寫這個檔），每次都重新讀
    try:
        return max(0.05, min(3.0, float(open(VOL_FILE).read().strip())))
    except Exception:
        return 1.0


def scale_wav(data, vol):
    # 每句先把音量拉到一樣大（避免忽大忽小），再乘上設定的倍率
    try:
        import numpy as np

        with wave.open(io.BytesIO(data)) as w:
            params = w.getparams()
            frames = w.readframes(w.getnframes())
        if params.sampwidth != 2:
            return data
        a = np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768
        loud = np.abs(a) > 0.02  # 只看有聲音的部分，不算停頓
        rms = float(np.sqrt(np.mean(a[loud] ** 2))) if loud.any() else 0.0
        if rms > 1e-4:
            # 目標大約 -20 dBFS，但最多只放大 2 倍，避免把雜音放得很大聲
            a = a * min(2.0, max(0.25, 0.1 / rms))
        a = a * vol
        peak = float(np.max(np.abs(a))) if a.size else 0.0
        if peak > 0.95:
            a = a * (0.95 / peak)
        out = io.BytesIO()
        with wave.open(out, "wb") as w:
            w.setparams(params)
            w.writeframes((a * 32767).astype(np.int16).tobytes())
        return out.getvalue()
    except Exception:
        return data


_cc = None


def to_simplified(text):
    # 模型是用簡體字台詞訓練的，繁體字有時會念錯，所以先轉成簡體
    global _cc
    try:
        if _cc is None:
            import opencc

            _cc = opencc.OpenCC("t2s")
        return _cc.convert(text)
    except Exception:
        return text


def detect_lang(text):
    # 自動判斷：全中文 zh、全英文 en、中英混合 auto
    has_cjk = any("\u4e00" <= c <= "\u9fff" for c in text)
    has_latin = any(c.isascii() and c.isalpha() for c in text)
    if has_cjk and has_latin:
        return "auto"
    return "zh" if has_cjk else "en"


def prompt_text():
    # 每次都重新讀，換參考音檔（ref.sh）後不用重啟
    return open(REF_TXT, encoding="utf-8").read().strip()

BACKEND = os.environ.get("BACKEND", "http://127.0.0.1:9880")

app = FastAPI()
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])


@app.get("/health")
def health():
    return {"ok": True}


@app.get("/tts")
def tts(text: str, request: Request, key: str = ""):
    if (request.headers.get("x-key") or key) != KEY:
        return Response("金鑰不對", status_code=403)
    text = text.strip()[:1000]
    if not text:
        return Response("沒有文字", status_code=400)
    lang = detect_lang(text)
    q = urllib.parse.urlencode(
        dict(
            text=to_simplified(text) if lang != "en" else text,
            text_lang=lang,
            ref_audio_path=REF_WAV,
            prompt_text=prompt_text(),
            prompt_lang="zh",
            text_split_method="cut5",
            batch_size=1,
            media_type="wav",
            streaming_mode="false",
            # 比較穩定、比較不會念錯的取樣設定（可用環境變數調整）
            top_k=os.environ.get("TTS_TOP_K", "5"),
            top_p=os.environ.get("TTS_TOP_P", "1"),
            temperature=os.environ.get("TTS_TEMP", "0.6"),
            repetition_penalty=os.environ.get("TTS_REP", "1.35"),
            seed=os.environ.get("TTS_SEED", "42"),
        )
    )
    try:
        with urllib.request.urlopen(f"{BACKEND}/tts?{q}", timeout=300) as r:
            data = r.read()
    except urllib.error.HTTPError as e:
        return Response(e.read(), status_code=500)
    except Exception as e:
        return Response(str(e), status_code=502)
    return Response(scale_wav(data, volume()), media_type="audio/wav")
