#!/bin/bash
# 重新建立網站語音伺服器的連結，並印出新的連線碼（語音伺服器要已經在跑）
# 用法（Colab 終端機）：bash /content/lilith-voice/code.sh
PID=$(pgrep -f "uvicorn (lilith_api|rvc_api)" | head -1)
[ -n "$PID" ] || { echo "=== 語音伺服器沒在跑，請重新執行 voice.sh ==="; exit 1; }
KEY=$(tr '\0' '\n' < /proc/$PID/environ | grep '^VOICE_KEY=' | cut -d= -f2)
bash /content/lilith-voice/tunnel.sh 9890 > /dev/null
U=$(cat /content/url_9890.txt)
[ -n "$U" ] || { echo "=== 連結建立失敗，過幾分鐘再試一次 ==="; exit 1; }
echo "=== 連線碼（整行複製，貼到網站）: $U|$KEY ==="
[ -n "$U" ] && bash /content/lilith-voice/register.sh "$U|$KEY"
