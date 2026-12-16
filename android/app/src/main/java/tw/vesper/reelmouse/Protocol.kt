package tw.vesper.reelmouse

import java.util.UUID

/**
 * iPhone（Vesper App）和 OPPO 之間的藍牙 BLE 約定。
 * iOS 那邊的 ios/App/ReelMouse.swift 用的是同一組 UUID，改的話兩邊要一起改。
 *
 * 指令：把 UTF-8 文字寫進 COMMAND 特徵值
 *   "next"   往上滑／下一支，也接受 "up"（有在 OPPO 錄動作就重播錄的，不然按住往上拖）
 *   "prev"   往下滑／上一支，也接受 "down"（有錄就重播錄的，不然按住往下拖）
 *   "center" 游標歸位（不點擊）
 *   "throw"  寶可夢丟球（游標到底部中間的寶貝球，按住快速往上甩）
 *   "throw:x,y,p" 從 (x, y) 的寶貝球甩出去，p 是力道倍數（她看畫面決定）
 *   "ok"     按「確定／OK」（位置在 App 設定）
 *   "close"  按左上角的 X（關掉／逃跑）
 *   "tap:x,y"   移到螢幕 (x, y) 點一下，x、y 是 0～1（左上角 0,0），例如 tap:0.42,0.55
 *   "point:x,y" 只移過去不點（校正用）
 * 結果：STATUS 特徵值（可讀、可訂閱）會變成 "ok:next"、"err:沒有連上 iPhone" 這類文字。
 */
object Protocol {
    val SERVICE: UUID = UUID.fromString("6f0a0001-7c3e-4b8e-9d2a-5e1f3c4b2a10")
    val COMMAND: UUID = UUID.fromString("6f0a0002-7c3e-4b8e-9d2a-5e1f3c4b2a10")
    val STATUS: UUID = UUID.fromString("6f0a0003-7c3e-4b8e-9d2a-5e1f3c4b2a10")
    /** 標準的「用戶端特徵設定」描述元，iPhone 訂閱通知時會寫它 */
    val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
}
