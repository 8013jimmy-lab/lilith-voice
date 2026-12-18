// 按掉 Vesper 的鬧鐘（AlarmKit）→ App 自己跑早安簡報、用她的聲音念出來。
// 為什麼要這個：捷徑的「鬧鐘停止時」自動化只認「時鐘」App 的鬧鐘，Vesper 設的鬧鐘觸發不了它。
//
// 流程（跟「Vesper Morning」捷徑一樣，用同一組網站 API，網站不用改）：
//   1. GET /api/morning：伺服器判斷要不要跑（4–16 點、一天一次）。捷徑也跑過的話這裡會拿到 no，不會念兩次。
//   2. 讀今天和之後的行事曆、今天到期的提醒事項、台中的天氣（Open-Meteo，跟主畫面同一個）
//   3. POST /api/chat（brief=1、ctx=上面那些）→ 她的早安簡報
//   4. 用她的聲音念（先直接播，播不出來改用通知音效）；聲音也出不來就傳一則文字通知
// 跟捷徑不同：不開起床歌、不等 5 分鐘（App 在背景不能開別的 App）。
//
// Info 要加：Privacy - Calendars Full Access Usage Description（NSCalendarsFullAccessUsageDescription）
// 提醒事項沿用 Privacy - Reminders Full Access Usage Description。
// 權限是在你叫她設鬧鐘的時候問（App 開著才問得了），按「允許」就好。
import AlarmKit
import AppIntents
import EventKit
import Foundation
import UIKit
import UserNotifications

/// 鬧鐘的「停止」按鈕：先把鬧鐘停掉，再念早安簡報
@available(iOS 26.0, *)
nonisolated struct VesperAlarmStopIntent: LiveActivityIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "停止 Vesper 的鬧鐘"
    static let description = IntentDescription("停止鬧鐘，然後念早安簡報。")
    static let openAppWhenRun: Bool = false
    static let isDiscoverable: Bool = false

    @Parameter(title: "鬧鐘 ID")
    var alarmID: String

    init() { alarmID = "" }
    init(alarmID: UUID) { self.alarmID = alarmID.uuidString }

    func perform() async throws -> some IntentResult {
        if let id = UUID(uuidString: alarmID) {
            try? AlarmManager.shared.stop(id: id)
        }
        await MorningBrief.run()
        return .result()
    }
}

@MainActor
enum MorningBrief {
    private static var running = false

