#!/bin/bash
# 給網站用的 Isla 語音伺服器（Colab）
# 用法（先連接雲端硬碟）：!bash /content/lilith-voice/voice.sh 2>&1 | tee /content/voice.log | grep --line-buffered "==="
# 跑完會印出「連線碼」，貼到網站上即可

cd /content
echo "=== 1/6 檢查 GPU ==="
nvidia-smi -L || echo "=== 警告：沒有 GPU，請把執行階段改成 T4 ==="
D=/content/drive/MyDrive/lilith_models
[ -d $D ] || { echo "=== 錯誤：找不到 雲端硬碟/lilith_models，請先連接雲端硬碟 ==="; exit 1; }

CACHE_DIR=/content/drive/MyDrive/lilith_cache
CACHE=$CACHE_DIR/gsv_env.tar
if [ ! -f /content/.gsv_installed ] && [ -f $CACHE ] && [ "$REBUILD" != "1" ]; then
  echo "=== 2/6 從雲端硬碟還原環境（快速啟動，約 3-8 分鐘）==="
  cp $CACHE /content/gsv_env.tar && tar -xf /content/gsv_env.tar -C / && rm -f /content/gsv_env.tar
  [ -x /opt/conda/envs/gsv/bin/python ] && [ -d /content/GPT-SoVITS ] && touch /content/.gsv_installed || echo "=== 還原失敗，改成完整安裝 ==="
fi
[ -f /content/.gsv_installed ] || echo "=== 2/6 安裝環境（約 10-15 分鐘）==="
[ -d /opt/conda ] || { wget -q https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh -O /content/mf.sh && bash /content/mf.sh -b -p /opt/conda; }
source /opt/conda/bin/activate
[ -d /opt/conda/envs/gsv ] || conda create -y -q -n gsv "python=3.10.*=*_cpython"
echo "python 3.10.* *_cpython" > /opt/conda/envs/gsv/conda-meta/pinned
conda activate gsv
E=/opt/conda/envs/gsv
NEED_CACHE=0
if [ ! -f /content/.gsv_installed ]; then
  [ -d /content/GPT-SoVITS ] || git clone -q --depth 1 https://github.com/RVC-Boss/GPT-SoVITS.git /content/GPT-SoVITS
  cd /content/GPT-SoVITS
  sed -i '/opencc/d;/^torchaudio/d' requirements.txt
  bash install.sh --device CU126 --source HF
  pip install -q "opencc==1.1.6" "fastapi==0.115.6" "starlette<0.42" resampy uvicorn
  pip uninstall -y -q torchaudio
  pip install -q torchaudio --index-url https://download.pytorch.org/whl/cu126
  touch /content/.gsv_installed
  NEED_CACHE=1
fi
export LD_LIBRARY_PATH=$E/lib:$LD_LIBRARY_PATH MPLBACKEND=Agg

echo "=== 3/6 準備參考音檔 ==="
REF_WAV=/content/drive/MyDrive/lilith_ref.wav
REF_TXT=/content/drive/MyDrive/lilith_ref.txt
if [ ! -f $REF_WAV ] || [ ! -f $REF_TXT ]; then
  PY=$E/bin/python bash /content/lilith-voice/data.sh
  $E/bin/python - <<'EOF'
import shutil, soundfile as sf
rows = [l.strip().split('|') for l in open('/content/lilith/transcript.list', encoding='utf-8')]
for r in rows:
    if len(r) < 2 or not r[-1].strip():
        continue
    n = r[0].split('/')[-1]
    p = '/content/lilith/Voice_cut/' + n
    try:
        d = sf.info(p).duration
    except Exception:
        continue
    if 4 <= d <= 8:
        shutil.copy(p, '/content/drive/MyDrive/lilith_ref.wav')
        open('/content/drive/MyDrive/lilith_ref.txt', 'w', encoding='utf-8').write(r[-1].strip())
        print('=== 參考台詞：', r[-1].strip(), '===')
        break
EOF
fi
echo "=== 參考台詞：$(cat $REF_TXT) ==="

echo "=== 4/6 啟動 GPT-SoVITS API ==="
cd /content/GPT-SoVITS
pkill -f api_v2.py; pkill -f lilith_api; sleep 2
setsid nohup python api_v2.py -a 127.0.0.1 -p 9880 -c GPT_SoVITS/configs/tts_infer.yaml > /content/api_v2.log 2>&1 < /dev/null &
for i in $(seq 1 60); do curl -s -o /dev/null http://127.0.0.1:9880/docs && break; sleep 5; done
G=$(ls -v $D/GPT_weights_v2Pro/*.ckpt | tail -1)
# 英文模式（ref.sh lang en）：前段改用原本會講英文的預訓練模型，音色還是 Isla
if [ "$(cat /content/drive/MyDrive/lilith_lang.txt 2>/dev/null)" = "en" ]; then
  PRE=$(ls /content/GPT-SoVITS/GPT_SoVITS/pretrained_models/s1v3.ckpt 2>/dev/null || ls /content/GPT-SoVITS/GPT_SoVITS/pretrained_models/*s1*.ckpt 2>/dev/null | head -1)
  [ -n "$PRE" ] && G=$PRE && echo "=== 英文模式：使用預訓練的前段模型 ==="
fi
S=$(ls -v $D/SoVITS_weights_v2Pro/*.pth | tail -1)
curl -s -G http://127.0.0.1:9880/set_gpt_weights --data-urlencode "weights_path=$G" > /dev/null
curl -s -G http://127.0.0.1:9880/set_sovits_weights --data-urlencode "weights_path=$S" > /dev/null
echo "=== 模型：$(basename "$G") / $(basename "$S") ==="

echo "=== 5/6 啟動網站用的語音伺服器 ==="
VOICE_KEY=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
VOICE_KEY=$VOICE_KEY REF_WAV=$REF_WAV REF_TXT=$REF_TXT setsid nohup python -m uvicorn lilith_api:app --app-dir /content/lilith-voice/voice --host 0.0.0.0 --port 9890 > /content/lilith_api.log 2>&1 < /dev/null &
sleep 5
echo "=== 語音伺服器狀態碼: $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9890/health) ==="

echo "=== 6/6 建立連結 ==="
bash /content/lilith-voice/tunnel.sh 9890 | grep -v "連結（"
U=$(cat /content/url_9890.txt)
[ -n "$U" ] || echo "=== 連結建立失敗：過幾分鐘在終端機執行 bash /content/lilith-voice/code.sh ===" 
echo "=== 連線碼（整行複製，貼到網站）: $U|$VOICE_KEY ==="
[ -n "$U" ] && bash /content/lilith-voice/register.sh "$U|$VOICE_KEY"

# 第一次完整安裝後，把環境打包存到雲端硬碟，下次快速啟動（在背景進行，不影響使用）
if [ "$NEED_CACHE" = "1" ] && { [ ! -f $CACHE ] || [ "$REBUILD" = "1" ]; }; then
  echo "=== 背景打包環境到雲端硬碟（約 10 分鐘，這段時間 Colab 先不要關）==="
  mkdir -p $CACHE_DIR
  setsid nohup bash -c "conda clean -y -q -a >/dev/null 2>&1; rm -rf /root/.cache/pip; tar -cf /content/gsv_env.tar --exclude=content/GPT-SoVITS/logs -C / opt/conda content/GPT-SoVITS && cp /content/gsv_env.tar $CACHE.tmp && mv $CACHE.tmp $CACHE && rm -f /content/gsv_env.tar && echo done > /content/cache_done" > /content/cache.log 2>&1 < /dev/null &
fi
