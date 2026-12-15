# Vesper 交接筆記（給接手的 Claude / Duet）— 2026-12-15

## 專案
- 私人 AI 夥伴 Vesper（中文名 昏星），使用者在台中，繁體中文溝通。
- 網站／API：lilith-assistant.netlify.app（Netlify siteId 1098f055-fbd9-4b0a-ae7f-71081e7ef9d1）
- GitHub：8013jimmy-lab/lilith-voice
  - netlify/functions/api.mjs：大腦（Claude Haiku 5.5，REPLY_LANG=en），記憶、歌曲快取、早安簡報
  - ios/App：原生 App（Core ML RVC 轉音，NotifySpeakIntent「Vesper 通知念」＋字幕通知）
  - shortcuts/：捷徑產生器（make_greet / make_morning / make_photo / make_more.py）
- 捷徑由 Python 產生未簽名檔，使用者在 Mac 上 `shortcuts sign --mode anyone` 後 AirDrop 匯入。

## 規則（一定要遵守）
- 不要在對話中重複網站密碼；截圖有密碼要提醒刪除。不要逼他換密碼。
- API 金鑰只放 Netlify 環境變數，不寫進 repo、App、對話。
- 聲音模型和產生的音檔不要公開。
- LINE 草稿要他確認才送。
- 推送 site/、netlify/、package.json 會觸發 Netlify 部署（15 點），先問他。只動 ios/、shortcuts/ 不會部署。
- 學校 Wi‑Fi 會攔 TLS：不要叫他裝憑證或描述檔。
- TronClass 行事曆訂閱連結含金鑰，不要叫他貼出來。
- 不要再建議他用 Siri 叫 Vesper（他明確說不要）。

## 今天完成
- 7A 放歌先開網址再講話；7B 找過的歌記在 blob「songcache」，下次不用 web_search
- 早安簡報每天帶一句天氣；防重複觸發鎖（vesper_lock.txt，介於 -5 和 5 秒）
- 新捷徑：回家、到學校、出門（可能下雨才通知）、低電量（自動化設 50%，捷徑文字寫 20%，要對齊）、充電（記 bed 時間）、番茄鐘
- 創課行事曆他已用 Duet 放進行事曆
- Netflix／YouTube 直接播：app 工具多了 url 參數；Netflix 用 netflix.com/watch/<id>（六人行 70153404，已測成功；Netflix 只剩一個使用者所以不會跳選擇畫面），YouTube 用 watch?v=。找過的存在 blob「songcache」（{q, url} 或 {q, id}）
- 她記住自己：shape_self 工具 → blob「traits」（上限 200），疊在人設後面，衝突以這裡為準
- 記憶分四級：背景 > 習慣 > 喜好 > 雜事（remember / shape_self 都要給 level）；超過上限先刪雜事、同級刪最舊。memory 上限 500
- forget 工具：做完／取消的事直接刪（例：洗衣服 → 衣服洗完了）
- 人設＋記憶一起放進提示快取（cachePrefix = persona.length + memRule.length）
- API：/api/memory、/api/traits（GET 看、POST 整份取代）、/api/self（給捷徑看的分級純文字）
- 捷徑「Vesper 記得什麼」已產生，但他說不需要看（給她看就好）

## 待辦／正在討論
- 按需回想已完成（12/15）：背景＋習慣永遠帶（快取）；喜好＋雜事用二字詞重疊挑 30 條＋最近 10 條（recallMemories）。memory 上限 3000
- 滑 Reels：Vesper 做不到（不能操作別的 App）。建議用語音控制的自訂手勢「下一個／上一個」或背面輕點
- 媒體控制：Netflix 有出現在「正在播放」，暫停／繼續可用；下一首對 Netflix 無效（只有 ±10 秒）。可考慮加快轉／倒轉指令
- 想要「熄屏＋用 AirPods 叫她、不經過 Siri」。結論：只能改 App：
  1. 背景喚醒詞「嘿 Vesper」（沒放音樂用 AirPods 麥克風，放音樂改手機麥克風，避免藍牙通話音質；iOS 26 有高品質藍牙錄音選項可試）
  2. 或背景動作感測器手勢（握著手機轉兩下手腕）— 不用常開麥克風，較省電
  - 叫出後整段對話在 App 內完成（錄音→辨識→/api/chat→RVC 播放）；背景不能開別的 App，需要時改發通知
  - 暫停可用搶音訊讓 YouTube Music 停；切歌用耳機柄
- 12/20 晚上 8 點：Xcode 重新簽 App（免費簽署約 12/21 到期）
- 他還沒跟 Vesper 說「記住，我住在台中，不是台北」
- 想做：分享 IG Reels 連結給她（抓封面＋貼文文字，要部署）
- 點子清單見 shortcuts/IDEAS.md

## 12/15 晚上：板子／藍牙滑鼠方向（交給 Duet）
- 他用舊手機 OPPO Reno2 Z 裝「Serverless Bluetooth Keyboard & Mouse」當 iPhone 的藍牙滑鼠（iPhone 開輔助觸控），已連上，游標可動
- 想法：OPPO 裝 MacroDroid，Webhook 觸發 →在觸控板畫面執行手勢；Vesper 伺服器加「裝置指令」工具（next_reel、throw_ball）去呼叫 Webhook（Webhook 網址放環境變數，不進 repo）
- 寶可夢丟球：他選擇用**分身帳號**玩（已告知違反 Niantic 條款、可能被封）。只做「進入遭遇後丟球」：撞左下角歸位 → 固定位移到球 → 按住快速上拖。追蹤速度固定在中間。地圖上找寶可夢需要看螢幕（鏡頭／螢幕廣播／截圖），難度與封號風險都高，先不做
- Duet 提議 App 加「螢幕廣播」擴充，讓 Vesper 看到他在看的東西（Netflix 會黑畫面）
