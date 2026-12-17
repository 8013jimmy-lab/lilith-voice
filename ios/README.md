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
- 圖片不放在 repo：把 `VesperRoomDay/Dusk/Night`、`VesperCityDay/Dusk/Night`、`VesperTreesDay/Dusk/Night` 九張 PNG 拖進 `Assets.xcassets`，名字照這樣。
- Info 要有 `Privacy - Microphone Usage Description` 和 `Privacy - Speech Recognition Usage Description`。
- 鬧鐘、提醒、行事曆：`PhoneActions.swift`（要勾 Vesper App target）。主畫面對話時她說要設鬧鐘，會真的用 AlarmKit 設（不會出現在「時鐘」App 的列表，但時間到會像鬧鐘一樣響，靜音也會響）；設不成就改口說沒設成功。Info 要加三個：`NSAlarmKitUsageDescription`、`Privacy - Reminders Full Access Usage Description`、`Privacy - Calendars Write Only Usage Description`。傳訊息和控制音樂在主畫面還不能用，她會直接講。
- 太陽、月亮、金星、星星用台中的真實位置在手機上算；天氣每 20 分鐘從 Open-Meteo 抓（免費、不用金鑰）。
- 右上角齒輪是原本的設定頁，多了「主畫面」：窗戶朝向、預覽別的時間和天氣。
- 背景聲音：`Ambience.swift`（要勾 Vesper App target）。雨、風、蟲鳴、雷聲都是程式即時產生，跟著天空同一份天氣。背景音樂：把檔案改名 `VesperBGM.m4a`（或 mp3）拖進 Xcode、勾 Vesper App，就會小聲重複播放。齒輪的「主畫面」可以開關和調音量；她說話、聽你講時會自動變小聲。
