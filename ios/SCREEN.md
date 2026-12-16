# 讓 Vesper 看你正在看的影片（螢幕廣播）

## 怎麼運作
1. 控制中心長按「螢幕錄影」鍵 → 選 **Vesper** → 開始廣播（或按 Vesper App 裡「陪看」的圓鈕）。
2. 廣播擴充每 2 秒抽一張畫面（長邊 640、JPEG），留最近 4 張；影片聲音留最近 15 秒。**都只存在手機上**，不會一直上傳。
3. 你用捷徑動作 **「Vesper 看著回答」** 問她（例如「這個在幹嘛」「好笑嗎」），App 才把最近 20 秒內的畫面（最多 4 張）＋聲音轉的文字送到 `/api/chat`，她看完回你，並用通知音效念出來。
4. 她想換下一支時可以用已經有的 `swipe` 工具（勾「回傳完整 JSON」，捷徑看 `action` 是不是 `swipe`）。

## 費用（Claude Haiku 5.5，輸入每百萬 token 0.1 美元）
- 一張 360×640 的畫面約 300 token，4 張約 1,200 token。
- 問一次多花約 0.0001 美元（一萬次約 1 美元）；人設和記憶本來就在快取裡。
- 只有你問的時候才送，所以開著廣播不會花錢。

## 限制
- 每次都要手動開始廣播（iOS 規定）；鎖螢幕或過一陣子系統可能會停掉。
- Netflix、Disney+ 這類有版權保護的影片錄下來是黑畫面，她會說看不到。IG Reels、YouTube 可以。
- 擴充記憶體上限約 50MB，所以畫面縮小、一次只處理一張。

## Xcode 步驟（12/20 重簽時一起做）
1. **加擴充**：File → New → Target → **Broadcast Upload Extension**。Product Name 填 **Broadcast**（App 會找 `<你的 bundle id>.Broadcast`），**不要勾** Include UI Extension。問要不要 Activate scheme 按 Activate。
2. 把擴充資料夾裡 Xcode 產生的 `SampleHandler.swift` 換成 repo 的 `ios/Broadcast/SampleHandler.swift`。
3. 把 `ios/App/ScreenShared.swift`、`ios/App/ScreenWatch.swift` 拖進專案：
   - `ScreenShared.swift`：**Vesper App 和 Broadcast 兩個 Target 都勾**。
   - `ScreenWatch.swift`：只勾 Vesper App。
   - `IslaApp.swift`、`Intents.swift` 也換成 repo 的新版本。
4. **App Group**：點專案 → 選 Vesper App Target → Signing & Capabilities → `+ Capability` → **App Groups** → `+` 新增 `group.tw.vesper.app`。Broadcast Target 做一樣的事，勾**同一個**。
   - 如果 Xcode 說這個名字被用掉了，換一個（例如 `group.你的bundle id`），再把 `ScreenShared.swift` 第一行的 `groupID` 改成一樣的。
5. 兩個 Target 的 Team 都選你的 Apple ID；Broadcast 的 Deployment Target 和 App 一樣。
6. Vesper App Target → Info → 加一行 `Privacy - Speech Recognition Usage Description`，內容例如「聽你正在看的影片在說什麼，讓 Vesper 一起聊」。
7. 建置裝到 iPhone。打開 Vesper App，「陪看」區塊按「允許語音辨識」，選影片語言（中文／英文／不聽）。

## 測試
1. 打開 Vesper App，按「陪看」的圓鈕 → 開始廣播。去 IG 滑一支 Reels。
2. 回 Vesper App 看「最新畫面：幾秒前」和縮圖有沒有更新 → 代表擴充有在抽畫面。
3. 捷徑 App 新增捷徑：「聽寫文字」→「Vesper 看著回答」（文字 = 聽寫的文字）。在 Reels 上跑一次，問「這在幹嘛」。
4. 試 Netflix：她應該會說畫面是黑的。

## 還沒驗證（這裡沒有 Xcode，Swift 沒有編譯過）
- 整段 Swift 都沒編譯過，第一次建置可能要修小錯，把錯誤訊息貼給我。
- 免費簽署能不能用 App Groups：一般可以，但如果 Xcode 不讓加，告訴我，改成讓擴充直接上傳。
- 背景（從捷徑叫）跑語音辨識可不可以；不行的話選「不聽」，只看畫面。
- 某些 App 的聲音格式比較特別，轉不過來時只會沒有聲音文字，不影響畫面。
- `/api/chat` 的改動在 `vesper-watch-screen` 分支，**還沒部署**，部署前 App 送畫面過去她會看不到（會照平常聊天）。

## 沒滑過去就再滑一次（12/16）

「Vesper 滑 Reels」的 next / prev（捷徑或 App 按鈕）在直播開著時，會比對送出前最新的一張畫面，和送出 1 秒後的下一張畫面（最多等 3.5 秒）。
兩張縮成 24×48 灰階後平均差低於 0.06，就當作沒滑過去，再送一次同樣的指令（最多一次）。直播沒開或等不到新畫面就只送一次。
App 的「滑 Reels（舊 OPPO）」區塊會顯示最近一次的畫面變化數字；常常誤判的話，改 `ReelMouse.unchangedBelow` 的預設值。