    /// 叫她設鬧鐘時（App 開著）先問好讀行事曆、提醒事項的權限，早上在背景才讀得到
    static func askAccess() async {
        let store = EKEventStore()
        if Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil,
           EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            _ = try? await store.requestFullAccessToEvents()
        }
        if Bundle.main.object(forInfoDictionaryKey: "NSRemindersFullAccessUsageDescription") != nil,
           EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
            _ = try? await store.requestFullAccessToReminders()
        }
    }

    static func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        let t0 = Date()
        let s = Settings.shared
        let site = s.siteURL.trimmingCharacters(in: .whitespaces)
        let pw = s.password
        guard !pw.isEmpty else {
            await notify("早安！App 裡還沒填網站密碼，所以我沒辦法幫你看今天的行程。")
            return
        }
        // 在背景多要一點時間：問網站、換聲要十幾秒
        let bg = BackgroundTime()
        bg.begin()
        defer { bg.end() }

        // 1. 伺服器說今天要不要跑
        let gate = await getJSON(site + "/api/morning", pw: pw)
        guard let gate, (gate["go"] as? String) == "yes" else {
            let why = gate?["why"] as? String ?? "連不到網站"
            SpeedLog.add("早安簡報（沒跑）", start: t0, why)
            return
        }

        // 2. 行事曆、提醒事項、天氣一起抓
        let tc = Date()
        async let events = eventLines()
        async let todos = reminderTitles()
        async let weather = weatherLine()
        var lines = await events
        let rs = await todos
        if !rs.isEmpty { lines.append("今天到期的提醒事項：" + rs.prefix(8).joined(separator: "、")) }
        if let w = await weather { lines.append(w) }
        let ctx = lines.joined(separator: "\n")
        let ctxInfo = "行程 \(lines.count) 行・抓 \(SpeedLog.secs(tc)) 秒"

        // 3. 請她說今天要做的事
        let tr = Date()
        guard let reply = await postJSON(site + "/api/chat", pw: pw, body: ["brief": "1", "ctx": ctx]),
              let text = (reply["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            SpeedLog.add("早安簡報（失敗）", start: t0, "\(ctxInfo)・網站沒回話")
            await notify("早安！我剛剛連不到網站，今天的行程你先自己看一下好嗎？")
            return
        }
        let replyInfo = "網站 \(SpeedLog.secs(tr)) 秒"

        // 4. 用她的聲音念
        do {
            let active = UIApplication.shared.applicationState == .active
            let r = try await Isla.shared.speak(text, background: !active)
            let tp = Date()
            let (_, how) = try await VoiceOut.say(r, text: text)
            SpeedLog.add("早安簡報", start: t0, "\(ctxInfo)・\(replyInfo)・\(r.timing)・\(how) \(SpeedLog.secs(tp)) 秒")
        } catch {
            print("[早安] 念不出來：\(error)")
            SpeedLog.add("早安簡報（只傳文字）", start: t0, "\(ctxInfo)・\(replyInfo)・念不出來：\(error.localizedDescription)")
            await notify(text)
        }
    }

    // MARK: 網站

    nonisolated private static func getJSON(_ urlString: String, pw: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(pw, forHTTPHeaderField: "x-password")
        return await send(req)
    }

    nonisolated private static func postJSON(_ urlString: String, pw: String, body: [String: Any]) async -> [String: Any]? {
        guard let url = URL(string: urlString), let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(pw, forHTTPHeaderField: "x-password")
        req.httpBody = data
        return await send(req)
    }

    nonisolated private static func send(_ req: URLRequest) async -> [String: Any]? {
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            print("[早安] 網站回錯誤：\(json?["error"] as? String ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")")
            return nil
        }
        return json
    }

    // MARK: 行事曆、提醒事項

    /// 捷徑 B（看著回答）和 App 裡叫她時沒帶 ctx：自己讀手機行事曆（今天起 7 天）和今天到期的提醒事項，
    /// 她就答得出「今天／明天要幹嘛」。沒有行事曆權限就不帶（App 裡叫她設一次鬧鐘會先問權限）
    nonisolated static func phoneCtx() async -> String {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return "" }
        async let events = eventLines()
        async let todos = reminderTitles()
        var lines = await events
        let rs = await todos
        if !rs.isEmpty { lines.append("今天到期的提醒事項：" + rs.prefix(8).joined(separator: "、")) }
        return lines.isEmpty ? "接下來 7 天手機行事曆都沒有行程" : lines.joined(separator: "\n")
    }

    /// 跟捷徑一樣一行一個「yyyy-MM-dd HH:mm 標題」（台北時間），伺服器會挑出今天的
    nonisolated static func eventLines() async -> [String] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            print("[早安] 沒有讀行事曆的權限")
            return []
        }
        let store = EKEventStore()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 7, to: start) else { return [] }
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = cal.timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let day = DateFormatter()
        day.locale = f.locale
        day.timeZone = cal.timeZone
        day.dateFormat = "yyyy-MM-dd"
        return store.events(matching: pred)
            .sorted { $0.startDate < $1.startDate }
            .prefix(20)
            .map { e in
                let title = (e.title ?? "").replacingOccurrences(of: "\n", with: " ")
                // 全天的行程從今天開始算（跨好幾天的也算今天）
                let d = max(e.startDate, start)
                return e.isAllDay ? "\(day.string(from: d)) 全天 \(title)" : "\(f.string(from: e.startDate)) \(title)"
            }
    }

    nonisolated static func reminderTitles() async -> [String] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            print("[早安] 沒有讀提醒事項的權限")
            return []
        }
        let store = EKEventStore()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return [] }
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: start, ending: end, calendars: nil)
        return await withCheckedContinuation { (c: CheckedContinuation<[String], Never>) in
            store.fetchReminders(matching: pred) { @Sendable list in
                let titles = (list ?? []).compactMap { r -> String? in
                    let t = (r.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                }
                c.resume(returning: titles)
            }
        }
    }

    // MARK: 天氣（台中，跟主畫面同一個 Open-Meteo）

    nonisolated private static let lat = 24.1477, lon = 120.6736   // 台中（同 SkyModel 的 Astro）

    nonisolated private static func weatherLine() async -> String? {
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "timezone", value: "Asia/Taipei"),
            URLQueryItem(name: "forecast_days", value: "1"),
        ]
        guard let url = c.url,
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8)),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let cur = j["current"] as? [String: Any] ?? [:]
        let daily = j["daily"] as? [String: Any] ?? [:]
        func first(_ k: String) -> Double? {
            if let a = daily[k] as? [Double] { return a.first }
            if let a = daily[k] as? [Int] { return a.first.map(Double.init) }
            if let a = daily[k] as? [NSNumber] { return a.first?.doubleValue }
            return nil
        }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        let code = Int(first("weather_code") ?? num(cur["weather_code"]) ?? 0)
        var parts = ["天氣（台中）：\(describe(code))"]
        if let t = num(cur["temperature_2m"]) { parts.append("現在 \(Int(t.rounded()))°C") }
        if let lo = first("temperature_2m_min"), let hi = first("temperature_2m_max") {
            parts.append("今天 \(Int(lo.rounded()))–\(Int(hi.rounded()))°C")
        }
        if let p = first("precipitation_probability_max") { parts.append("降雨機率 \(Int(p.rounded()))%") }
        if let aqi = await airQuality() { parts.append("AQI \(aqi)") }
        return parts.joined(separator: "，")
    }

    nonisolated private static func airQuality() async -> Int? {
        var c = URLComponents(string: "https://air-quality-api.open-meteo.com/v1/air-quality")!
        c.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "current", value: "us_aqi"),
        ]
        guard let url = c.url,
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 6)),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cur = j["current"] as? [String: Any],
              let v = (cur["us_aqi"] as? NSNumber)?.doubleValue else { return nil }
        return Int(v.rounded())
    }

    nonisolated private static func describe(_ code: Int) -> String {
        switch code {
        case 0: return "晴天"
        case 1: return "大致晴朗"
        case 2: return "晴時多雲"
        case 3: return "陰天"
        case 45, 48: return "有霧"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57, 66, 67: return "凍雨"
        case 61: return "小雨"
        case 63: return "下雨"
        case 65: return "大雨"
        case 71, 73, 75, 77, 85, 86: return "下雪"
        case 80: return "陣雨"
        case 81: return "較大的陣雨"
        case 82: return "豪大陣雨"
        case 95: return "雷雨"
        case 96, 99: return "雷雨可能有冰雹"
        default: return "多雲"
        }
    }

    // MARK: 文字通知（念不出來時）

    private static func notify(_ text: String) async {
        let content = UNMutableNotificationContent()
        content.title = "Vesper"
        content.body = text
        content.sound = .default
        content.threadIdentifier = "vesper-message"
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "morning-\(Int(Date().timeIntervalSince1970 * 1000))", content: content, trigger: nil))
    }
}

/// 背景多要的時間：時間到系統要收回時一定要還
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "VesperMorning") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
