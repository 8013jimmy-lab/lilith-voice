# Vesper 滑鼠（舊 OPPO 幫你滑 Reels）

你說「下一支」，Vesper 用藍牙 BLE 叫舊 OPPO，OPPO 假裝成 iPhone 的藍牙滑鼠，在 IG Reels 上按住往上拖。

```
iPhone（Vesper App）──BLE 指令──▶ OPPO（這個 App）──藍牙滑鼠──▶ iPhone 輔助觸控 ──▶ IG Reels
```

- 不走網路：學校 Wi‑Fi 擋不到，也不用裝任何憑證。兩支手機在藍牙範圍內就好。
- 指令：`next`（下一支）、`prev`（上一支）、`center`（游標歸位）。UUID 在 `Protocol.kt`，iOS 那邊在 `ios/App/ReelMouse.swift`。

## 1. 拿到 APK

**方法 A（不用裝 Android Studio）**：推到 GitHub 後，GitHub Actions 會自動建好。
GitHub 上的 repo → **Actions** → **Android APK** → 最新那次 → 最下面 **Artifacts** 的 `VesperMouse-apk`（下載是 zip，解開就是 `VesperMouse.apk`）。要登入 GitHub 才能下載。

**方法 B（Mac 上自己建）**：
1. 裝 Android Studio（第一次開會自己下載 Android SDK）。
2. File → Open → 選 `lilith-voice/android` 資料夾，等 Gradle 同步完。
3. Build → Build App Bundle(s) / APK(s) → **Build APK(s)**，檔案在 `android/app/build/outputs/apk/debug/app-debug.apk`。
   或在終端機：`cd android && ./gradlew assembleDebug`

## 2. 裝到 OPPO（ColorOS 11）

**側載（最簡單）**：把 APK 傳到 OPPO（用線接 Mac 複製、或 Google 雲端硬碟），在 OPPO 的「檔案管理」點它安裝。
第一次會問要不要允許「檔案管理」安裝不明來源的 App，允許就好（安裝完可以再關掉）。
ColorOS 可能會跳出「安全檢查」，按「繼續安裝」。

**或用 USB 偵錯**：
1. OPPO：設定 → 關於手機 → 版本 → 連點「版本號」7 次，打開開發者選項。
2. 設定 → 其他設定 → 開發者選項 → 打開「USB 偵錯」。
3. 用線接 Mac，OPPO 跳出「允許 USB 偵錯」按允許。
4. Mac：`adb install -r VesperMouse.apk`（Android Studio 的 platform-tools 裡有 adb）。

## 3. 第一次設定

1. **先把 Serverless Bluetooth Keyboard & Mouse 完全關掉**（最近使用的 App 裡滑掉）。同一時間只能有一個 App 當滑鼠。
2. 打開「Vesper 滑鼠」，允許藍牙和通知權限。上面會顯示滑鼠和 Vesper 兩行狀態。
3. iPhone：設定 → 藍牙 → 舊的 OPPO 那一項按 ⓘ → **忘記此裝置**（之前是用 Serverless 的身分配對的，換 App 要重新配一次）。
4. OPPO App 按「讓 iPhone 找到我」，再到 iPhone 的藍牙清單點 OPPO 配對。
5. OPPO App 按「連到 iPhone」選你的 iPhone。狀態變成「🖱 滑鼠：已連上 …」就好了，iPhone 上會出現游標（輔助觸控要開著）。
6. 打開 IG Reels，在 OPPO App 按「⬆︎ 往上滑」試試看。

## 4. 調手勢

**中心點（每個動作的起點和終點）**：App 主畫面只有這個要調。按「回中心點」→ 用 ↑↓←→ 移到你要的地方 → 按「📍 設成中心點」。存在手機裡，關掉再開也記得。

游標平常就停在中心點：每個動作做完，App 會把剛剛的移動倒著送一次，游標回到中心點，下一個動作直接從那裡開始，不會每次跑去左下角。
只有剛連上 iPhone，或你按「回中心點」時，才會先推到左下角撞牆對準（滑鼠沒辦法知道游標的絕對位置，撞牆是唯一的對準方法）。
如果你用手碰了 iPhone 螢幕、或動作滑到螢幕邊緣被擋住，游標可能偏掉，按一次「回中心點」就好。
其他數值、錄動作、校正都收在「進階設定」裡。

