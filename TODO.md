# Isla 待辦與想法

## 想法
- [x] **讓她幫我放歌**（2026-12-13；伺服器 music 工具已做好）
  - 說「放周杰倫」「來點放鬆的歌」→ 她用一句話回應，再叫 iPhone 播放
  - 做法：伺服器加一個 `music` 工具（歌名/歌手/心情），捷徑收到 `action=music` 時用「搜尋音樂 / 播放音樂」或開啟音樂 App 的連結
  - 用 YouTube Music（他有 YouTube Premium，沒廣告）

## 還沒做完
- [x] 她自己開口（12/19：ios/App/Nudge.swift；課前、行程前、作業截止前一晚和前 3 小時、捷徑自動化交來的訊息；要開著耳機叫她）
- [x] 捷徑的 📅 行程動作（12/18：捷徑 B 和 App 裡叫她會自己讀手機行事曆）
- [ ] IG（複製文字＋打開 IG）
- [ ] Gmail / Google 雲端硬碟
- [ ] 唱《路過人間》（sing.sh → Applio → mix.sh）
- [ ] 加到主畫面的網頁 App
- [ ] 刪掉 LINE 區塊裡測試用的「快速查看」（在手機的主捷徑裡，不在 App 程式碼）
- [ ] 伺服器拿掉 Gemini 備用部署後，Netlify 的 GEMINI_API_KEY、GEMINI_MODEL、GEMINI_FALLBACK、GEMINI_TIMEOUT 可以刪
