#!/bin/bash
# 讓 Lilith 唱歌：第 3 步，把轉換好的 Lilith 人聲和伴奏混在一起（在 Colab「終端機」執行）
# 用法：bash /content/lilith-voice/mix.sh            （自動找 Applio 最新轉出的音檔）
#      bash /content/lilith-voice/mix.sh 檔案.wav    （指定人聲檔）
# 可調音量：VOX=1.2 INST=0.8 bash mix.sh
set -e
OUT=/content/song
[ -f $OUT/instrumental.wav ] || { echo "=== 找不到伴奏，請先執行 sing.sh ==="; exit 1; }
VOC="$1"
if [ -z "$VOC" ]; then
  VOC=$(find /content/Applio/assets/audios /content/Applio/assets -maxdepth 2 -name "*.wav" -newer $OUT/.stamp \
        ! -name "lilith_song_vocals.wav" -printf "%T@ %p\n" 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
fi
[ -f "$VOC" ] || { echo "=== 找不到轉換後的人聲，請先在 Applio 的 Convert Audio 按 Convert ==="; exit 1; }
echo "=== Lilith 人聲：$VOC ==="

VOX=${VOX:-1.0}
INST=${INST:-1.0}
DEST=/content/drive/MyDrive/Song
mkdir -p "$DEST"
NAME="路過人間_Lilith_$(date +%m%d_%H%M).mp3"
ffmpeg -y -loglevel error -i "$VOC" -i $OUT/instrumental.wav -filter_complex \
  "[0:a]aresample=44100,volume=${VOX}[v];[1:a]aresample=44100,volume=${INST}[i];[v][i]amix=inputs=2:duration=longest:normalize=0,alimiter=limit=0.95[m]" \
  -map "[m]" -b:a 256k "$DEST/$NAME"
echo "=== 完成！已存到 雲端硬碟/Song/$NAME ==="
echo "=== 人聲太小：VOX=1.3 bash mix.sh；伴奏太吵：INST=0.7 bash mix.sh ==="
