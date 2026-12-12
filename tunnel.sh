#!/bin/bash
# 幫某個連接埠建立 Cloudflare 臨時連結，失敗會自動重試
# 用法：bash tunnel.sh 9872
PORT=${1:-9872}
LOG=/content/cf_$PORT.log
[ -f /content/cloudflared ] || { wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /content/cloudflared && chmod +x /content/cloudflared; }
U=""
for i in 1 2 3 4 5 6 7 8; do
  pkill -f "localhost:$PORT"; sleep 2
  setsid nohup /content/cloudflared tunnel --url http://localhost:$PORT > $LOG 2>&1 < /dev/null &
  sleep 25
  U=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' $LOG | head -1)
  [ -n "$U" ] && break
  echo "=== 連結第 $i 次失敗，60 秒後重試 ==="
  sleep 60
done
echo "=== 連結（連接埠 $PORT）: $U ==="