- 滑不過去（進階設定）：把「往上／往下拖多遠」調大（例如 300 → 450），或把「每一步移動多少」調大讓它甩快一點。
- 改完按「儲存設定」。

按鈕名稱：「往上滑」＝ Reels 下一支（Threads 也能往下看），「往下滑」＝ Reels 上一支。指令 next／up／往上 都是往上滑，prev／down／往下 都是往下滑。

## 4.5 錄動作（用你自己的滑法）

不想調「往上／往下拖多遠」的話，可以直接在 OPPO 上錄一次真的滑法，之後「下一支／上一支」（App 按鈕或 Vesper 的 BLE 指令都一樣）就從中心點開始，照錄的路線和速度重播。

1. OPPO App →「錄動作」→ 按「✍️ 錄往上滑」，會跳出全螢幕的黑色畫面。
2. 把這個畫面當成 iPhone 螢幕，像在 Reels 上滑下一支那樣用手指滑一次（黃點是中心點，可以參考）。滑錯就再滑一次，會蓋掉。
3. 滿意就按上面的「儲存」。上一支一樣用「✍️ 錄往下滑」。
4. 打開 IG Reels，按「⬆︎ 往上滑」試。滑不過去就把「錄的動作放大（%）」調大（例如 100 → 150）；滑太多就調小。
5. 想回到原本的拖曳：按「清掉往上滑／清掉往下滑」。

- 重播一律從中心點開始，只照錄的路線和速度走，錄的時候從哪裡開始滑都沒關係。
- 錄的距離用「校正：最左到最右／最底到最頂」換算，所以先校正好再錄比較準。
- 錄的只存在這支 OPPO 上（App 資料），解除安裝才會不見。
- `tap:x,y`、`point:x,y`、丟球不受影響。

## 5. 讓它一直開著

ColorOS 很愛殺背景 App：
- 設定 → 電池 → 應用耗電管理（或「耗電保護」）→ Vesper 滑鼠 → 允許背景執行、允許自動啟動。
- 最近使用的 App 畫面裡，把 Vesper 滑鼠往下拉「鎖定」。
- 舊手機插著電放旁邊就好，螢幕可以關。

## 6. iPhone 端（Vesper App）

1. Xcode 專案加入 `ios/App/ReelMouse.swift`（拖進去，勾 Copy items if needed）。
2. 專案 → Target → **Info** → 加一列 `Privacy - Bluetooth Always Usage Description`，值寫「用藍牙叫舊手機幫你滑 Reels」。**沒加這個 App 一用藍牙就會閃退。**
3. Target → **Signing & Capabilities** → Background Modes → 勾 **Uses Bluetooth LE accessories**。
4. 重新裝到 iPhone。App 畫面多了「滑 Reels（舊 OPPO）」，第一次按會問藍牙權限，按允許。
5. 捷徑裡多了動作「**Vesper 滑 Reels**」（輸入 next / prev），可以直接放進你的捷徑。

## 7. 讓 Vesper 聽懂「下一支」（還沒做，等你決定）

`api-swipe.patch` 是 `netlify/functions/api.mjs` 要加的「swipe」工具（她回 `action: "swipe"`、`command: "next"/"prev"`）。
改 api.mjs 會觸發 Netlify 部署（15 點），所以先放這裡。要的話在 repo 根目錄 `git apply android/api-swipe.patch`。
套用後，對話捷徑在拿到回覆後加：「如果 action 是 swipe → Vesper 滑 Reels（動作＝command）」。

想更快：在送去 Vesper 之前，捷徑先判斷聽寫文字「是 下一支／下一個」就直接跑「Vesper 滑 Reels」，不用等她想，幾乎馬上滑。這一步只改捷徑、不用部署。

## 8. 寶可夢丟球（`throw`）
- OPPO App 有「🎯 丟球（寶可夢）」按鈕和 4 個丟球參數；12/15 實測預設值第一次就丟進去。
- iOS 的「Vesper 滑 Reels」動作也接受 `throw`。
- 伺服器：`android/api-throw.patch` 在 swipe 工具加上 `throw`（丟球、幫我抓）。等 12/20 App 裝好、跟螢幕廣播一起部署：在 main 上 `git apply android/api-throw.patch`。
