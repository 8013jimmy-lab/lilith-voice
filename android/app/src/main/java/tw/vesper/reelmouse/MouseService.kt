package tw.vesper.reelmouse

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 常駐服務：同時當 iPhone 的藍牙滑鼠，也開著 BLE 等 Vesper 下指令。
 * 做成前景服務（通知列會有一條），ColorOS 比較不會把它殺掉。
 */
class MouseService : Service() {
    lateinit var prefs: Prefs; private set
    lateinit var mouse: HidMouse; private set
    lateinit var ble: BleCommandServer; private set
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        prefs = Prefs(this)
        mouse = HidMouse(this, prefs, ::log)
        ble = BleCommandServer(this, ::handleCommand, ::log)
        mouse.onStateChanged = { changed() }
        ble.onStateChanged = { changed() }
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!started) {
            started = true
            goForeground()
            // 螢幕關著時 CPU 也要準時送出滑鼠動作，不然拖曳會一頓一頓
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "vesper:mouse").apply { acquire() }
            mouse.start()
            ble.start()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        ble.stop()
        mouse.stop()
        wakeLock?.let { if (it.isHeld) it.release() }
        instance = null
        started = false
        changed()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** 收到 Vesper 的指令 */
    private fun handleCommand(cmd: String): String {
        lastCommand = "${time()} $cmd"
        val err = when (cmd) {
            "next", "up", "下一支", "往上", "往上滑" -> mouse.next()
            "prev", "previous", "down", "上一支", "往下", "往下滑" -> mouse.prev()
            "center", "home" -> mouse.center()
            "throw", "丟球" -> mouse.throwBall()
            "ok", "確定" -> mouse.ok()
            "close", "x", "關掉" -> mouse.close()
            else -> if (cmd.startsWith("throw:")) {
                val v = cmd.substringAfter(":").split(",").mapNotNull { it.trim().toFloatOrNull() }
                if (v.size >= 2) mouse.throwFrom(v[0], v[1], v.getOrElse(2) { 1f }) else "格式要像 throw:0.5,0.88,1.0"
            } else if (cmd.startsWith("tap:") || cmd.startsWith("point:")) {
                val xy = cmd.substringAfter(":").split(",").mapNotNull { it.trim().toFloatOrNull() }
                if (xy.size == 2) {
                    if (cmd.startsWith("tap:")) mouse.tapAt(xy[0], xy[1]) else mouse.pointAt(xy[0], xy[1])
                } else "座標格式要像 tap:0.5,0.6"
            } else "不認得的指令：$cmd"
        }
        val result = if (err == null) "ok:$cmd" else "err:$err"
        log(if (err == null) "Vesper：$cmd" else "Vesper：$cmd → $err")
        return result
    }

    private fun goForeground() {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL, "Vesper 滑鼠", NotificationManager.IMPORTANCE_LOW)
        )
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, MouseService::class.java).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE,
        )
        val n = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_mouse)
            .setContentTitle("Vesper 滑鼠開著")
            .setContentText("等 Vesper 叫我滑 Reels")
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "關掉", stop).build())
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(NOTIF_ID, n)
        }
    }

    private fun log(msg: String) {
        synchronized(logLines) {
            logLines.add(0, "${time()} $msg")
            while (logLines.size > 40) logLines.removeAt(logLines.size - 1)
        }
        changed()
    }

    private fun time() = SimpleDateFormat("HH:mm:ss", Locale.TAIWAN).format(Date())

    private fun changed() = listener?.invoke()

    companion object {
        private const val CHANNEL = "mouse"
        private const val NOTIF_ID = 1
        private const val ACTION_STOP = "stop"

        @Volatile var instance: MouseService? = null; private set
        @Volatile private var started = false
        @Volatile var lastCommand: String = ""; private set
        val logLines = mutableListOf<String>()
        /** 畫面用來更新狀態（任何執行緒都可能呼叫） */
        @Volatile var listener: (() -> Unit)? = null

        fun start(context: Context) {
            val i = Intent(context, MouseService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i)
        }

        fun stop(context: Context) {
            context.startService(Intent(context, MouseService::class.java).setAction(ACTION_STOP))
        }
    }
}
