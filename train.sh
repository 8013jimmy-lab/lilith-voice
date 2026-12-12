#!/bin/bash
# Lilith 語音：完整安裝 + 準備資料 + 啟動 GPT-SoVITS 訓練介面
# 用法（Colab，先連接雲端硬碟）：!bash train.sh 2>&1 | tee /content/train.log | grep --line-buffered "==="

cd /content
echo "=== 1/8 檢查 GPU ==="
nvidia-smi -L || echo "=== 警告：沒有 GPU，請把執行階段改成 T4 ==="

echo "=== 2/8 安裝 Miniforge 與 Python 3.10 ==="
[ -d /opt/conda ] || { wget -q https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh -O /content/mf.sh && bash /content/mf.sh -b -p /opt/conda; }
source /opt/conda/bin/activate
[ -d /opt/conda/envs/gsv ] || conda create -y -q -n gsv "python=3.10.*=*_cpython"
echo "python 3.10.* *_cpython" > /opt/conda/envs/gsv/conda-meta/pinned
conda activate gsv
E=/opt/conda/envs/gsv

echo "=== 3/8 下載 GPT-SoVITS ==="
[ -d /content/GPT-SoVITS ] || git clone -q --depth 1 https://github.com/RVC-Boss/GPT-SoVITS.git /content/GPT-SoVITS
cd /content/GPT-SoVITS
sed -i '/opencc/d;/^torchaudio/d' requirements.txt

echo "=== 4/8 安裝套件與預訓練模型（最久，約 10-15 分鐘）==="
bash install.sh --device CU126 --source HF
pip install -q "opencc==1.1.6" "fastapi==0.115.6" "starlette<0.42" resampy
pip uninstall -y -q torchaudio
pip install -q torchaudio --index-url https://download.pytorch.org/whl/cu126
export LD_LIBRARY_PATH=$E/lib:$LD_LIBRARY_PATH MPLBACKEND=Agg
python -c "import sys,torch,torchaudio; print('=== 檢查:', sys.implementation.name, torch.__version__, torchaudio.__version__, 'GPU:', torch.cuda.is_available(), '===')"

echo "=== 5/8 下載 Lilith 資料 ==="
for i in 1 2 3 4 5 6 7 8; do
  python -c "from huggingface_hub import snapshot_download; snapshot_download('TraceAI/TheNOexistenceNofyouANDme-Lilith-Chinese', repo_type='dataset', local_dir='/content/lilith', max_workers=1)" > /dev/null 2>&1
  N=$(ls /content/lilith/Voice_cut 2>/dev/null | wc -l)
  echo "=== 第 $i 次：已下載 $N 個音檔 ==="
  [ -f /content/lilith/transcript.list ] && [ "$N" -ge 777 ] && break
  sleep 90
done

echo "=== 6/8 整理標註檔 ==="
cat > /content/prep.py <<'EOF'
import os, shutil
src = '/content/lilith'; dst = '/content/lilith_clean'
os.makedirs(dst, exist_ok=True)
rows = [l.strip().split('|') for l in open(src + '/transcript.list', encoding='utf-8')]
rows = [(os.path.basename(r[0]), r[-1].strip()) for r in rows if len(r) >= 2 and r[-1].strip() and os.path.exists(src + '/Voice_cut/' + os.path.basename(r[0]))]
out = []
for i, (n, t) in enumerate(rows):
    p = f'{dst}/lilith_{i:03d}.wav'
    shutil.copy(src + '/Voice_cut/' + n, p)
    out.append(f'{p}|lilith|zh|{t}')
open('/content/lilith.list', 'w', encoding='utf-8').write('\n'.join(out) + '\n')
print('=== 標註檔完成:', len(out), '筆 ===')
EOF
python /content/prep.py

echo "=== 7/8 設定自動存到雲端硬碟 ==="
D=/content/drive/MyDrive/lilith_models
if [ -d /content/drive/MyDrive ]; then
  for w in SoVITS_weights_v2Pro GPT_weights_v2Pro; do
    mkdir -p $D/$w; rm -rf /content/GPT-SoVITS/$w; ln -s $D/$w /content/GPT-SoVITS/$w
  done
  echo "=== 模型會存到 雲端硬碟/lilith_models ==="
else
  echo "=== 警告：沒連接雲端硬碟，模型不會自動備份 ==="
fi

echo "=== 8/8 啟動訓練介面與連結 ==="
cd /content/GPT-SoVITS
pkill -f "python webui.py"; pkill -f cloudflared
setsid nohup python webui.py zh_CN > /content/webui.log 2>&1 < /dev/null &
[ -f /content/cloudflared ] || { wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /content/cloudflared && chmod +x /content/cloudflared; }
sleep 60
echo "=== WebUI 狀態碼: $(curl -s -o /dev/null -w '%{http_code}' http://localhost:9874) ==="
bash /content/lilith-voice/tunnel.sh 9874
