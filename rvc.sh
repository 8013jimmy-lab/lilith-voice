#!/bin/bash
# 網站語音伺服器（RVC 版）：英文 Aria 念 → 換成 Isla 的音色。在 Colab 執行（先連接雲端硬碟）：
#   !bash /content/lilith-voice/rvc.sh 2>&1 | tee /content/rvc.log | grep --line-buffered "==="
# 調整（Colab 終端機，不用重開）：
#   bash rvc.sh rate 5        語速（-20 慢 ~ +20 快，預設 0）
#   bash rvc.sh voice en-US-JennyNeural   換英文聲音（預設 en-US-AriaNeural）
#   bash rvc.sh vol 0.5       音量
#   bash rvc.sh index 0.6     像 Isla 的程度（0~1，預設 0.75；太高可能有雜音）
DRIVE=/content/drive/MyDrive
A=/content/Applio
case "$1" in
  rate) echo "$2" > $DRIVE/lilith_rvc_rate.txt; echo "=== 語速設為 $2 ==="; exit 0;;
  voice) echo "$2" > $DRIVE/lilith_rvc_voice.txt; echo "=== 聲音設為 $2 ==="; exit 0;;
  vol) echo "$2" > $DRIVE/lilith_vol.txt; echo "=== 音量設為 $2 ==="; exit 0;;
  index) echo "$2" > $DRIVE/lilith_rvc_index_rate.txt; echo "=== Index Rate 設為 $2 ==="; exit 0;;
esac

echo "=== 1/5 檢查 GPU 和雲端硬碟 ==="
nvidia-smi -L || echo "=== 警告：沒有 GPU，請把執行階段改成 T4 ==="
[ -f $DRIVE/lilith_models/rvc/lilith_50e_11300s.pth ] || ls $DRIVE/lilith_models/rvc/*.pth >/dev/null 2>&1 || { echo "=== 錯誤：找不到 雲端硬碟/lilith_models/rvc 的模型，或雲端硬碟沒連接 ==="; exit 1; }

CACHE=$DRIVE/lilith_cache/applio_env.tar
if [ ! -x $A/.venv/bin/python ] && [ -f $CACHE ] && [ "$REBUILD" != "1" ]; then
  echo "=== 2/5 從雲端硬碟還原 Applio（快速啟動）==="
  tar -xf $CACHE -C /
  $A/.venv/bin/python -c "import torch" 2>/dev/null || { echo "=== 還原失敗，改成完整安裝 ==="; rm -rf $A; }
fi
NEED_CACHE=0
if [ ! -x $A/.venv/bin/python ]; then
  echo "=== 2/5 安裝 Applio（約 5-8 分鐘）==="
  cd /content && rm -rf $A && git clone -q https://github.com/IAHispano/Applio.git $A && cd $A
  apt-get -qq update >/dev/null 2>&1; apt-get -qq install -y portaudio19-dev >/dev/null 2>&1
  command -v uv >/dev/null || { curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1; }
  export PATH=$HOME/.local/bin:$HOME/.cargo/bin:$PATH
  uv venv .venv --python 3.12 --seed -q
  uv pip install -q -r requirements.txt --extra-index-url https://download.pytorch.org/whl/cu128 --index-strategy unsafe-best-match --python $A/.venv/bin/python
  $A/.venv/bin/python core.py prerequisites --models --pretraineds-hifigan > /content/applio_prereq.log 2>&1
  NEED_CACHE=1
else
  echo "=== 2/5 Applio 已就緒 ==="
fi

echo "=== 3/5 載入 Isla 的 RVC 模型 ==="
mkdir -p $A/logs/lilith && cp -n $DRIVE/lilith_models/rvc/* $A/logs/lilith/ 2>/dev/null
PTH=$(ls -v $A/logs/lilith/*.pth | grep -v -E '/(G|D)_' | tail -1)
INDEX=$(ls $A/logs/lilith/*.index 2>/dev/null | head -1)
echo "=== 模型：$(basename "$PTH") / $(basename "$INDEX") ==="

echo "=== 4/5 啟動網站用的語音伺服器 ==="
pkill -f "uvicorn lilith_api" ; pkill -f "uvicorn rvc_api"; sleep 1
VOICE_KEY=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
cd $A && VOICE_KEY=$VOICE_KEY RVC_PTH=$PTH RVC_INDEX=$INDEX setsid nohup $A/.venv/bin/python -m uvicorn rvc_api:app \
  --app-dir /content/lilith-voice/voice --host 0.0.0.0 --port 9890 > /content/rvc_api.log 2>&1 < /dev/null &
# 連結跟伺服器同時準備，省時間
bash /content/lilith-voice/tunnel.sh 9890 > /content/tunnel_9890.log 2>&1 &
TPID=$!
for i in $(seq 1 60); do curl -s -o /dev/null http://127.0.0.1:9890/health && break; sleep 1; done
echo "=== 語音伺服器狀態碼: $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9890/health) ==="
# 先念一句熱機（第一次要下載、載入模型，比較慢）
curl -s -o /dev/null -m 180 -G "http://127.0.0.1:9890/tts" --data-urlencode "key=$VOICE_KEY" --data-urlencode "text=Hi." &

echo "=== 5/5 建立連結 ==="
wait $TPID; grep "===" /content/tunnel_9890.log | grep -v "連結（"
U=$(cat /content/url_9890.txt)
[ -n "$U" ] || echo "=== 連結建立失敗：過幾分鐘在終端機執行 bash /content/lilith-voice/code.sh ==="
echo "=== 連線碼（整行複製，貼到網站）: $U|$VOICE_KEY ==="
[ -n "$U" ] && bash /content/lilith-voice/register.sh "$U|$VOICE_KEY"

if [ "$NEED_CACHE" = "1" ]; then
  echo "=== 背景打包 Applio 到雲端硬碟（約 5-10 分鐘，這段時間 Colab 先不要關）==="
  mkdir -p $DRIVE/lilith_cache
  setsid nohup bash -c "tar -cf /content/applio_env.tar --exclude=content/Applio/logs -C / content/Applio root/.local/share/uv && cp /content/applio_env.tar $CACHE.tmp && mv $CACHE.tmp $CACHE && rm -f /content/applio_env.tar && echo done > /content/applio_cache_done" > /content/applio_cache.log 2>&1 < /dev/null &
fi
