# Vesper 進度報告（給 Duet）— 2026-12-16

## 一句話

螢幕直播（陪看）已經在他的 iPhone 上跑起來了：Vesper 看得到畫面。下一步是把它接到 IG Reels：她看著 Reels 聊天，也能叫舊 OPPO 滑鼠幫他滑。

---

## 1. 螢幕直播（陪看）：可以用了 ✅

- **Broadcast 擴充已經裝上手機。**在直播清單裡顯示為「**Broadcast**」（金星圖示），不是「Vesper」，屬於正常現象。要改名的話：Broadcast target → General → Display Name。
- **App Group `group.tw.vesper.app` 兩個 target 都通了。**Vesper App 的「陪看（螢幕廣播）」區塊顯示「廣播中，她看得到」、最新畫面 0 秒前，也有預覽圖。
- **擴充的運作：**每 2 秒抽一張畫面（長邊 640、JPEG），最多留 4 張；另外錄影片聲音最近 15 秒（16kHz）。
- **`Vesper 看著回答`（WatchAskIntent）：**把文字和最近的畫面、影片聲音轉成的文字一起 POST 到 `/api/chat`。伺服器端早就支援 `frames` / `heard`。
  - **新增參數「情境（ctx）」**（commit `0eb50aa`），會放進 body 的 `ctx`。
  - **開直播時會慢幾秒**，因為 App 會先花最多 6 秒在裝置上辨識影片聲音。不需要的話，App →「陪看」→「影片聲音」改成「不聽」。

## 2. 主捷徑「vesper」：維持原本的 GET 版本

- **試過把主捷徑換成「看著回答」，最後改回原版。**換的方式是：「取得 URL 內容」改成「看著回答 → 取得辭典」，再把 14 個 URL 內容泡泡換成辭典。換完功能都正常，但當時遇到放歌和聲音的問題（見下面第 3、4 點），他決定先改回原版。
- **目前主捷徑的結構：**
  - 聽寫 → URL 編碼 → `GET /api/chat?pw=…&text=…` → 取得辭典 → 各分支：reminder、alarm、message、audio／url、open、media、app、再見
  - 下面 14 個值都從「辭典」取，所以之後要換來源，只要改「取得辭典」的輸入就好。
- **順序：先念，再開歌（他要的）。**audio 的「否則」分支現在是：用通知音效念 text（等她講完）→ 取得 url → 有值就打開。

## 3. 「放歌沒開出來」：已修，是模型的問題，不是捷徑

- **原因：**查紀錄發現他說「再放一首歌吧」時，Haiku 只回了文字、報了歌名，沒有呼叫 `music` 工具，所以回傳裡沒有 url。
- **修法：**`music` 工具的描述加上規則：放歌、放一首、再放一首、再一首、來首歌、放點音樂都算要求，一定要呼叫工具，不能只用講的。下一首／上一首仍然走 media。
- **已部署**（commit `0b3b43e`，扣 15 點）。

## 4. 聲音的已知限制（還沒解）

- **語音伺服器（trycloudflare）目前是關的。**所以每次都走 App 的「用通知音效讓 Vesper 念」（NotifySpeakIntent）。
- **另一個 App 占著聲音時，通知音效會被吃掉。**例如 YouTube Music 正在播，或是遊戲在前景。
- **試過改用 `Vesper 念出來`（SpeakAndPlayIntent，AVAudioPlayer 直接播），一樣沒聲音。**
  - 加了「等她講完」參數（`8fded2e`），以及失敗時改走通知的備援（`f02eafc`）。
  - 實測放歌時跳出 **「Session activation failed」**：背景啟用 audio session 被拒絕。
  - 這兩個改動留在 Intents.swift 裡，不影響現狀，捷徑目前用的還是通知那版。
- **目前的繞法：**先念、再開歌。念的時候還沒有音樂，就不會被吃掉。

## 5. 下一步：IG Reels

**已有的零件：**

- **OPPO「Vesper 滑鼠」：**HID 滑鼠加 BLE 指令通道。
  - HID 已和 iPhone 配對（「滑鼠：已連上」）。
  - BLE 指令通道是 iPhone 有指令要送時才會連；他測試時 OPPO 顯示「Vesper：等她連上來」，**還沒確認從 iPhone App 按「下一支」能不能接通**。
- **`Vesper 滑 Reels`**（ReelSwipeIntent，參數 `command`）：支援 `next` / `prev` / `center` / `tap:x,y` / `point:x,y`。
- **伺服器的 `swipe` 工具：**她看得到畫面時，可以回 `action: "swipe"` 和 `command`。

**建議做法：**另外做一個「看著」小捷徑，不要動主捷徑：

1. 聽寫文字
2. `Vesper 看著回答`：文字放聽寫結果，念出來開，回傳完整 JSON 開
3. 取得辭典 → 取得 `action`
4. 如果是 `swipe` → 取得 `command` → `Vesper 滑 Reels`

這樣他開著直播滑 IG 時，可以問她「這支在幹嘛」，或叫她「下一支」。

**IG 要先確認的事：**

- IG 的 Reels 錄下來**是不是黑畫面**。Netflix 這類受保護的影片會是黑的，IG 理論上不會，但要實測。
- 滑鼠拖曳的距離和起點：Reels 一次往上拖大約 70% 螢幕高就夠了，用 OPPO App 裡的 dragDistance 調。

## 6. 其他注意

- **網站密碼：**不要寫進 repo，也不要貼在聊天裡。他這次有不小心貼出來。
- **部署會扣點：**改到 `site/`、`netlify/`、`package.json` 就會部署，每次 15 點（剩 900 多點，12/17 重置）。只改 `ios/`、`android/`、`shortcuts/` 不會部署。
- **App 是免費簽名：**大約 12/22 到期，12/20 晚上 8 點有提醒，到時候在 Xcode 重新 Run 一次。
- **Xcode 檔案狀態：**ScreenWatch.swift 和 Intents.swift 都是 main 上的最新版，他已經重新編譯安裝。
