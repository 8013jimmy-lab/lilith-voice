package tw.vesper.reelmouse

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.view.MotionEvent
import android.view.View
import java.util.Locale

/**
 * 在 OPPO 螢幕上錄下來的一次滑動。
 * x、y 是 0～1（左上角 0,0），把 OPPO 的錄製畫面當成 iPhone 的螢幕；t 是從手指按下算起的毫秒。
 */
class Gesture(val points: List<Point>) {
    data class Point(val t: Long, val x: Float, val y: Float)

    val durationMs: Long get() = points.last().t

    /** 時間 t 時手指在哪（前後兩點之間線性內插） */
    fun at(t: Long): Pair<Float, Float> {
        if (t <= points.first().t) return points.first().x to points.first().y
        for (i in 1 until points.size) {
            val b = points[i]
            if (t <= b.t) {
                val a = points[i - 1]
                val f = if (b.t == a.t) 1f else (t - a.t).toFloat() / (b.t - a.t)
                return (a.x + (b.x - a.x) * f) to (a.y + (b.y - a.y) * f)
            }
        }
        return points.last().x to points.last().y
    }

    /** 存進 SharedPreferences 的文字：「t,x,y;t,x,y;…」 */
    fun encode(): String =
        points.joinToString(";") { String.format(Locale.US, "%d,%.4f,%.4f", it.t, it.x, it.y) }

    companion object {
        /** 最長錄幾毫秒（超過就當作手指已經放開） */
        const val MAX_MS = 3000L

        fun decode(s: String?): Gesture? {
            if (s.isNullOrBlank()) return null
            val pts = s.split(";").mapNotNull { part ->
                val v = part.split(",")
                if (v.size != 3) return@mapNotNull null
                val t = v[0].toLongOrNull() ?: return@mapNotNull null
                val x = v[1].toFloatOrNull() ?: return@mapNotNull null
                val y = v[2].toFloatOrNull() ?: return@mapNotNull null
                Point(t, x.coerceIn(0f, 1f), y.coerceIn(0f, 1f))
            }
            return if (pts.size >= 2) Gesture(pts) else null
        }
    }
}

/**
 * 錄製用的畫面：用手指滑一次，放開就錄好。
 * 黃點是中心點（App 設定裡的位置），綠點是這次的起點，白線是滑的路線。
 */
@SuppressLint("ViewConstructor", "ClickableViewAccessibility")
class GesturePadView(
    context: Context,
    private val homeX: Float,
    private val homeY: Float,
    private val onRecorded: (Gesture) -> Unit,
) : View(context) {
    private val points = mutableListOf<Gesture.Point>()
    private var downTime = 0L
    private var done = false

    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE; style = Paint.Style.STROKE; strokeWidth = 8f
        strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
    }
    private val dot = Paint(Paint.ANTI_ALIAS_FLAG)

    init { setBackgroundColor(Color.rgb(24, 24, 32)) }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (width == 0 || height == 0) return false
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                points.clear()
                done = false
                downTime = e.downTime
                add(e.eventTime, e.x, e.y)
            }
            MotionEvent.ACTION_MOVE -> {
                if (done) return true
                for (h in 0 until e.historySize) add(e.getHistoricalEventTime(h), e.getHistoricalX(h), e.getHistoricalY(h))
                add(e.eventTime, e.x, e.y)
                if (e.eventTime - downTime > Gesture.MAX_MS) finish()
            }
            MotionEvent.ACTION_UP -> {
                if (done) return true
                add(e.eventTime, e.x, e.y)
                finish()
            }
            MotionEvent.ACTION_CANCEL -> { points.clear(); done = false }
        }
        invalidate()
        return true
    }

    private fun add(time: Long, px: Float, py: Float) {
        val t = (time - downTime).coerceAtLeast(0)
        // 同一毫秒的點只留最後一個
        if (points.isNotEmpty() && points.last().t == t) points.removeAt(points.size - 1)
        points += Gesture.Point(t, (px / width).coerceIn(0f, 1f), (py / height).coerceIn(0f, 1f))
    }

    private fun finish() {
        done = true
        if (points.size >= 2) onRecorded(Gesture(points.toList()))
    }

    override fun onDraw(c: Canvas) {
        super.onDraw(c)
        val r = 18f
        dot.color = Color.rgb(255, 200, 0)
        c.drawCircle(homeX * width, homeY * height, r, dot)
        if (points.isEmpty()) return
        val p = Path()
        p.moveTo(points[0].x * width, points[0].y * height)
        for (pt in points.drop(1)) p.lineTo(pt.x * width, pt.y * height)
        c.drawPath(p, line)
        dot.color = Color.rgb(60, 220, 120)
        c.drawCircle(points[0].x * width, points[0].y * height, r, dot)
    }
}
