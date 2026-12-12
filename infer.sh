#!/bin/bash
# Lilith 語音：從雲端硬碟載入訓練好的模型，直接開啟推理介面（不用重新訓練）
# 用法（Colab，先連接雲端硬碟）：!bash infer.sh 2>&1 | tee /content/infer.log | grep --line-buffered "==="

cd /content
echo "=== 1/5 檢查 GPU ==="
nvidia-smi -L || echo "=== 警告：沒有 GPU，請把執行階段改成 T4 ==="
[ -d /content/drive/MyDrive/lilith_models ] || echo "=== 警告：找不到 雲端硬碟/lilith_models，請先連接雲端硬碟 ==="

echo "=== 2/5 安裝環境 ==="
[ -d /opt/conda ] || { wget -q https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh -O /content/mf.sh && bash /content/mf.sh -b -p /opt/conda; }
source /opt/conda/bin/activate
[ -d /opt/conda/envs/gsv ] || conda create -y -q -n gsv "python=3.10.*=*_cpython"
echo "python 3.10.* *_cpython" > /opt/conda/envs/gsv/conda-meta/pinned
conda activate gsv
E=/opt/conda/envs/gsv
[ -d /content/GPT-SoVITS ] || git clone -q --depth 1 https://github.com/RVC-Boss/GPT-SoVITS.git /content/GPT-SoVITS
cd /content/GPT-SoVITS
sed -i '/opencc/d;/^torchaudio/d' requirements.txt

echo "=== 3/5 安裝套件（約 10-15 分鐘）==="
bash install.sh --device CU126 --source HF
pip install -q "opencc==1.1.6" "fastapi==0.115.6" "starlette<0.42" resampy
pip uninstall -y -q torchaudio
pip install -q torchaudio --index-url https://download.pytorch.org/whl/cu126

echo "=== 4/5 載入雲端硬碟裡的模型 ==="
D=/content/drive/MyDrive/lilith_models
for w in SoVITS_weights_v2Pro GPT_weights_v2Pro; do rm -rf /content/GPT-SoVITS/$w; ln -s $D/$w /content/GPT-SoVITS/$w; done
G=$(ls -v $D/GPT_weights_v2Pro/*.ckpt | tail -1)
S=$(ls -v $D/SoVITS_weights_v2Pro/*.pth | tail -1)
echo "=== GPT: $(basename "$G") / SoVITS: $(basename "$S") ==="

echo "=== 5/5 啟動推理介面與連結 ==="
pkill -f inference_webui; pkill -f cloudflared
export LD_LIBRARY_PATH=$E/lib:$LD_LIBRARY_PATH MPLBACKEND=Agg gpt_path=$G sovits_path=$S version=v2Pro is_half=True language=zh_CN
setsid nohup python GPT_SoVITS/inference_webui.py zh_CN > /content/infer_webui.log 2>&1 < /dev/null &
[ -f /content/cloudflared ] || { wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /content/cloudflared && chmod +x /content/cloudflared; }
sleep 60
echo "=== 推理介面狀態碼: $(curl -s -o /dev/null -w '%{http_code}' http://localhost:9872) ==="
bash /content/lilith-voice/tunnel.sh 9872
