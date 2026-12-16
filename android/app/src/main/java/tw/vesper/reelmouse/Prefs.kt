package tw.vesper.reelmouse

import android.content.Context

/**
 * 手勢設定。單位是「滑鼠的移動量」，不是 iPhone 的像素：
 * iPhone 的輔助觸控會加速度，所以實際距離要在手機上試出來。
 * 預設值是 12/15 在他的 iPhone 17 Pro 上調好的（輔助觸控「軌跡敏感度」約 3 成，不要再動那個滑桿）。
 */
class Prefs(context: Context) {
    private val sp = context.getSharedPreferences("mouse", Context.MODE_PRIVATE)

    /** 拖曳總距離（往上滑一支要拖多遠） */
    var dragDistance: Int
        get() = sp.getInt("dragDistance", 2000)
        set(v) = sp.edit().putInt("dragDistance", v).apply()

    /** 每一步移動多少（越大越快、越像甩） */
    var step: Int
        get() = sp.getInt("step", 50)
        set(v) = sp.edit().putInt("step", v).apply()

    /** 每一步之間隔幾毫秒 */
    var stepDelayMs: Int
        get() = sp.getInt("stepDelayMs", 8)
        set(v) = sp.edit().putInt("stepDelayMs", v).apply()

    /** 每次滑之前，先把游標推到螢幕左邊再往右移，讓左右位置固定（避開右上角的控制中心） */
    var homeX: Boolean
        get() = sp.getBoolean("homeX", true)
        set(v) = sp.edit().putBoolean("homeX", v).apply()

    /** 從左邊往右移多少，到大約畫面中間 */
    var centerX: Int
        get() = sp.getInt("centerX", 1475)
        set(v) = sp.edit().putInt("centerX", v).apply()

    // ───── 寶可夢丟球 ─────
    /** 丟球前把游標推到最底，再往上移多少到寶貝球 */
    var throwFromBottom: Int
        get() = sp.getInt("throwFromBottom", 60)
        set(v) = sp.edit().putInt("throwFromBottom", v).apply()

    /** 寶貝球在畫面的高度（%，0 = 最上面、100 = 最下面） */
    var ballYPct: Int
        get() = sp.getInt("ballYPct", 88)
        set(v) = sp.edit().putInt("ballYPct", v).apply()

    /** 抓到後的「確定／OK」按鈕位置（%） */
    var okXPct: Int
        get() = sp.getInt("okXPct", 50)
        set(v) = sp.edit().putInt("okXPct", v).apply()
    var okYPct: Int
        get() = sp.getInt("okYPct", 85)
        set(v) = sp.edit().putInt("okYPct", v).apply()

    /** 關掉／逃跑的 X 按鈕位置（%） */
    var closeXPct: Int
        get() = sp.getInt("closeXPct", 9)
        set(v) = sp.edit().putInt("closeXPct", v).apply()
    var closeYPct: Int
        get() = sp.getInt("closeYPct", 8)
        set(v) = sp.edit().putInt("closeYPct", v).apply()

    /** 丟球往上甩多遠 */
    var throwDistance: Int
        get() = sp.getInt("throwDistance", 3000)
        set(v) = sp.edit().putInt("throwDistance", v).apply()

    /** 丟球每一步移動多少（越大越快，球飛越遠） */
    var throwStep: Int
        get() = sp.getInt("throwStep", 127)
        set(v) = sp.edit().putInt("throwStep", v).apply()

    /** 丟完球，游標從底部往上移多少回到滑 Reels 的高度 */
    var reelFromBottom: Int
        get() = sp.getInt("reelFromBottom", 3250)
        set(v) = sp.edit().putInt("reelFromBottom", v).apply()

    // ───── 點螢幕上某個位置（寶可夢地圖） ─────
    /** 游標從最左移到最右要多少滑鼠單位（校正用） */
    var screenW: Int
        get() = sp.getInt("screenW", 2950)
        set(v) = sp.edit().putInt("screenW", v).apply()

    /** 游標從最底移到最頂要多少滑鼠單位（校正用） */
    var screenH: Int
        get() = sp.getInt("screenH", 6500)
        set(v) = sp.edit().putInt("screenH", v).apply()

    /** 點擊時游標每一步移多少（小＝慢但準，iPhone 的加速度影響較小） */
    var tapStep: Int
        get() = sp.getInt("tapStep", 8)
        set(v) = sp.edit().putInt("tapStep", v).apply()

    /** 中心點（%）：每個動作的起點和終點。放在能滑 Reels、又剛好在寶貝球上的地方 */
    var homeXPct: Int
        get() = sp.getInt("homeXPct", 50)
        set(v) = sp.edit().putInt("homeXPct", v).apply()
    var homeYPct: Int
        get() = sp.getInt("homeYPct", 88)
        set(v) = sp.edit().putInt("homeYPct", v).apply()

    // ───── 錄下來的手勢（下一支／上一支） ─────
    /** 錄的動作 name 是 "next" 或 "prev"；null 表示沒錄，用上面的拖曳設定 */
    fun gesture(name: String): Gesture? = Gesture.decode(sp.getString("gesture_$name", null))

    fun setGesture(name: String, g: Gesture?) {
        if (g == null) sp.edit().remove("gesture_$name").apply()
        else sp.edit().putString("gesture_$name", g.encode()).apply()
    }

    /** 重播錄的動作時放大多少（%）。100 = 照錄的比例（以「校正：最左到最右／最底到最頂」換算） */
    var gestureScalePct: Int
        get() = sp.getInt("gestureScalePct", 100)
        set(v) = sp.edit().putInt("gestureScalePct", v).apply()

    /**
     * 中心點的「實際位置」：從左下角撞牆後，往右、往上各移多少滑鼠單位。
     * 用「把現在游標設成中心點」存的；存了以後，改校正數字（screenW、screenH）也不會讓中心點跑掉。
     * -1 表示沒存，用上面的百分比 × 校正數字算。
     */
    var homeUnitsX: Int
        get() = sp.getInt("homeUnitsX", -1)
        set(v) = sp.edit().putInt("homeUnitsX", v).apply()
    var homeUnitsY: Int
        get() = sp.getInt("homeUnitsY", -1)
        set(v) = sp.edit().putInt("homeUnitsY", v).apply()

    /** 中心點：從左下角往右、往上各多少滑鼠單位 */
    fun homeUnits(): Pair<Int, Int> {
        val ux = homeUnitsX
        val uy = homeUnitsY
        if (ux >= 0 && uy >= 0) return ux to uy
        return (homeXPct / 100f * screenW).toInt() to ((1f - homeYPct / 100f) * screenH).toInt()
    }

    /** 中心點在畫面上的大約位置（0～1，左上角 0,0），顯示用 */
    fun homeFraction(): Pair<Float, Float> {
        val (ux, uy) = homeUnits()
        return (ux.toFloat() / screenW).coerceIn(0f, 1f) to (1f - uy.toFloat() / screenH).coerceIn(0f, 1f)
    }

    /** 最後連過的 iPhone（藍牙位址），開 App 時自動重連 */
    var hostAddress: String?
        get() = sp.getString("host", null)
        set(v) = sp.edit().putString("host", v).apply()
}
