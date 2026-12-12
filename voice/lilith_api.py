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
    if abs(vol - 1.0) < 0.01:
        return data
    try:
        import numpy as np

        with wave.open(io.BytesIO(data)) as w:
            params = w.getparams()
            frames = w.readframes(w.getnframes())
        if params.sampwidth != 2:
            return data
        a = np.frombuffer(frames, dtype=np.int16).astype(np.float32) * vol
        out = io.BytesIO()
        with wave.open(out, "wb") as w:
            w.setparams(params)
            w.writeframes(np.clip(a, -32768, 32767).astype(np.int16).tobytes())
        return out.getvalue()
    except Exception:
        return data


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
    q = urllib.parse.urlencode(
        dict(
            text=text,
            text_lang="zh",
            ref_audio_path=REF_WAV,
            prompt_text=prompt_text(),
            prompt_lang="zh",
            text_split_method="cut5",
            batch_size=1,
            media_type="wav",
            streaming_mode="false",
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
