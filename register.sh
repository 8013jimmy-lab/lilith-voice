#!/bin/bash
# 把連線碼直接送到網站，不用手動貼。
# 第一次設定（Colab 終端機，只要做一次）：bash /content/lilith-voice/register.sh setup 你的網站密碼
# 之後 rvc.sh / voice.sh / code.sh 會自動呼叫：bash register.sh "網址|金鑰"
CONF=/content/drive/MyDrive/lilith_cache/site.conf
SITE=https://lilith-assistant.netlify.app
if [ "$1" = "setup" ]; then
  [ -n "$2" ] || { echo "=== 用法：bash register.sh setup 你的網站密碼 ==="; exit 1; }
  mkdir -p "$(dirname $CONF)"; printf 'SITE=%s\nPW=%s\n' "${3:-$SITE}" "$2" > $CONF; chmod 600 $CONF
  echo "=== 已存好，之後啟動會自動連上網站 ==="; exit 0
fi
[ -f $CONF ] || { echo "=== 還沒設定自動連線：請把連線碼貼到網站（或執行 register.sh setup 密碼）==="; exit 1; }
. $CONF
CODE="$1"
R=$(curl -s -m 15 -X POST "$SITE/api/voice" -H "content-type: application/json" -H "x-password: $PW" \
  --data "$(printf '{"code":"%s"}' "$CODE")")
if echo "$R" | grep -q '"url"'; then echo "=== ✅ 已自動連上網站，直接跟她講話就好 ==="
else echo "=== 自動連線失敗（$R），請手動把連線碼貼到網站 ==="; exit 1; fi
