#!/bin/bash
# 換 Lilith 的參考音檔（GPT-SoVITS 會模仿參考音檔的語氣）。在 Colab「終端機」執行，語音伺服器要先開著。
# 用法：
#   bash /content/lilith-voice/ref.sh        挑 10 句比較平靜的候選，放到 雲端硬碟/lilith_ref_candidates/ 讓你試聽
#   bash /content/lilith-voice/ref.sh 3      改用第 3 句當參考音檔（連線碼不會變）
#   bash /content/lilith-voice/ref.sh back   換回上一個參考音檔
#   bash /content/lilith-voice/ref.sh vol 0.5  她的音量（1 = 原本，0.5 = 一半，1.5 = 大一點）
#   bash /content/lilith-voice/ref.sh lang en  英文模式（念英文比較穩）；lang zh 換回中文
set -e
PY=/opt/conda/envs/gsv/bin/python
[ -x $PY ] || PY=python3
DRIVE=/content/drive/MyDrive
CAND=$DRIVE/lilith_ref_candidates
REF_WAV=$DRIVE/lilith_ref.wav
REF_TXT=$DRIVE/lilith_ref.txt

restart_api() {
  # 用同一把金鑰重啟網站語音伺服器（連接埠和連線碼都不變）
  PID=$(pgrep -f "uvicorn lilith_api" | head -1)
  if [ -n "$PID" ]; then
    KEY=$(tr '\0' '\n' < /proc/$PID/environ | grep '^VOICE_KEY=' | cut -d= -f2)
    kill $PID; sleep 2
    source /opt/conda/bin/activate gsv 2>/dev/null || true
    VOICE_KEY=$KEY REF_WAV=$REF_WAV REF_TXT=$REF_TXT setsid nohup python -m uvicorn lilith_api:app \
      --app-dir /content/lilith-voice/voice --host 0.0.0.0 --port 9890 > /content/lilith_api.log 2>&1 < /dev/null &
    sleep 5
    echo "=== 語音伺服器已重啟（狀態碼 $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9890/health)），連線碼不變 ==="
  else
    echo "=== 語音伺服器沒有在跑；下次執行 voice.sh 就會用新的參考音檔 ==="
  fi
}

if [ "$1" = "lang" ]; then
  L=${2:-zh}
  echo "$L" > $DRIVE/lilith_lang.txt
  if [ "$L" = "en" ]; then
    G=$(ls /content/GPT-SoVITS/GPT_SoVITS/pretrained_models/s1v3.ckpt 2>/dev/null || ls /content/GPT-SoVITS/GPT_SoVITS/pretrained_models/*s1*.ckpt 2>/dev/null | head -1)
  else
    G=$(ls -v $DRIVE/lilith_models/GPT_weights_v2Pro/*.ckpt | tail -1)
  fi
  [ -n "$G" ] || { echo "=== 找不到模型檔 ==="; exit 1; }
  R=$(curl -s -G http://127.0.0.1:9880/set_gpt_weights --data-urlencode "weights_path=$G")
  echo "=== 語言模式：$L（前段模型 $(basename $G)）$R ==="
  echo "=== 記得 Netlify 的 REPLY_LANG 也要設成一樣（en 或刪掉）==="
  exit 0
fi

if [ "$1" = "vol" ]; then
  [ -n "$2" ] || { echo "=== 用法：bash ref.sh vol 0.5 ==="; exit 1; }
  echo "$2" > $DRIVE/lilith_vol.txt
  echo "=== 音量設為 $2 倍 ==="
  restart_api
  exit 0
fi

if [ "$1" = "back" ]; then
  [ -f $DRIVE/lilith_ref_old.wav ] || { echo "=== 沒有上一個參考音檔 ==="; exit 1; }
  cp $DRIVE/lilith_ref_old.wav $REF_WAV; cp $DRIVE/lilith_ref_old.txt $REF_TXT
  echo "=== 已換回：$(cat $REF_TXT) ==="
  restart_api; exit 0
fi

if [ -n "$1" ]; then
  N=$(printf "%02d" "$((10#$1))")
  [ -f $CAND/$N.wav ] || { echo "=== 找不到第 $1 句，請先執行 bash ref.sh ==="; exit 1; }
  TXT=$(grep -F "$N|" $CAND/list.txt | head -1 | cut -d'|' -f2-)
  [ -n "$TXT" ] || { echo "=== 清單裡找不到第 $1 句的台詞，請重新執行 bash ref.sh ==="; exit 1; }
  [ -s $REF_TXT ] && cp $REF_WAV $DRIVE/lilith_ref_old.wav && cp $REF_TXT $DRIVE/lilith_ref_old.txt
  cp $CAND/$N.wav $REF_WAV
  printf "%s\n" "$TXT" > $REF_TXT
  echo "=== 參考音檔換成第 $1 句：$(cat $REF_TXT) ==="
  restart_api
  echo "=== 不喜歡的話：bash /content/lilith-voice/ref.sh back ==="
  exit 0
fi

[ -f /content/lilith/transcript.list ] || PY=$PY bash /content/lilith-voice/data.sh
mkdir -p $CAND && rm -f $CAND/*
$PY - "$CAND" <<'EOF'
import re, shutil, sys
import soundfile as sf
out = sys.argv[1]
calm = "嗯慢記得休息沒關係在這裡乖晚安睡陪等你看好想輕"
loud = "！!？?哈嘻呀啊哇嘲笑吵罵死"
rows = []
for line in open('/content/lilith/transcript.list', encoding='utf-8'):
    r = line.strip().split('|')
    if len(r) < 2 or not r[-1].strip():
        continue
    text = r[-1].strip()
    p = '/content/lilith/Voice_cut/' + r[0].split('/')[-1]
    try:
        d = sf.info(p).duration
    except Exception:
        continue
    if not 3.5 <= d <= 9 or any(c in text for c in loud):
        continue
    score = sum(c in text for c in calm) + (1 if 4 <= d <= 7 else 0)
    rows.append((score, d, p, text))
rows.sort(key=lambda x: (-x[0], abs(x[1] - 5.5)))
with open(out + '/list.txt', 'w', encoding='utf-8') as f:
    for i, (s, d, p, text) in enumerate(rows[:10], 1):
        shutil.copy(p, f'{out}/{i:02d}.wav')
        f.write(f'{i:02d}|{text}\n')
        print(f'=== {i:2d}. ({d:.1f} 秒) {text}')
EOF
echo "=== 已放到 雲端硬碟/lilith_ref_candidates/，用手機的雲端硬碟 App 試聽 ==="
echo "=== 選好後執行：bash /content/lilith-voice/ref.sh 編號 ==="
