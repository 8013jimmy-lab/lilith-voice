# lilith-voice

在 Google Colab 上用 GPT-SoVITS 訓練和使用 Lilith 語音模型的腳本。僅供個人使用。

## 每次使用前

1. Colab 執行階段選 **T4 GPU**。
2. 第一格：連接雲端硬碟

```python
from google.colab import drive
drive.mount('/content/drive')
```

3. 第二格：下載這些腳本（repo 是私人的，需要 GitHub Token，存在 Colab 的「密鑰」裡，名稱 `GH_TOKEN`）

```python
from google.colab import userdata
t = userdata.get('GH_TOKEN')
!rm -rf /content/lilith-voice && git clone -q https://{t}@github.com/8013jimmy-lab/lilith-voice.git /content/lilith-voice && echo 下載完成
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
