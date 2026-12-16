package tw.vesper.reelmouse

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothHidDevice
import android.bluetooth.BluetoothHidDeviceAppQosSettings
import android.bluetooth.BluetoothHidDeviceAppSdpSettings
import android.bluetooth.BluetoothProfile
import android.content.Context
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 讓這支手機在 iPhone 眼裡變成一個藍牙滑鼠（Android 9 以後的 BluetoothHidDevice）。
 * iPhone 要先開「輔助觸控」，才會出現游標。
 */
@SuppressLint("MissingPermission")
class HidMouse(
    private val context: Context,
    private val prefs: Prefs,
    private val log: (String) -> Unit,
) {
    private val adapter: BluetoothAdapter? = BluetoothAdapter.getDefaultAdapter()
    private var hid: BluetoothHidDevice? = null
    private val callbackExec = Executors.newSingleThreadExecutor()
    /** 手勢一個一個排隊做，不會兩個同時拖 */
    private val worker = Executors.newSingleThreadExecutor()

    @Volatile var registered = false; private set
    @Volatile var host: BluetoothDevice? = null; private set
    /** iPhone 要求「開機模式」時回報要少掉報告編號 */
    @Volatile private var bootProtocol = false

    var onStateChanged: (() -> Unit)? = null

    val connected: Boolean get() = host != null
    val hostName: String get() = host?.let { it.name ?: it.address } ?: ""

    fun start() {
        val a = adapter ?: return log("這支手機沒有藍牙")
        if (!a.isEnabled) return log("藍牙沒開")
        if (!a.getProfileProxy(context, proxyListener, BluetoothProfile.HID_DEVICE)) {
            log("這支手機不支援當藍牙滑鼠（HID Device）")
        }
    }

    fun stop() {
        try { hid?.unregisterApp() } catch (_: Exception) {}
        hid?.let { adapter?.closeProfileProxy(BluetoothProfile.HID_DEVICE, it) }
        hid = null
        registered = false
        host = null
        worker.shutdownNow()
        callbackExec.shutdownNow()
    }

    /** 主動連到已配對的 iPhone */
    fun connect(device: BluetoothDevice) {
        val h = hid ?: return log("滑鼠功能還沒準備好")
        if (!registered) return log("滑鼠功能還沒註冊好")
        log("連線到 ${device.name ?: device.address}…")
        if (!h.connect(device)) log("連線要求被拒絕")
    }

    fun bondedDevices(): List<BluetoothDevice> =
        adapter?.bondedDevices?.toList()?.sortedBy { it.name ?: "" } ?: emptyList()

    // ───────── 手勢 ─────────
    // 游標平常停在中心點（他自己設的位置）。每個動作從中心點開始，做完把剛剛送出的移動倒著送一次，
    // 游標就回到中心點，不用每次都跑去角落。
    // 只有剛連上 iPhone、或按「回中心點」時，才會先推到左下角撞牆歸零，再移到中心點。

    /** 往上滑（Reels 下一支、Threads 往下看）：有錄動作就重播錄的；沒有就按住往上拖 */
    fun next() = enqueue("next") {
        fromCenter {
            val g = prefs.gesture("next")
            if (g != null) replay(g) else drag(up = true, capDrag(up = true, prefs.dragDistance), prefs.step)
        }
    }

    /**
     * 往下滑：在中心點點一下（他要的：點一次暫停、再點一次播放）。
     * 以前是往下拖，但游標被擠到螢幕下緣後拖不動，變成點一下，他覺得這樣更好用，就固定成點一下。
     */
    fun prev() = enqueue("prev") {
        fromCenter { click(); sleep(150) }
    }

    /**
     * 滑動不能碰到螢幕邊緣：碰到邊緣游標會卡住，倒著送回中心點時就會多走，中心點越來越偏。
     * iPhone 快速移動會加速（實際走得比算的遠），所以只用到中心點到邊緣的一半。
     */
    private fun edgeRoom(): FloatArray {
        val (fx, fy) = prefs.homeFraction()
        return floatArrayOf(fx * EDGE_USE, (1f - fx) * EDGE_USE, fy * EDGE_USE, (1f - fy) * EDGE_USE) // 左、右、上、下
    }

    /** 內建拖曳的距離（滑鼠單位）裁到不會碰到上／下緣 */
    private fun capDrag(up: Boolean, dist: Int): Int {
        val room = edgeRoom()
        val maxUnits = ((if (up) room[2] else room[3]) * prefs.screenH).toInt()
        return dist.coerceIn(1, maxOf(1, maxUnits))
    }

    /** 寶可夢：從中心點（寶貝球）按住快速往上甩 */
    fun throwBall() = enqueue("throw") { fromCenter { drag(up = true, prefs.throwDistance, prefs.throwStep); sleep(150) } }

    /** 她看畫面決定的丟法：從 (fx, fy) 的寶貝球甩出去，力道 power（1 = 設定的「往上甩多遠」） */
    fun throwFrom(fx: Float, fy: Float, power: Float) = enqueue("throw") {
        fromCenter {
            moveTo(fx, fy)
            drag(up = true, (prefs.throwDistance * power.coerceIn(0.3f, 2f)).toInt(), prefs.throwStep)
            sleep(150)
        }
    }

    /** 移到螢幕上的某一點（0～1，左上角是 0,0）點一下，再回中心點 */
    fun tapAt(fx: Float, fy: Float) = enqueue("tap") { fromCenter { moveTo(fx, fy); click(); sleep(150) } }

    /** 自動校正：在 iPhone 的校正網頁上依序點三個位置（和 site/calib.html 一樣），網頁會算出正確的數字 */
    fun autoCalibrate() = enqueue("calib") {
        for ((x, y) in listOf(0.25f to 0.75f, 0.75f to 0.25f, 0.5f to 0.5f)) {
            fromCorner((x * prefs.screenW).toInt(), ((1f - y) * prefs.screenH).toInt())
            click(); sleep(500)
        }
        homeFromCorner()
    }

    /** 按「確定」 */
    fun ok() = tapAt(prefs.okXPct / 100f, prefs.okYPct / 100f)

    /** 按「X」關掉／逃跑 */
    fun close() = tapAt(prefs.closeXPct / 100f, prefs.closeYPct / 100f)

    /** 只移過去不點，停在那裡（校正用）；下一個動作會先回中心點 */
    fun pointAt(fx: Float, fy: Float) = enqueue("point") { backToCenter(); moveTo(fx, fy) }

    /** 回中心點：推到左下角撞牆重新對準，再移到中心點（覺得偏掉了就按這個） */
    fun center() = enqueue("center") { homeFromCorner() }

    /** 手動微調游標（設中心點時用） */
    fun nudge(dx: Int, dy: Int) = enqueue("nudge") {
        if (!known) homeFromCorner()
        moveSlow(dx, dy, prefs.tapStep)
    }

    /**
     * 把游標現在的位置存成中心點（先按「回中心點」，再用 ↑↓←→ 微調，最後按這個）。
     * 存在手機裡，關掉 App 再開也記得。
     */
    fun setHomeHere(onDone: (String) -> Unit): String? = enqueue("sethome") {
        if (!known) {
            val msg = "沒存到：不知道游標現在在哪。先按「回中心點」，再用 ↑↓←→ 微調，最後按這個"
            log(msg); onDone(msg); return@enqueue
        }
        var sx = 0
        var sy = 0
        for (r in trace) { sx += r[0]; sy += r[1] }
        val (hx, hy) = prefs.homeUnits()
        prefs.homeUnitsX = (hx + sx).coerceAtLeast(0)
        prefs.homeUnitsY = (hy - sy).coerceAtLeast(0)
        val (fx, fy) = prefs.homeFraction()
        prefs.homeXPct = (fx * 100).roundToInt().coerceIn(1, 99)
        prefs.homeYPct = (fy * 100).roundToInt().coerceIn(1, 99)
        trace.clear() // 游標現在的位置就是新的中心點
        log("中心點存好了（往右 ${prefs.homeUnitsX}、往上 ${prefs.homeUnitsY}）")
        onDone("中心點存好了，之後的動作都從這裡開始")
    }

    /** 剛以滑鼠身分連上：撞一次角落，停在中心點 */
    private fun homeAfterConnect() = enqueue("home") {
        known = false
        sleep(1500) // 等 iPhone 把游標叫出來
        if (connected) homeFromCorner()
    }

    /** 回傳 null 表示已排進去；否則是錯誤原因 */
    private fun enqueue(name: String, block: () -> Unit): String? {
        if (!connected) return "OPPO 還沒以滑鼠身分連上 iPhone"
        worker.execute {
            try { block() } catch (e: Exception) { log("$name 失敗：${e.message}") }
        }
        return null
    }

    // ───────── 位置追蹤 ─────────

    /** 游標從中心點出發以後送出的每一筆移動：[dx, dy, 和上一筆隔幾毫秒]。倒著送回去就回到中心點 */
    private val trace = ArrayList<IntArray>()
    /** 知不知道游標在哪。剛連上、斷線過就不知道，要先撞角落歸零 */
    @Volatile private var known = false
    /** 倒著送、撞角落時不要記 */
    private var tracking = true

    /** 從中心點開始做 block，做完回到中心點 */
    private fun fromCenter(block: () -> Unit) {
        backToCenter()
        try { block() } finally { backToCenter() }
    }

    /** 把記下來的移動倒著、用一樣的速度送回去，游標就回到中心點 */
    private fun backToCenter() {
        if (!known) { homeFromCorner(); return }
        if (trace.isEmpty()) return
        val back = trace.reversed()
        trace.clear()
        tracking = false
        try {
            for (r in back) report(0, -r[0], -r[1], gapMs = r[2].toLong())
        } finally { tracking = true }
        trace.clear()
        sleep(80)
    }

    /** 推到左下角撞牆歸零，再慢慢移到中心點 */
    private fun homeFromCorner() {
        val (ux, uy) = prefs.homeUnits()
        fromCorner(ux, uy)
        trace.clear()
        known = true
    }

    /** 推到左下角撞牆，再用慢速往右 ux、往上 uy（不記錄；之後要 homeFromCorner 才算知道位置） */
    private fun fromCorner(ux: Int, uy: Int) {
        known = false
        tracking = false
        try {
            repeat(maxOf(pushesX(), pushesY())) { report(0, -127, 127) }
            sleep(80)
            moveSlow(ux, -uy, prefs.tapStep)
        } finally { tracking = true }
        sleep(80)
    }

    /** 從中心點慢慢移到螢幕上的 (fx, fy)（0～1，左上角 0,0） */
    private fun moveTo(fx: Float, fy: Float) {
        val (hx, hy) = prefs.homeUnits()
        val tx = (fx.coerceIn(0f, 1f) * prefs.screenW).toInt()
        val ty = ((1f - fy.coerceIn(0f, 1f)) * prefs.screenH).toInt()
        moveSlow(tx - hx, -(ty - hy), prefs.tapStep)
        sleep(80)
    }

    /**
     * 按下 → 馬上開始拖 → 還在動的時候放開。
     * 按下後不停頓：按著不動的時間越長，iPhone 越可能把它當成點一下（點到廣告、暫停）。
     */
    private fun drag(up: Boolean, dist: Int, stepIn: Int) {
        val dir = if (up) -1 else 1
        val step = stepIn.coerceIn(1, 127)
        report(1, 0, 0)
        var left = dist
        while (left > 0) {
            val s = min(step, left)
            report(1, 0, dir * s)
            left -= s
        }
        release()
        sleep(120)
    }

    /**
     * 重播錄下來的滑動（游標已經在中心點）：按下，照錄的時間和路線（相對於錄的起點）移動，最後放開。
     * 錄的位置是 0～1，用校正數字（screenW、screenH）乘上「放大 %」換成滑鼠移動量。
     * 滑鼠一筆最多移 127，手指太快時剩下的會留到下一筆補上。
     */
    private fun replay(recorded: Gesture) {
        val g = recorded.trimmed()
        val start = g.points.first()
        val gain = prefs.gestureScalePct.coerceIn(10, 500) / 100f
        // 太長的滑動會撞到螢幕邊緣：路線和時間一起縮短（速度不變），讓游標不碰邊
        var left = 0f; var right = 0f; var upExt = 0f; var downExt = 0f
        for (p in g.points) {
            left = maxOf(left, (start.x - p.x) * gain); right = maxOf(right, (p.x - start.x) * gain)
            upExt = maxOf(upExt, (start.y - p.y) * gain); downExt = maxOf(downExt, (p.y - start.y) * gain)
        }
        val room = edgeRoom()
        var k = 1f
        for ((ext, r) in listOf(left to room[0], right to room[1], upExt to room[2], downExt to room[3]))
            if (ext > r && ext > 0f) k = min(k, r / ext)
        k = k.coerceAtLeast(0.2f)
        if (k < 1f) log("滑動太長會撞到邊，縮成 ${(k * 100).roundToInt()}%")
        val sx = prefs.screenW * gain * k
        val sy = prefs.screenH * gain * k
        report(1, 0, 0) // 按下後馬上開始動，不停頓
        val t0 = System.currentTimeMillis()
        val gEnd = g.durationMs
        val end = (gEnd * k).toLong()
        var sentX = 0
        var sentY = 0
        while (true) {
            val now = System.currentTimeMillis() - t0
            val (x, y) = g.at(min((now / k).toLong(), gEnd))
            val dx = (((x - start.x) * sx).roundToInt() - sentX).coerceIn(-127, 127)
            val dy = (((y - start.y) * sy).roundToInt() - sentY).coerceIn(-127, 127)
            if (dx != 0 || dy != 0) {
                report(1, dx, dy)
                sentX += dx
                sentY += dy
            } else if (now >= end) {
                break // 錄的時間到了，也都送完了
            } else {
                sleep(8)
            }
            if (now > end + 5000) break // 保險：不要一直按著
        }
        release()
        sleep(120)
    }

    private fun click() {
        report(1, 0, 0); sleep(60)
        release()
    }

    /** 放開按鍵：送三次，避免藍牙丟包讓按鍵一直按著 */
    private fun release() {
        repeat(3) { report(0, 0, 0) }
    }

    private fun moveSlow(dx: Int, dy: Int, stepIn: Int) {
        var rx = dx
        var ry = dy
        val step = stepIn.coerceIn(1, 127)
        while (rx != 0 || ry != 0) {
            val sx = rx.coerceIn(-step, step)
            val sy = ry.coerceIn(-step, step)
            report(0, sx, sy)
            rx -= sx
            ry -= sy
        }
    }

    /** 撞牆要推幾下：依校正數字推到 2 倍遠，保證一定撞到邊 */
    private fun pushesX() = ((prefs.screenW * 2) / 127 + 5).coerceIn(20, 400)
    private fun pushesY() = ((prefs.screenH * 2) / 127 + 5).coerceIn(20, 400)

    /** 上一次送出的時間。藍牙滑鼠大約每 11 毫秒才能送一筆（QoS 設 11250µs），送太快 iPhone 會漏收，游標就會越跑越偏 */
    private var lastSent = 0L

    /** gapMs：和上一筆至少隔多久（倒著送回中心點時，照原本的間隔，iPhone 的加速度才會一樣） */
    private fun report(buttons: Int, dx: Int, dy: Int, gapMs: Long = 12) {
        val h = hid ?: return
        val d = host ?: return
        val wait = maxOf(12L, gapMs) - (System.currentTimeMillis() - lastSent)
        if (wait > 0) sleep(wait)
        val gap = (System.currentTimeMillis() - lastSent).coerceIn(12, 150)
        lastSent = System.currentTimeMillis()
        val x = dx.coerceIn(-127, 127)
        val y = dy.coerceIn(-127, 127)
        if (tracking && (x != 0 || y != 0)) trace += intArrayOf(x, y, gap.toInt())
        // 藍牙忙的時候 sendReport 會回 false（報告被丟掉）；重試幾次，免得「放開」沒送到、球一直黏在手上
        var ok = false
        for (i in 0 until 4) {
            ok = if (bootProtocol) {
                h.sendReport(d, 0, byteArrayOf(buttons.toByte(), x.toByte(), y.toByte()))
            } else {
                h.sendReport(d, REPORT_ID, byteArrayOf(buttons.toByte(), x.toByte(), y.toByte(), 0))
            }
            if (ok) break
            sleep(6)
        }
        if (!ok && abs(dx) + abs(dy) + buttons > 0) log("送出滑鼠動作失敗（連線斷了？）")
    }

    private fun sleep(ms: Long) = try { Thread.sleep(ms) } catch (_: InterruptedException) {}

    // ───────── 藍牙 HID 設定 ─────────

    private val proxyListener = object : BluetoothProfile.ServiceListener {
        override fun onServiceConnected(profile: Int, proxy: BluetoothProfile) {
            if (profile != BluetoothProfile.HID_DEVICE) return
            val h = proxy as BluetoothHidDevice
            hid = h
            val sdp = BluetoothHidDeviceAppSdpSettings(
                "Vesper Mouse", "Vesper 滑 Reels", "Vesper",
                BluetoothHidDevice.SUBCLASS1_MOUSE, DESCRIPTOR,
            )
            val qos = BluetoothHidDeviceAppQosSettings(
                BluetoothHidDeviceAppQosSettings.SERVICE_BEST_EFFORT, 800, 9, 0, 11250,
                BluetoothHidDeviceAppQosSettings.MAX,
            )
            if (!h.registerApp(sdp, null, qos, callbackExec, hidCallback)) {
                log("註冊滑鼠失敗：先把 Serverless Bluetooth Keyboard & Mouse 完全關掉，再重開這個 App")
            }
        }

        override fun onServiceDisconnected(profile: Int) {
            hid = null
            registered = false
            host = null
            onStateChanged?.invoke()
        }
    }

    private val hidCallback = object : BluetoothHidDevice.Callback() {
        override fun onAppStatusChanged(pluggedDevice: BluetoothDevice?, registered: Boolean) {
            this@HidMouse.registered = registered
            if (!registered) {
                log("滑鼠功能被關掉了（可能有其他 App 在當滑鼠）")
                host = null
            } else {
                log("滑鼠功能準備好了")
                // 以前連過的 iPhone：自動重連
                val target = pluggedDevice
                    ?: prefs.hostAddress?.let { addr -> bondedDevices().firstOrNull { it.address == addr } }
                if (target != null) hid?.connect(target)
            }
            onStateChanged?.invoke()
        }

        override fun onConnectionStateChanged(device: BluetoothDevice, state: Int) {
            when (state) {
                BluetoothProfile.STATE_CONNECTED -> {
                    host = device
                    bootProtocol = false
                    prefs.hostAddress = device.address
                    log("已經以滑鼠身分連上 ${device.name ?: device.address}")
                    homeAfterConnect()
                }
                BluetoothProfile.STATE_DISCONNECTED -> {
                    if (host?.address == device.address) host = null
                    known = false
                    log("和 ${device.name ?: device.address} 斷線了")
                }
            }
            onStateChanged?.invoke()
        }

        override fun onGetReport(device: BluetoothDevice, type: Byte, id: Byte, bufferSize: Int) {
            val h = hid ?: return
            if (type == BluetoothHidDevice.REPORT_TYPE_INPUT && (id == REPORT_ID.toByte() || id.toInt() == 0)) {
                h.replyReport(device, type, id, byteArrayOf(0, 0, 0, 0))
            } else {
                h.reportError(device, BluetoothHidDevice.ERROR_RSP_INVALID_RPT_ID)
            }
        }

        override fun onSetReport(device: BluetoothDevice, type: Byte, id: Byte, data: ByteArray) {
            hid?.reportError(device, BluetoothHidDevice.ERROR_RSP_SUCCESS)
        }

        override fun onSetProtocol(device: BluetoothDevice, protocol: Byte) {
            bootProtocol = protocol == BluetoothHidDevice.PROTOCOL_BOOT_MODE
        }

        override fun onVirtualCableUnplug(device: BluetoothDevice) {
            if (host?.address == device.address) host = null
            log("${device.name ?: device.address} 取消了滑鼠配對")
            onStateChanged?.invoke()
        }
    }

    companion object {
        /** 滑動最多用到中心點到螢幕邊緣的多少（留空間給 iPhone 的加速） */
        const val EDGE_USE = 0.5f
        private const val REPORT_ID = 1

        /** 三鍵滑鼠＋X／Y＋滾輪，每次 4 個位元組：按鍵、dx、dy、滾輪 */
        private val DESCRIPTOR = byteArrayOf(
            0x05, 0x01,                     // Usage Page (Generic Desktop)
            0x09, 0x02,                     // Usage (Mouse)
            0xA1.toByte(), 0x01,            // Collection (Application)
            0x85.toByte(), REPORT_ID.toByte(), //   Report ID (1)
            0x09, 0x01,                     //   Usage (Pointer)
            0xA1.toByte(), 0x00,            //   Collection (Physical)
            0x05, 0x09,                     //     Usage Page (Buttons)
            0x19, 0x01,                     //     Usage Minimum (1)
            0x29, 0x03,                     //     Usage Maximum (3)
            0x15, 0x00,                     //     Logical Minimum (0)
            0x25, 0x01,                     //     Logical Maximum (1)
            0x95.toByte(), 0x03,            //     Report Count (3)
            0x75, 0x01,                     //     Report Size (1)
            0x81.toByte(), 0x02,            //     Input (Data, Var, Abs)
            0x95.toByte(), 0x01,            //     Report Count (1)
            0x75, 0x05,                     //     Report Size (5)
            0x81.toByte(), 0x03,            //     Input (Const) 補齊 8 位元
            0x05, 0x01,                     //     Usage Page (Generic Desktop)
            0x09, 0x30,                     //     Usage (X)
            0x09, 0x31,                     //     Usage (Y)
            0x09, 0x38,                     //     Usage (Wheel)
            0x15, 0x81.toByte(),            //     Logical Minimum (-127)
            0x25, 0x7F,                     //     Logical Maximum (127)
            0x75, 0x08,                     //     Report Size (8)
            0x95.toByte(), 0x03,            //     Report Count (3)
            0x81.toByte(), 0x06,            //     Input (Data, Var, Rel)
            0xC0.toByte(),                  //   End Collection
            0xC0.toByte(),                  // End Collection
        )
    }
}
