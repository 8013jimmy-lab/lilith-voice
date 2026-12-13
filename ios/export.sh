#!/bin/bash
# iPhone App 第 1 步：把莉莉絲的聲音模型轉成手機能跑的格式，並試聽一句。
# 在 Colab 執行（CPU 執行階段就可以，不用 GPU）：
#   !bash /content/lilith-voice/ios/export.sh 2>&1 | tee /content/ios_export.log | grep --line-buffered "==="
# 結果放在 雲端硬碟/lilith_ios/
DRIVE=/content/drive/MyDrive
A=/content/Applio
OUT=/content/lilith_ios
PY=$A/.venv/bin/python

echo "=== 0/3 準備 Applio ==="
[ -d $DRIVE/lilith_models/rvc ] || { echo "=== 錯誤：找不到 雲端硬碟/lilith_models/rvc，雲端硬碟有連接嗎？ ==="; exit 1; }
CACHE=$DRIVE/lilith_cache/applio_env.tar
if [ ! -x $PY ] && [ -f $CACHE ]; then
  tar -xf $CACHE -C /
fi
[ -x $PY ] || { echo "=== 錯誤：Applio 還沒裝好，請先跑一次 rvc.sh ==="; exit 1; }
mkdir -p $A/logs/lilith && cp -n $DRIVE/lilith_models/rvc/* $A/logs/lilith/ 2>/dev/null
PTH=$(ls -v $A/logs/lilith/*.pth | grep -v -E '/(G|D)_' | tail -1)
INDEX=$(ls $A/logs/lilith/*.index 2>/dev/null | head -1)
echo "=== 模型：$(basename "$PTH") / $(basename "$INDEX") ==="
$PY -c "import onnx, onnxruntime" 2>/dev/null || $PY -m pip install -q onnx onnxruntime 2>/dev/null \
  || uv pip install -q onnx onnxruntime --python $PY

echo "=== 1/3 轉換模型（約 3-8 分鐘）==="
rm -rf $OUT && mkdir -p $OUT
cd $A && $PY /content/lilith-voice/ios/export_onnx.py $OUT "$PTH" "$INDEX" || { echo "=== 轉換失敗，把上面的錯誤截圖給 Claude ==="; exit 1; }

echo "=== 2/3 試聽：用 Aria 念一句，再換成莉莉絲的聲音 ==="
cd /content
$PY -m edge_tts --voice en-US-AriaNeural --rate=-5% --text "Hi, it's me. I'm running right on your phone now." --write-media /content/ios_test_src.mp3 >/dev/null 2>&1
$PY /content/lilith-voice/ios/ref_infer.py $OUT /content/ios_test_src.mp3 $OUT/test_lilith.wav 0.75 0 \
  || { echo "=== 試聽失敗，把上面的錯誤截圖給 Claude ==="; exit 1; }

echo "=== 3/3 存到雲端硬碟 ==="
rm -rf $DRIVE/lilith_ios && cp -r $OUT $DRIVE/lilith_ios
du -sh $DRIVE/lilith_ios | sed 's/^/=== 總大小：/; s/$/ ===/'
echo "=== 完成！到 雲端硬碟/lilith_ios/test_lilith.wav 聽聽看像不像她 ==="
