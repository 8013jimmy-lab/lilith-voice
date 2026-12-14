#!/bin/bash
# 只做試聽（模型已經轉好放在 雲端硬碟/lilith_ios）：
#   !bash /content/lilith-voice/ios/test.sh "要念的英文"
DRIVE=/content/drive/MyDrive
A=/content/Applio
PY=$A/.venv/bin/python
M=$DRIVE/lilith_ios
TEXT=${1:-"Hi, it's me. I'm running right on your phone now."}
NAME=test_$(TZ=Asia/Taipei date +%H%M%S).wav
[ -f $M/lilith.onnx ] || { echo "=== 找不到 雲端硬碟/lilith_ios，要先跑 export.sh ==="; exit 1; }
if [ ! -x $PY ]; then
  echo "=== 還原 Applio（約 3-5 分鐘）==="
  tar -xf $DRIVE/lilith_cache/applio_env.tar -C /
fi
cd /content
echo "=== 1/2 Aria 念底聲 ==="
$PY -m edge_tts --voice en-US-AriaNeural --rate=-5% --text "$TEXT" --write-media /content/ios_test_src.mp3 > /content/ios_tts.log 2>&1
if [ ! -s /content/ios_test_src.mp3 ]; then
  echo "=== Aria 失敗，錯誤如下 ==="; tail -8 /content/ios_tts.log | sed 's/^/=== /'; exit 1
fi
echo "=== 2/2 換成 Isla 的聲音（手機版流程）==="
if $PY /content/lilith-voice/ios/ref_infer.py $M /content/ios_test_src.mp3 $M/$NAME 0.75 0 > /content/ios_ref.log 2>&1; then
  grep "===" /content/ios_ref.log
  echo "=== 完成！到 雲端硬碟/lilith_ios/$NAME 聽聽看（念的是：$TEXT）==="
else
  echo "=== 換聲失敗，錯誤如下（截圖給 Claude）==="; tail -12 /content/ios_ref.log | sed 's/^/=== /'; exit 1
fi
