# Isla iPhone App

在 iPhone 上直接把 Aria 的英文換成 Isla 的聲音，不用開 Colab。

## 架構（Core ML 版）

微軟的 onnxruntime-swift-package-manager 在 2026-11 從 GitHub 消失，所以改用 Apple 內建的 Core ML，不用任何第三方套件。

1. **底聲**：App 向網站 `/api/aria` 要 Aria 念的 WAV（Azure 語音，金鑰只放在 Netlify）。拿不到時改用 iPhone 內建英文語音。
2. **換聲**（`App/VoiceEngine.swift`）：
   - `ContentVec.mlpackage`：聽懂內容
   - `Pitch.mlpackage`：RMVPE 音高（mel 頻譜在 Swift 算）；沒有這個檔時退回 YIN
   - `IslaVoice.mlpackage`：Isla 的音色。NSF 正弦波音源和亂數改在 Swift 算，模型裡沒有亂數
   - `index.bin`：加強像她的程度
   - 兩個模型都按長度分成幾個 function（s3、s4、s6…秒），聲音補零到最接近的長度
3. **捷徑**：App 提供「Isla 說話」動作，輸入文字、回傳 WAV。

`ref_coreml.py` 是 Python 版的標準答案，步驟和 `VoiceEngine.swift` 一一對應。

## 步驟

### 1. 轉換模型（Colab，CPU 就可以）

```
from google.colab import drive
drive.mount('/content/drive')
!rm -rf /content/lilith-voice && git clone -q https://github.com/8013jimmy-lab/lilith-voice /content/lilith-voice
!bash /content/lilith-voice/ios/coreml.sh 2>&1 | tee /content/coreml.log | grep --line-buffered "==="
```

結果在 `雲端硬碟/lilith_coreml/`，先聽裡面的 `test_*.wav`。

### 2. 建立 Xcode 專案

1. Xcode → File → New → Project → **iOS App**，Interface 選 **SwiftUI**，Language 選 **Swift**。
2. Team 選你的 Apple ID（沒有就按 Add Account 登入）。
3. 刪掉 Xcode 自動產生的 `ContentView.swift` 和 App 主檔（移到垃圾桶）。
4. 把 `ios/App/` 裡的 `.swift` 檔全部拖進專案，勾選「Copy items if needed」。
   有 `ReelMouse.swift`（叫舊 OPPO 滑 Reels）的話，Info 要加 `Privacy - Bluetooth Always Usage Description`，Background Modes 勾 **Uses Bluetooth LE accessories**，見 `android/README.md`。
5. 把雲端硬碟的 `lilith_coreml` 資料夾下載到 Mac，改名成 **Models**（可以刪掉 `test_*.wav`），拖進專案，選 **Create folder references**（會是藍色資料夾），Target 要勾。第一次說話時 App 會在手機上編譯模型，要等一下。
6. 如果出現一堆 Swift 6 / concurrency 錯誤：點專案 → Build Settings → 搜尋 `Swift Language Version` → 改成 **Swift 5**；搜尋 `Default Actor Isolation` → 改成 **nonisolated**。

### 3. 裝到 iPhone

1. iPhone：設定 → 隱私權與安全性 → 開啟**開發者模式**（會重新開機）。
2. iPhone 用線接上 Mac，Xcode 上方選你的 iPhone，按 ▶︎。
3. 第一次會說「不受信任的開發者」：iPhone 設定 → 一般 → VPN 與裝置管理 → 信任你的 Apple ID。
4. 之後 Xcode → Window → Devices and Simulators → 勾選 **Connect via network**，以後同一個 Wi-Fi 就不用接線。

### 4. 網站設定 Aria（Azure）

Netlify 環境變數加上 `AZURE_SPEECH_KEY`、`AZURE_SPEECH_REGION`（例如 `eastasia`），重新部署。
沒設定的話 App 會自動改用 iPhone 內建語音。

## 主畫面（窗邊的天空）

