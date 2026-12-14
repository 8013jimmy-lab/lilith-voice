#!/bin/bash
# iPhone App（Core ML 版）第 1 步：把 Isla 的聲音轉成手機格式，再用手機版流程試聽一句。
# 在 Colab 執行（CPU 就可以）：
#   !bash /content/lilith-voice/ios/coreml.sh 2>&1 | tee /content/coreml.log | grep --line-buffered "==="
# 結果放在 雲端硬碟/lilith_coreml/
DRIVE=/content/drive/MyDrive
A=/content/Applio
OUT=/content/lilith_coreml
PY=$A/.venv/bin/python
TEXT=${1:-"Hi, it's me. I'm running right on your phone now."}

ONLY_TEST=${ONLY_TEST:-0}
ONLY_PITCH=${ONLY_PITCH:-0}
echo "=== 0/4 準備 Applio ==="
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
if ! $PY -c "import coremltools" 2>/dev/null; then
  echo "=== 安裝 coremltools ==="
  $PY -m pip install -q coremltools 2>/dev/null || uv pip install -q coremltools --python $PY
fi
$PY -c "import coremltools, torch; print('=== coremltools', coremltools.__version__, '/ torch', torch.__version__, '===')"

if [ "$ONLY_TEST" = 1 ]; then
  echo "=== 只重跑試聽（模型用雲端硬碟上已轉好的）==="
  rm -rf $OUT && cp -r $DRIVE/lilith_coreml $OUT
elif [ "$ONLY_PITCH" = 1 ]; then
  echo "=== 只加上 RMVPE 音高模型（其他模型用雲端硬碟上已轉好的，約 5 分鐘）==="
  rm -rf $OUT && cp -r $DRIVE/lilith_coreml $OUT && rm -f $OUT/test_*.wav
  cd $A && $PY /content/lilith-voice/ios/export_coreml.py $OUT "$PTH" "$INDEX" --only-pitch || { echo "=== 轉換失敗，錯誤如下（截圖給 Claude）==="; grep -v "^===" /content/coreml.log | grep -E "Error|error|File \"/content/lilith|line [0-9]+, in (forward|_cast|convert)" | tail -8 | sed "s/^/=== /"; exit 1; }
  rm -rf $DRIVE/lilith_coreml && cp -r $OUT $DRIVE/lilith_coreml
else
echo "=== 1/4 轉換模型（約 10-20 分鐘）==="
rm -rf $OUT && mkdir -p $OUT
cd $A && $PY /content/lilith-voice/ios/export_coreml.py $OUT "$PTH" "$INDEX" || { echo "=== 轉換失敗，錯誤如下（截圖給 Claude）==="; grep -v "^===" /content/coreml.log | grep -E "Error|error|File \"/content/lilith|line [0-9]+, in (forward|_cast|convert)" | tail -8 | sed "s/^/=== /"; exit 1; }

echo "=== 2/4 存到雲端硬碟 ==="
rm -rf $DRIVE/lilith_coreml && cp -r $OUT $DRIVE/lilith_coreml
fi

echo "=== 3/4 Aria 念底聲 ==="
cd /content
$PY -m edge_tts --voice en-US-AriaNeural --rate=-5% --text "$TEXT" --write-media /content/coreml_src.mp3 > /content/coreml_tts.log 2>&1
[ -s /content/coreml_src.mp3 ] || { echo "=== Aria 失敗 ==="; tail -5 /content/coreml_tts.log | sed 's/^/=== /'; exit 1; }

echo "=== 4/4 用手機版流程換成 Isla 的聲音 ==="
NAME=test_$(TZ=Asia/Taipei date +%H%M%S).wav
cd $A
if $PY /content/lilith-voice/ios/ref_coreml.py "$PTH" $OUT /content/coreml_src.mp3 $DRIVE/lilith_coreml/$NAME 0.75 0 > /content/coreml_ref.log 2>&1; then
  grep "===" /content/coreml_ref.log
  echo "=== 完成！到 雲端硬碟/lilith_coreml/ 聽 ${NAME%.wav}_rmvpe.wav（手機版）和 _swift.wav（比較用）==="
else
  echo "=== 試聽失敗（模型已經轉好），錯誤如下 ==="; tail -12 /content/coreml_ref.log | sed 's/^/=== /'; exit 1
fi
du -sh $DRIVE/lilith_coreml | sed 's/^/=== 總大小：/; s/$/ ===/'
