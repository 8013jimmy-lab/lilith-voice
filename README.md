# lilith-voice

在 Google Colab 上用 GPT-SoVITS 訓練和使用 Lilith 語音模型的腳本。僅供個人使用。

## 每次使用前

1. Colab 執行階段選 **T4 GPU**。
2. 第一格：連接雲端硬碟

```python
from google.colab import drive
drive.mount('/content/drive')
```

3. 第二格：下載這些腳本

```
!rm -rf /content/lilith-voice && git clone -q https://github.com/8013jimmy-lab/lilith-voice.git /content/lilith-voice && echo 下載完成
```

## 直接讓 Lilith 說話（模型已在雲端硬碟）

```
!bash /content/lilith-voice/infer.sh 2>&1 | tee /content/infer.log | grep --line-buffered "==="
```

## 從頭訓練

```
!bash /content/lilith-voice/train.sh 2>&1 | tee /content/train.log | grep --line-buffered "==="
```

## 連結斷了，重新產生

```
!bash /content/lilith-voice/tunnel.sh 9872
```

（推理介面用 9872，訓練介面用 9874）

## 檔案

- `train.sh`：完整安裝、下載資料、整理標註檔、啟動訓練介面
- `infer.sh`：安裝後載入雲端硬碟 `lilith_models` 裡最新的模型，啟動推理介面
- `tunnel.sh`：建立 Cloudflare 臨時連結（自動重試）

## 只下載 Lilith 語音資料（給 Applio / RVC 唱歌用）

```
!bash /content/lilith-voice/data.sh
```

## 私人網站（Netlify）

網站在 `site/`，API 在 `netlify/functions/api.mjs`，用 Netlify 連 GitHub 部署。

Netlify 環境變數：
- `SITE_PASSWORD`：進入網站的密碼
- `INBOX_KEY`：給 Muse 送台詞用的金鑰（跟密碼不同）
- `GEMINI_API_KEY`：聊天用的 Gemini 金鑰（Google AI Studio 申請）
- `GEMINI_MODEL`：選填，預設 `gemini-3.5-flash-lite`

Muse 送台詞：打開 `https://你的網站/inbox?key=INBOX_KEY&text=台詞`（台詞要網址編碼）。
不帶 text 打開，會出現一個輸入框加送出按鈕。

## 網站用的語音伺服器（Colab）

```
!bash /content/lilith-voice/voice.sh 2>&1 | tee /content/voice.log | grep --line-buffered "==="
```

跑完會印出「連線碼」，貼到網站的「貼上新的連線碼」。每次重開 Colab 連線碼都會變。

## 遊戲事件（黑潮撤離）

Netlify 環境變數新增 `GAME_KEY`（給遊戲用的金鑰，勾 secret）。選填 `GAME_RATE`：每分鐘最多幾次，預設 20。

```
POST https://lilith-assistant.netlify.app/game
Header: content-type: application/json
        x-game-key: <GAME_KEY>
Body:   { "event": "ally_down", "detail": "隊友倒地，在東北方 12 公尺", "status": "<#aia-status 文字，選填>" }

回傳 200: { "text": "莉莉絲的一句話", "voice": { "url": "https://xxx.trycloudflare.com", "key": "..." } 或 null }
錯誤:    403 金鑰不對 / 429 太頻繁 / 502 Gemini 失敗，內容 { "error": "..." }
```

拿到 voice 時：`GET {voice.url}/tts?text=<encodeURIComponent(text)>`，header `x-key: {voice.key}`，回傳 audio/wav，直接播放。
voice 為 null（Colab 沒開）時只顯示文字。CORS 已開放。

### 快速啟動
第一次跑 `voice.sh` 完整安裝後，會在背景把環境打包到 `雲端硬碟/lilith_cache/gsv_env.tar`（約 10 分鐘，期間 Colab 不要關；完成時會出現 `/content/cache_done`）。
之後每次跑 `voice.sh` 會直接從雲端硬碟還原，約 3-8 分鐘就能用。
要重新完整安裝並更新打包：`!REBUILD=1 bash /content/lilith-voice/voice.sh ...`
