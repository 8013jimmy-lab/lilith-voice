#!/bin/bash
# 幫某個連接埠建立臨時公開連結：先試 Cloudflare，失敗太多次就改用 localhost.run
# 用法：bash tunnel.sh 9890   （網址會寫到 /content/url_9890.txt）
PORT=${1:-9872}
LOG=/content/cf_$PORT.log
OUT=/content/url_$PORT.txt
rm -f $OUT
[ -f /content/cloudflared ] || { wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /content/cloudflared && chmod +x /content/cloudflared; }
pkill -f "localhost:$PORT"
U=""
for i in 1 2 3; do
  setsid nohup /content/cloudflared tunnel --url http://localhost:$PORT > $LOG 2>&1 < /dev/null &
  for t in $(seq 1 25); do
    U=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' $LOG | head -1)
    [ -n "$U" ] && break; grep -q 429 $LOG && break; sleep 1
  done
  [ -n "$U" ] && break
  pkill -f "cloudflared tunnel --url http://localhost:$PORT"
  grep -q 429 $LOG && echo "=== Cloudflare 暫時拒絕（太多人在用）===" || echo "=== Cloudflare 第 $i 次失敗 ==="
  sleep 10
done
if [ -z "$U" ]; then
  echo "=== 改用 localhost.run 建立連結 ==="
  for i in 1 2 3; do
    LR=/content/lr_$PORT.log
    setsid nohup ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30 \
      -o ExitOnForwardFailure=yes -R 80:localhost:$PORT nokey@localhost.run > $LR 2>&1 < /dev/null &
    for t in $(seq 1 20); do
      U=$(grep -o 'https://[a-z0-9.-]*\.lhr\.life' $LR | head -1); [ -n "$U" ] && break; sleep 1
    done
    [ -n "$U" ] && break
    pkill -f "localhost:$PORT nokey@localhost.run"
    sleep 5
  done
fi
echo "$U" > $OUT
echo "=== 連結（連接埠 $PORT）: $U ==="