- 檔案：`HomeView.swift`、`SkyModel.swift`、`Talk.swift`、`VesperScene.metal`（都要勾 Vesper App target），`IslaApp.swift` 換新版。
- 圖片在 `ios/VesperHomeImages/`：把裡面每個 `.imageset` 資料夾整個拖進 Xcode 的 `Assets.xcassets`（名字不要改）。
- Info 要有 `Privacy - Microphone Usage Description` 和 `Privacy - Speech Recognition Usage Description`。
- 鬧鐘、提醒、行事曆：`PhoneActions.swift`（要勾 Vesper App target）。主畫面對話時她說要設鬧鐘，會真的用 AlarmKit 設（不會出現在「時鐘」App 的列表，但時間到會像鬧鐘一樣響，靜音也會響）；設不成就改口說沒設成功。Info 要加三個：`NSAlarmKitUsageDescription`、`Privacy - Reminders Full Access Usage Description`、`Privacy - Calendars Write Only Usage Description`。傳訊息和控制音樂在主畫面還不能用，她會直接講。
- 按掉她設的鬧鐘就念早安簡報：`MorningBrief.swift`（要勾 Vesper App target），`PhoneActions.swift` 換新版。捷徑的「鬧鐘停止時」自動化只認「時鐘」App 的鬧鐘，所以改成 App 自己來：按「停止」→ 問 `/api/morning`（4–16 點、一天一次，捷徑跑過就不重念）→ 讀今天的行事曆、今天到期的提醒事項、台中天氣和 AQI → `/api/chat` brief → 用她的聲音念（念不出來就傳文字通知）。不開起床歌、不等 5 分鐘。Info 多加 `Privacy - Calendars Full Access Usage Description`；權限在叫她設鬧鐘時問。只有換版之後新設的鬧鐘才有這個功能。
- 太陽、月亮、金星、星星用台中的真實位置在手機上算；天氣每 20 分鐘從 Open-Meteo 抓（免費、不用金鑰）。
- 右上角齒輪是原本的設定頁，多了「主畫面」：窗戶朝向、預覽別的時間和天氣。
- 背景聲音：`Ambience.swift`（要勾 Vesper App target）。雨、風、蟲鳴、雷聲都是程式即時產生，跟著天空同一份天氣。背景音樂：把檔案改名 `VesperBGM.m4a`（或 mp3）拖進 Xcode、勾 Vesper App，就會小聲重複播放。齒輪的「主畫面」可以開關和調音量；她說話、聽你講時會自動變小聲。

## 桌上的小模型（釣魚、篝火、種菜）

- 檔案：`Toys.swift`、`Desk2D.swift`、`Desk3D.swift`、`Outdoor.swift`（都要勾 Vesper App target），`HomeView.swift`、`Ambience.swift` 換新版。不用加新的 Info。
- 圖片：`ios/VesperHomeImages/` 裡新增的 14 個 imageset（`VesperProp*`、`VesperLake*`、`VesperCamp*`、`VesperGarden*`、`VesperFishSheet`、`VesperVeggieSheet`）拖進 `Assets.xcassets`。
- 2D：主畫面桌上三個模型，SpriteKit 物理。按住會拿起來晃，放開掉回桌上，甩出去會飛、互相撞；位置會記住。點一下模型就走進那個場景。
- 3D：點桌面空的地方，拉近成 3D 的桌子（SceneKit 物理）。模型是用同一張圖在程式裡長成方塊模型；拖著走、甩出去會翻滾；點模型進場景，左上角回去。
- 場景：天空、太陽、月亮、星星、雲、雨都跟主畫面同一套。金星在場景裡，按住天空她一樣飛過來，放開就聊天。
  - 湖邊：點水面拋竿，浮標沉下去（有「！」）時點一下，按住收線、線太緊就放開。12 種魚，看時間、天氣、季節出現；右上角是圖鑑。
  - 篝火：點火堆加柴（柴會慢慢變少但不會熄），按住旁邊地上烤棉花糖，放開就吃。有劈啪聲。
  - 菜園：3×2 塊地，6 種菜。點空地選種子、點菜澆水、長好了（會閃）點一下收成。照真實時間長；沒水長得慢、不會枯；下雨算澆水。菜可以收的時候，主畫面桌上的菜園模型也會閃。

## 鎖定螢幕、戴耳機叫她（按一下耳機、喊「Vesper」）

- 檔案：新增 `Wake.swift`（要勾 Vesper App target），`Talk.swift`、`HomeView.swift`、`IslaApp.swift`、`Intents.swift` 換新版。
- Xcode：Signing & Capabilities → Background Modes 勾 **Audio, AirPlay, and Picture in Picture**（「Vesper 念出來」捷徑本來就要）。Info 不用加新的（麥克風、語音辨識說明主畫面對話本來就要）。
- 開關在齒輪 →「耳機叫她」。兩個可以一起開。
  - 按一下耳機：她開始聽你講；對話中再按一下結束。開著時 Vesper 是「正在播放」的 App（鎖定畫面會看到），別的 App 的音樂會停。
  - 喊「Vesper」：平常只算音量（很省），安靜半秒以上之後開口說一小段，才用 iPhone 內建的英文辨識（在手機上跑）確認是不是她的名字。麥克風一直開著，藍牙耳機會切到通話模式，音質差一點、比較耗電。
- 被電話或別的 App 的音樂打斷後不會自己搶回來，打開 Vesper 一次就接回來。
- 鎖定時她說要開網頁、放歌之類的動作做不了（iOS 不准從鎖定畫面開別的 App）。
