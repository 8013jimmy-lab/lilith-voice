#!/bin/bash
# 只下載 Lilith 的語音資料到 /content/lilith/Voice_cut（給 Applio / RVC 訓練用）
# 用法：!bash /content/lilith-voice/data.sh
PY=${PY:-python3}
$PY -c "import huggingface_hub" 2>/dev/null || $PY -m pip install -q huggingface_hub
for i in 1 2 3 4 5 6 7 8; do
  $PY -c "from huggingface_hub import snapshot_download; snapshot_download('TraceAI/TheNOexistenceNofyouANDme-Lilith-Chinese', repo_type='dataset', local_dir='/content/lilith', max_workers=1)" > /dev/null 2>&1
  N=$(ls /content/lilith/Voice_cut 2>/dev/null | wc -l)
  echo "第 $i 次：已下載 $N 個音檔"
  [ "$N" -ge 777 ] && break
  sleep 90
done
echo "資料位置：/content/lilith/Voice_cut"
