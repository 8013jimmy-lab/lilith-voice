package tw.vesper.reelmouse

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.app.Dialog
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

/** 設定和測試畫面。平常不用開著：服務在背景跑，Vesper 直接下指令。 */
@SuppressLint("MissingPermission", "SetTextI18n")
class MainActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var logView: TextView
    private lateinit var gestureInfo: TextView
    private lateinit var prefs: Prefs
    private val fields = mutableMapOf<String, EditText>()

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

        col.addView(header("中心點"))
        col.addView(TextView(this).apply {
            text = "游標平常停在這裡，往上滑、往下滑都從這裡開始。按「回中心點」，用箭頭移到你要的位置，再按「📍 設成中心點」。"
            textSize = 14f
        })
        col.addView(row(button("回中心點（偏掉時按）") { withMouse { it.center() } }))
        col.addView(row(
            button("←") { withMouse { it.nudge(-30, 0) } },
            button("↑") { withMouse { it.nudge(0, -30) } },
            button("↓") { withMouse { it.nudge(0, 30) } },
            button("→") { withMouse { it.nudge(30, 0) } },
        ))
        col.addView(row(
            button("📍 設成中心點") {
                withMouse { m ->
                    m.setHomeHere { msg ->
                        runOnUiThread {
                            fields["homeXPct"]?.setText(prefs.homeXPct.toString())
                            fields["homeYPct"]?.setText(prefs.homeYPct.toString())
                            toast(msg)
                        }
                    }
                }
            },
        ))


        col.addView(header("試試看（打開 IG Reels 或 Threads 再按）"))
        col.addView(row(
            button("⬆︎ 往上滑") { withMouse { it.next() } },
            button("⬇︎ 往下滑（點一下）") { withMouse { it.prev() } },
        ))

        // 其他設定都收在這裡，平常不用動
        val adv = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE }
        col.addView(button("進階設定 ▸") {}.apply {
            setOnClickListener {
                val show = adv.visibility != View.VISIBLE
                adv.visibility = if (show) View.VISIBLE else View.GONE
                text = if (show) "進階設定 ▾" else "進階設定 ▸"
            }
        })
        col.addView(adv)

        adv.addView(header("配對和連線"))
        adv.addView(row(
            button("讓 iPhone 找到我") {
                startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                    .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 120))
            },
            button("連到 iPhone") { pickHost() },
        ))
        adv.addView(row(
            button("開始") { if (askPermissions()) MouseService.start(this) },
            button("關掉") { MouseService.stop(this) },
        ))

        adv.addView(header("其他動作"))
        adv.addView(row(
            button("🎯 丟球（寶可夢）") { withMouse { it.throwBall() } },
            button("✅ 確定") { withMouse { it.ok() } },
            button("✖️ 關掉") { withMouse { it.close() } },
        ))

        adv.addView(header("錄動作（往上滑／往下滑照你滑的方式重播）"))
        gestureInfo = TextView(this).apply { textSize = 14f }
        adv.addView(gestureInfo)
        adv.addView(row(
            button("✍️ 錄往上滑") { recordGesture("next", "往上滑") },
            button("✍️ 錄往下滑") { recordGesture("prev", "往下滑") },
        ))
        adv.addView(row(
            button("清掉往上滑") { prefs.setGesture("next", null); showGestureInfo(); toast("往上滑改回用拖曳") },
            button("清掉往下滑") { prefs.setGesture("prev", null); showGestureInfo(); toast("往下滑改回用拖曳") },
        ))
        showGestureInfo()

        adv.addView(header("校正點擊位置（看游標有沒有停在對的地方）"))
        adv.addView(row(
            button("移到中間") { withMouse { it.pointAt(0.5f, 0.5f) } },
            button("移到右上") { withMouse { it.pointAt(0.9f, 0.15f) } },
            button("移到左下") { withMouse { it.pointAt(0.1f, 0.85f) } },
            button("移到確定") { withMouse { it.pointAt(prefs.okXPct / 100f, prefs.okYPct / 100f) } },
            button("移到 X") { withMouse { it.pointAt(prefs.closeXPct / 100f, prefs.closeYPct / 100f) } },
        ))

        adv.addView(row(
            button("🧭 自動校正（先在 iPhone 打開校正網頁）") { withMouse { it.autoCalibrate() } },
        ))

        adv.addView(header("數值設定"))
        adv.addView(field("dragDistance", "往上／往下拖多遠", prefs.dragDistance))
        adv.addView(field("step", "每一步移動多少（大＝快，最多 127）", prefs.step))
        adv.addView(field("gestureScalePct", "錄的動作放大（%，100 = 照錄的）", prefs.gestureScalePct))
        adv.addView(field("homeXPct", "中心點：左右（%，左 0／右 100）", prefs.homeXPct))
        adv.addView(field("homeYPct", "中心點：上下（%，上 0／下 100）放在寶貝球上", prefs.homeYPct))
        adv.addView(field("okXPct", "確定按鈕：左右（%，左 0／右 100）", prefs.okXPct))
        adv.addView(field("okYPct", "確定按鈕：上下（%，上 0／下 100）", prefs.okYPct))
        adv.addView(field("closeXPct", "X 按鈕：左右（%）", prefs.closeXPct))
        adv.addView(field("closeYPct", "X 按鈕：上下（%）", prefs.closeYPct))
        adv.addView(field("throwDistance", "丟球：往上甩多遠", prefs.throwDistance))
        adv.addView(field("throwStep", "丟球：每一步多少（大＝球飛更遠，最多 127）", prefs.throwStep))
        adv.addView(field("screenW", "校正：最左到最右要多少", prefs.screenW))
        adv.addView(field("screenH", "校正：最底到最頂要多少", prefs.screenH))
        adv.addView(field("tapStep", "點擊時每一步多少（小＝準）", prefs.tapStep))
        adv.addView(button("儲存設定") { saveSettings() })

        adv.addView(header("紀錄"))
        logView = TextView(this).apply { textSize = 12f; typeface = Typeface.MONOSPACE }
        adv.addView(logView)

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

    private fun showGestureInfo() {
        fun line(name: String, label: String): String {
            val g = prefs.gesture(name) ?: return "$label：沒錄，用拖曳設定"
            return "$label：重播錄的動作（${g.durationMs} 毫秒）"
        }
        gestureInfo.text = line("next", "⬆︎ 往上滑") + "\n" + line("prev", "⬇︎ 往下滑")
    }

    /** 全螢幕錄製畫面：這支 OPPO 的螢幕當作 iPhone 的螢幕，用手指滑一次 */
    @Suppress("DEPRECATION")
    private fun recordGesture(name: String, label: String) {
        val d = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        var recorded: Gesture? = null
        val info = TextView(this).apply {
            text = "把這個畫面當成 iPhone 螢幕，像在 iPhone 上「$label」那樣用手指滑一次。\n會從黃點（中心點）開始重播，所以只看你怎麼滑，從哪裡開始滑都可以。滑完可以重滑，滿意再按儲存。"
            textSize = 15f
            setTextColor(0xFFFFFFFF.toInt())
            setPadding(dp(16), dp(8), dp(16), dp(8))
        }
        val (hfx, hfy) = prefs.homeFraction()
        val pad = GesturePadView(this, hfx, hfy) { g ->
            recorded = g
            info.text = "錄到了：${g.durationMs} 毫秒、${g.points.size} 個點。滿意就按儲存，不然再滑一次。"
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(row(
                button("儲存") {
                    val g = recorded ?: return@button toast("還沒錄到，先滑一次")
                    prefs.setGesture(name, g)
                    showGestureInfo()
                    toast("存好了，$label 會照這個滑法")
                    d.dismiss()
                },
                button("取消") { d.dismiss() },
            ))
            addView(info)
        }
        val root = FrameLayout(this).apply {
            addView(pad, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(bar, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP))
        }
        d.setContentView(root)
        // 藏起導覽列，免得從下面往上滑變成回主畫面
        d.window?.decorView?.systemUiVisibility = (View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
            or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_FULLSCREEN
            or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
            or View.SYSTEM_UI_FLAG_LAYOUT_STABLE)
        d.show()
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
        prefs.gestureScalePct = v("gestureScalePct", prefs.gestureScalePct).coerceIn(10, 500)
        // 中心點的百分比有改，才改用百分比；沒改就保留「設成中心點」存的實際位置
        val hx = v("homeXPct", prefs.homeXPct).coerceIn(1, 99)
        val hy = v("homeYPct", prefs.homeYPct).coerceIn(1, 99)
        if (hx != prefs.homeXPct || hy != prefs.homeYPct) {
            prefs.homeXPct = hx
            prefs.homeYPct = hy
            prefs.homeUnitsX = -1
            prefs.homeUnitsY = -1
        }
        prefs.okXPct = v("okXPct", prefs.okXPct).coerceIn(1, 99)
        prefs.okYPct = v("okYPct", prefs.okYPct).coerceIn(1, 99)
        prefs.closeXPct = v("closeXPct", prefs.closeXPct).coerceIn(1, 99)
        prefs.closeYPct = v("closeYPct", prefs.closeYPct).coerceIn(1, 99)
        prefs.throwDistance = v("throwDistance", prefs.throwDistance)
        prefs.throwStep = v("throwStep", prefs.throwStep).coerceAtMost(127)
        prefs.screenW = v("screenW", prefs.screenW)
        prefs.screenH = v("screenH", prefs.screenH)
        prefs.tapStep = v("tapStep", prefs.tapStep).coerceAtMost(127)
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
