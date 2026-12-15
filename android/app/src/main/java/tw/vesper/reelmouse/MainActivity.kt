package tw.vesper.reelmouse

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

/** 設定和測試畫面。平常不用開著：服務在背景跑，Vesper 直接下指令。 */
@SuppressLint("MissingPermission", "SetTextI18n")
class MainActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var logView: TextView
    private lateinit var prefs: Prefs
    private val fields = mutableMapOf<String, EditText>()
    private lateinit var homeX: CheckBox

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)
        setContentView(buildUi())
        if (askPermissions()) MouseService.start(this)
    }

    override fun onResume() {
        super.onResume()
        MouseService.listener = { runOnUiThread { refresh() } }
        refresh()
    }

    override fun onPause() {
        MouseService.listener = null
        super.onPause()
    }

    // ───────── 權限 ─────────

    private fun neededPermissions(): List<String> {
        val list = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 31) {
            list += Manifest.permission.BLUETOOTH_CONNECT
            list += Manifest.permission.BLUETOOTH_ADVERTISE
        }
        if (Build.VERSION.SDK_INT >= 33) list += Manifest.permission.POST_NOTIFICATIONS
        return list.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    /** 回傳 true 表示權限都有了 */
    private fun askPermissions(): Boolean {
        val need = neededPermissions()
        if (need.isEmpty()) return true
        requestPermissions(need.toTypedArray(), 1)
        return false
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (neededPermissions().none { it != Manifest.permission.POST_NOTIFICATIONS }) {
            MouseService.start(this)
        } else {
            toast("沒有藍牙權限就沒辦法當滑鼠")
        }
    }

    // ───────── 畫面 ─────────

    private fun buildUi(): View {
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(16), dp(16), dp(32))
        }
        col.addView(TextView(this).apply {
            text = "Vesper 滑鼠"
            textSize = 24f
            setTypeface(typeface, Typeface.BOLD)
        })
        status = TextView(this).apply { textSize = 15f; setPadding(0, dp(8), 0, dp(8)) }
        col.addView(status)

        col.addView(header("1. 配對和連線"))
        col.addView(row(
            button("讓 iPhone 找到我") {
                startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                    .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 120))
            },
            button("連到 iPhone") { pickHost() },
        ))
        col.addView(row(
            button("開始") { if (askPermissions()) MouseService.start(this) },
            button("關掉") { MouseService.stop(this) },
        ))

        col.addView(header("2. 測試（打開 IG Reels 再按）"))
        col.addView(row(
            button("⬆︎ 下一支") { withMouse { it.next() } },
            button("⬇︎ 上一支") { withMouse { it.prev() } },
            button("游標歸位") { withMouse { it.center() } },
        ))

        col.addView(row(
            button("🎯 丟球（寶可夢）") { withMouse { it.throwBall() } },
            button("✅ 確定") { withMouse { it.ok() } },
            button("✖️ 關掉") { withMouse { it.close() } },
        ))

        col.addView(header("校正點擊位置（看游標有沒有停在對的地方）"))
        col.addView(row(
            button("移到中間") { withMouse { it.pointAt(0.5f, 0.5f) } },
            button("移到右上") { withMouse { it.pointAt(0.9f, 0.15f) } },
            button("移到左下") { withMouse { it.pointAt(0.1f, 0.85f) } },
            button("移到寶貝球") { withMouse { it.pointAt(0.5f, prefs.ballYPct / 100f) } },
            button("移到確定") { withMouse { it.pointAt(prefs.okXPct / 100f, prefs.okYPct / 100f) } },
            button("移到 X") { withMouse { it.pointAt(prefs.closeXPct / 100f, prefs.closeYPct / 100f) } },
        ))

        col.addView(header("3. 微調游標位置"))
        col.addView(row(
            button("←") { withMouse { it.nudge(-30, 0) } },
            button("↑") { withMouse { it.nudge(0, -30) } },
            button("↓") { withMouse { it.nudge(0, 30) } },
            button("→") { withMouse { it.nudge(30, 0) } },
        ))

        col.addView(header("4. 手勢設定"))
        col.addView(field("dragDistance", "往上／往下拖多遠", prefs.dragDistance))
        col.addView(field("step", "每一步移動多少（大＝快，最多 127）", prefs.step))
        col.addView(field("stepDelayMs", "每一步間隔（毫秒）", prefs.stepDelayMs))
        col.addView(field("centerX", "從左邊往右移多少到中間", prefs.centerX))
        col.addView(field("okXPct", "確定按鈕：左右（%，左 0／右 100）", prefs.okXPct))
        col.addView(field("okYPct", "確定按鈕：上下（%，上 0／下 100）", prefs.okYPct))
        col.addView(field("closeXPct", "X 按鈕：左右（%）", prefs.closeXPct))
        col.addView(field("closeYPct", "X 按鈕：上下（%）", prefs.closeYPct))
        col.addView(field("ballYPct", "丟球：寶貝球高度（%，上 0／下 100）", prefs.ballYPct))
        col.addView(field("throwDistance", "丟球：往上甩多遠", prefs.throwDistance))
        col.addView(field("throwStep", "丟球：每一步多少（大＝球飛更遠，最多 127）", prefs.throwStep))
        col.addView(field("screenW", "校正：最左到最右要多少", prefs.screenW))
        col.addView(field("screenH", "校正：最底到最頂要多少", prefs.screenH))
        col.addView(field("tapStep", "點擊時每一步多少（小＝準）", prefs.tapStep))
        col.addView(field("reelFromBottom", "丟完球：從最底往上移多少回到 Reels 高度", prefs.reelFromBottom))
        homeX = CheckBox(this).apply {
            text = "每次先把游標推到左邊再歸位（避開右上角控制中心）"
            isChecked = prefs.homeX
        }
        col.addView(homeX)
        col.addView(button("儲存設定") { saveSettings() })

        col.addView(header("紀錄"))
        logView = TextView(this).apply { textSize = 12f; typeface = Typeface.MONOSPACE }
        col.addView(logView)

        return ScrollView(this).apply { addView(col) }
    }

    private fun refresh() {
        val s = MouseService.instance
        status.text = if (s == null) {
            "服務沒開。按「開始」。"
        } else {
            val m = s.mouse
            val b = s.ble
            buildString {
                append(when {
                    m.connected -> "🖱 滑鼠：已連上 ${m.hostName}"
                    m.registered -> "🖱 滑鼠：準備好了，還沒連上 iPhone"
                    else -> "🖱 滑鼠：還沒準備好"
                })
                append("\n")
                append(when {
                    b.clientCount > 0 -> "📡 Vesper：已連上"
                    b.advertising -> "📡 Vesper：等她連上來"
                    else -> "📡 Vesper：BLE 沒開"
                })
                if (MouseService.lastCommand.isNotEmpty()) append("\n最後指令：${MouseService.lastCommand}")
            }
        }
        logView.text = synchronized(MouseService.logLines) { MouseService.logLines.joinToString("\n") }
    }

    private fun withMouse(action: (HidMouse) -> String?) {
        val s = MouseService.instance ?: return toast("服務沒開")
        action(s.mouse)?.let { toast(it) }
    }

    private fun pickHost() {
        val s = MouseService.instance ?: return toast("服務沒開")
        val devices = s.mouse.bondedDevices()
        if (devices.isEmpty()) return toast("還沒有配對過的裝置，先按「讓 iPhone 找到我」，再到 iPhone 的藍牙設定配對")
        AlertDialog.Builder(this)
            .setTitle("選你的 iPhone")
            .setItems(devices.map { it.name ?: it.address }.toTypedArray()) { _, i -> s.mouse.connect(devices[i]) }
            .show()
    }

    private fun saveSettings() {
        fun v(k: String, def: Int) = fields[k]?.text?.toString()?.toIntOrNull()?.coerceAtLeast(1) ?: def
        prefs.dragDistance = v("dragDistance", prefs.dragDistance)
        prefs.step = v("step", prefs.step).coerceAtMost(127)
        prefs.stepDelayMs = v("stepDelayMs", prefs.stepDelayMs)
        prefs.centerX = v("centerX", prefs.centerX)
        prefs.ballYPct = v("ballYPct", prefs.ballYPct).coerceIn(1, 99)
        prefs.okXPct = v("okXPct", prefs.okXPct).coerceIn(1, 99)
        prefs.okYPct = v("okYPct", prefs.okYPct).coerceIn(1, 99)
        prefs.closeXPct = v("closeXPct", prefs.closeXPct).coerceIn(1, 99)
        prefs.closeYPct = v("closeYPct", prefs.closeYPct).coerceIn(1, 99)
        prefs.throwDistance = v("throwDistance", prefs.throwDistance)
        prefs.throwStep = v("throwStep", prefs.throwStep).coerceAtMost(127)
        prefs.reelFromBottom = v("reelFromBottom", prefs.reelFromBottom)
        prefs.screenW = v("screenW", prefs.screenW)
        prefs.screenH = v("screenH", prefs.screenH)
        prefs.tapStep = v("tapStep", prefs.tapStep).coerceAtMost(127)
        prefs.homeX = homeX.isChecked
        toast("存好了")
    }

    // ───────── 小工具 ─────────

    private fun header(t: String) = TextView(this).apply {
        text = t
        textSize = 17f
        setTypeface(typeface, Typeface.BOLD)
        setPadding(0, dp(20), 0, dp(6))
    }

    private fun button(t: String, onClick: () -> Unit) = Button(this).apply {
        text = t
        isAllCaps = false
        setOnClickListener { onClick() }
    }

    private fun row(vararg views: View) = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER
        for (v in views) addView(v, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
    }

    private fun field(key: String, label: String, value: Int) = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(TextView(context).apply { text = label }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 2f))
        val e = EditText(context).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setText(value.toString())
            gravity = Gravity.END
        }
        fields[key] = e
        addView(e, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
    }

    private fun toast(t: String) = Toast.makeText(this, t, Toast.LENGTH_LONG).show()

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
}
