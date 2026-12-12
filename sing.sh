#!/bin/bash
# 讓 Lilith 唱歌：第 1 步，分離人聲與伴奏（在 Colab「終端機」執行）
# 用法：bash /content/lilith-voice/sing.sh
# 歌曲放在 雲端硬碟/Song/ 裡（mp3/m4a/wav/flac），預設處理最新的一首；也可以指定：bash sing.sh "/content/drive/MyDrive/Song/xxx.mp3"
set -e
SONG="$1"
if [ -z "$SONG" ]; then
  SONG=$(ls -t /content/drive/MyDrive/Song/*.{mp3,m4a,wav,flac} 2>/dev/null | head -1)
fi
[ -f "$SONG" ] || { echo "=== 找不到歌曲，請把歌放進 雲端硬碟/Song/ ==="; exit 1; }
echo "=== 歌曲：$SONG ==="

OUT=/content/song
mkdir -p $OUT
if [ ! -x /content/sepenv/bin/audio-separator ]; then
  echo "=== 安裝人聲分離工具（約 2-3 分鐘）==="
  python3 -m venv /content/sepenv
  /content/sepenv/bin/pip install -q "audio-separator[gpu]"
fi

echo "=== 分離人聲與伴奏（約 1-3 分鐘）==="
rm -f $OUT/*
cp "$SONG" $OUT/input.${SONG##*.}
cd $OUT && /content/sepenv/bin/audio-separator $OUT/input.${SONG##*.} --output_dir $OUT --output_format WAV > $OUT/sep.log 2>&1 || { tail -20 $OUT/sep.log; exit 1; }
V=$(ls $OUT/*Vocals*.wav | head -1)
I=$(ls $OUT/*Instrumental*.wav | head -1)
mv "$V" $OUT/vocals.wav
mv "$I" $OUT/instrumental.wav

mkdir -p /content/Applio/assets/audios
cp $OUT/vocals.wav /content/Applio/assets/audios/lilith_song_vocals.wav
date +%s > $OUT/.stamp
echo "=== 完成！人聲已放進 Applio：lilith_song_vocals.wav ==="
echo "=== 接著到 Applio 的 Convert Audio 轉換，轉完再執行 bash /content/lilith-voice/mix.sh ==="
