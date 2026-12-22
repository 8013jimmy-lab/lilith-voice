// Vesper 自己開口：不用叫她，課快開始、作業快截止、重要訊息進來時她直接講。
//
// 怎麼做到的：App 在背景一直醒著（耳機待命開著時靠待命；關著時靠背景保持放的無聲），
// Nudge 自己每 5 秒叫一次 tick()，這裡每分鐘看一次有沒有該講的事。
// 不用推播、不用伺服器另外跑；真的要開口時才問一次網站（讓她用自己的話說，語言跟著中英切換走）。
//
// 她看什麼：
//   1. 課：下面這份課表（跟伺服器 api.mjs 的 TIMETABLE 同一份，到 2027-01-15），開始前幾分鐘（設定裡調，預設 10）
//   2. 手機行事曆的其他行程（例如臨時約的事）：開始前一樣幾分鐘
//   3. 作業截止：手機行事曆裡標題有「截止／作業／繳交／deadline／due」的行程（截止時間＝行程結束），
//      和標題有這些字、有到期時間的提醒事項。前一天晚上 8 點說一次、截止前 3 小時再說一次
//   4. 重要訊息：捷徑的「自動化」收到訊息或郵件時，執行「Vesper 轉告訊息」交給她（LINE、IG 這類 iOS 不讓任何 App 讀）
//
// 什麼時候不講：安靜時段（預設 23:30–07:30）、上課中、正在跟她對話、別的 App 在出聲（例如通話）、
// 上一句主動講的話不到 3 分鐘。沒戴耳機時預設不出聲：課和作業改傳一則文字通知，訊息就不管（原本的通知已經有了）。
import AppIntents
import AVFoundation
import Combine
import EventKit
import Foundation
import UIKit
import UserNotifications

@MainActor
final class Nudge: ObservableObject {
    static let shared = Nudge()
    private let d = UserDefaults.standard

    /// 設定頁看得到：最近一次做了什麼
    @Published private(set) var status = "還沒看過"

    // MARK: 設定（設定頁的 @AppStorage 用同樣的 key）

    var on: Bool { d.object(forKey: "nudgeOn") as? Bool ?? true }
    /// 上課、行程前幾分鐘開口
    var lead: Int { d.object(forKey: "nudgeLead") as? Int ?? 10 }
    /// 沒戴耳機（手機喇叭）也念出來
    var speakerOK: Bool { d.bool(forKey: "nudgeSpeaker") }
    /// 安靜時段（一天的第幾分鐘，台北時間）
    var quietFrom: Int { d.object(forKey: "nudgeQuietFrom") as? Int ?? (23 * 60 + 30) }
    var quietTo: Int { d.object(forKey: "nudgeQuietTo") as? Int ?? (7 * 60 + 30) }

    // MARK: 課表（跟伺服器 netlify/functions/api.mjs 的 TIMETABLE 一樣；改課表兩邊都要改）

    nonisolated static let timetable: [(Int, String, String, String)] = [
        (1, "08:10", "10:00", "職場專業英文簡報"), (1, "10:10", "11:55", "聽語知覺訓練與應用"), (1, "12:50", "14:35", "醫療照顧倫理"),
        (2, "10:10", "11:55", "聽覺損傷兒童與家庭"), (2, "12:50", "16:25", "初階臨床聽力學與實作"),
        (3, "08:10", "10:00", "AI程式設計與物理互動小遊戲"), (3, "12:50", "14:35", "人文精神(二)"),
        (4, "08:10", "10:00", "語音學"), (4, "14:00", "15:00", "小提琴課"),
        (5, "09:10", "11:55", "聽語儀器原理與操作"), (5, "12:50", "15:30", "兒童語言發展學"),
    ]
    nonisolated static let timetableEnd = "2027-01-15"
    nonisolated static let noClassDays: Set<String> = ["2026-12-25", "2027-01-01"]

    // MARK: 內部狀態

    nonisolated enum Kind: Sendable { case cls, event, deadline }
    nonisolated struct Item: Sendable {
        let key: String      // 講過就記下來，不會再講
        let kind: Kind
        let line: String     // 給她看的（她會用自己的話說）
        let plain: String    // 問不到網站、或只傳文字通知時用的
        let at: Date         // 排序用
    }
    nonisolated struct Msg: Sendable {
        let from: String
        let text: String
        let source: String
        let until: Date
    }

    private var lastLook = Date.distantPast
    private var lastSpoke = Date.distantPast
    private var working = false
    private var messages: [Msg] = []

    nonisolated static let tz = TimeZone(identifier: "Asia/Taipei") ?? .current
    nonisolated static var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }

    // MARK: 每 5 秒被叫一次

    private var timer: Timer?

    /// App 開起來時叫一次。以前只有耳機待命的檢查會叫 tick()，待命關著時她就不會自己開口
    func startTicking() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in Nudge.shared.tick() }
        }
    }

    func tick() {
        guard on, !working else { return }
        let now = Date()
        // 平常一分鐘看一次；有訊息在等的話 15 秒看一次
        let gap: TimeInterval = messages.isEmpty ? 55 : 15
        guard now.timeIntervalSince(lastLook) >= gap else { return }
        lastLook = now
        Task { await look() }
    }

    /// 捷徑自動化收到訊息時交進來。等到她講完（或決定不講）才回來
    func message(from: String, text: String, source: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !t.isEmpty else { return }
        messages.append(Msg(from: from.trimmingCharacters(in: .whitespacesAndNewlines), text: String(t.prefix(400)),
                            source: source, until: Date().addingTimeInterval(2 * 3600)))
        // 正在看的話等它看完
        var waited = 0
        while working, waited < 40 { try? await Task.sleep(nanoseconds: 500_000_000); waited += 1 }
        lastLook = Date()
        await look()
    }

    // MARK: 看一次

    private func look() async {
        guard !working else { return }
        working = true
        defer { working = false }
        let now = Date()
        messages.removeAll { $0.until < now }
        var fired = firedKeys()
        let items = await Self.dueItems(now, lead: lead).filter { fired[$0.key] == nil }
        guard !items.isEmpty || !messages.isEmpty else { return }

        if let why = blocked(now) {
            status = "\(Self.hm(now)) 有事要說，先等等：\(why)"
            return
        }

        let voice = Self.earbuds() || speakerOK
        // 先記下來：不管等一下講不講得成，都不會一直重講
        for it in items { fired[it.key] = now.timeIntervalSince1970 }
        saveFired(fired)
        let msgs = messages
        messages.removeAll()

        // 沒戴耳機：課和作業傳一則文字通知（不問網站，省一次），訊息就不管（原本就有通知）
        if !voice {
            if !items.isEmpty {
                await Self.notify(items.map(\.plain).joined(separator: "\n"))
                status = "\(Self.hm(now)) 沒戴耳機，傳了通知：\(items.map(\.plain).joined(separator: "；"))"
                SpeedLog.add("主動提醒（只傳通知）", start: now, items.map(\.plain).joined(separator: "；"))
            } else {
                status = "\(Self.hm(now)) 沒戴耳機，訊息不念"
            }
            return
        }

        // 1. 課、行程、作業（一起講）
        if !items.isEmpty {
            let text = await word(items) ?? items.map(\.plain).joined(separator: "，")
            let how = await say(text)
            lastSpoke = Date()
            status = "\(Self.hm(now)) \(how)：\(text)"
            SpeedLog.add("主動提醒", start: now, "\(items.map(\.plain).joined(separator: "；"))・\(how)")
        }
        // 2. 訊息（一則一則，她判斷要不要講）
        for m in msgs {
            if blocked(Date(), ignoreGap: true) != nil { break }
            let t0 = Date()
            guard let text = await ask(Self.messagePrompt(m)) else {
                status = "\(Self.hm(now)) 訊息：網站沒回話"
                continue
            }
            if Self.isSkip(text) {
                status = "\(Self.hm(now)) \(m.from) 的訊息她覺得不用講"
                SpeedLog.add("轉告訊息（略過）", start: t0, m.from)
                continue
            }
            let how = await say(text)
            lastSpoke = Date()
            status = "\(Self.hm(now)) \(how)：\(text)"
            SpeedLog.add("轉告訊息", start: t0, "\(m.from)・\(how)")
        }
    }

    /// 現在不能開口的原因；可以就回 nil
    private func blocked(_ now: Date, ignoreGap: Bool = false) -> String? {
        if Self.inQuiet(now, from: quietFrom, to: quietTo) { return "安靜時段" }
        if let c = Self.classNow(now) { return "正在上\(c)" }
        if Talk.shared.active || IslaPlayer.shared.holding || IslaPlayer.shared.isPlaying { return "正在跟她說話" }
        if AVAudioSession.sharedInstance().isOtherAudioPlaying { return "別的 App 在出聲（通話或音樂）" }
        if !ignoreGap, now.timeIntervalSince(lastSpoke) < 180 { return "剛剛才講過" }
        return nil
    }

    // MARK: 講出來

    /// 回傳怎麼講的（速度紀錄、設定頁用）
    private func say(_ text: String) async -> String {
        // 背景多要一點時間（換聲要幾秒），時間到一定要還
        let bg = NudgeBackgroundTime()
        bg.begin()
        defer { bg.end() }
        let active = UIApplication.shared.applicationState == .active
        // 先換好她的聲音：這時候耳機待命還在放無聲的聲音，App 在背景不會被暫停
        let r: Isla.Result
        do { r = try await Isla.shared.speak(text, background: !active) }
        catch {
            await Self.notify(text)
            return "換聲失敗，改傳通知"
        }
        // 待命中（或 App 開著）：跟對話走同一條路，會先讓耳機待命停一下、講完自己接回去
        if Wake.shared.wanted || active {
            if await Talk.shared.announce(text, voiced: r.url) { return "講了" }
            await Self.notify(text)
            return "正在對話，改傳通知"
        }
        // 沒在待命（例如自動化把 App 叫起來）：跟「Vesper 通知念」一樣
        do {
            let (_, how) = try await VoiceOut.say(r, text: text)
            return "講了（\(how)）"
        } catch {
            await Self.notify(text)
            return "念不出來，改傳通知"
        }
    }

    /// 請她用自己的話說（語言跟著網站的中英切換）。網站沒回就回 nil，用寫好的句子
    private func word(_ items: [Item]) async -> String? {
        let lines = items.sorted { $0.at < $1.at }.map { "- " + $0.line }.joined(separator: "\n")
        let prompt = "（這句不是他說的，是你自己注意到、主動要提醒他的事。現在 \(Self.hm(Date()))：\n\(lines)\n用一兩句自然的話主動跟他說，像剛好想到他；時間用說的，不要條列，不要問他要不要幫忙，不要提「系統」「提醒你」這種字。）"
        guard let t = await ask(prompt), !Self.isSkip(t) else { return nil }
        return t
    }

    nonisolated private static func messagePrompt(_ m: Msg) -> String {
        let src = m.source.isEmpty ? "" : "（\(m.source)）"
        return "（這句不是他說的：他手機剛收到\(src)「\(m.from.isEmpty ? "某人" : m.from)」傳來的訊息：「\(m.text)」。如果值得馬上讓他知道，用一兩句自然的話告訴他是誰傳的、大概說什麼，不用整段念。如果是廣告、驗證碼、自動通知、或不用馬上知道的群發，就只回 SKIP 這四個字母，其他什麼都不要說。）"
    }

    nonisolated private static func isSkip(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).uppercased()
        return s.count <= 12 && s.contains("SKIP")
    }

    private func ask(_ prompt: String) async -> String? {
        let s = Settings.shared
        let pw = s.password
        let site = s.siteURL.trimmingCharacters(in: .whitespaces)
        guard !pw.isEmpty, let url = URL(string: site + "/api/chat"),
              // nudge：這句不是他說的，伺服器不存進聊天紀錄、不讓她用工具（別人訊息裡的錢、要求不會被當成他的）
              let body = try? JSONSerialization.data(withJSONObject: ["text": prompt, "nudge": true] as [String: Any]) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(pw, forHTTPHeaderField: "x-password")
        req.httpBody = body
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = (j["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    nonisolated private static func notify(_ text: String) async {
        let c = UNMutableNotificationContent()
        c.title = "Vesper"
        c.body = text
        c.sound = .default
        c.threadIdentifier = "vesper-message"
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "nudge-\(Int(Date().timeIntervalSince1970 * 1000))", content: c, trigger: nil))
    }

    /// 聲音現在從耳機（有線、藍牙）或車上出來
    nonisolated static func earbuds() -> Bool {
        let ports: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { ports.contains($0.portType) }
    }

    // MARK: 講過的（存手機裡，留 3 天）

    private func firedKeys() -> [String: Double] {
        let all = d.dictionary(forKey: "nudgeFired") as? [String: Double] ?? [:]
        let cut = Date().timeIntervalSince1970 - 3 * 86400
        return all.filter { $0.value > cut }
    }

    private func saveFired(_ f: [String: Double]) { d.set(f, forKey: "nudgeFired") }

    // MARK: 該講的事

    /// 現在這一分鐘該講的事（還沒過濾講過的）
    nonisolated static func dueItems(_ now: Date, lead: Int) async -> [Item] {
        var out: [Item] = []
        let leadS = TimeInterval(lead * 60)
        // 1. 課
        let classes = classesOn(now)
        for c in classes where now >= c.start.addingTimeInterval(-leadS) && now < c.start {
            let mins = Int(ceil(c.start.timeIntervalSince(now) / 60))
            out.append(Item(key: "class|\(ymd(c.start))|\(c.title)", kind: .cls,
                            line: "「\(c.title)」\(hm(c.start)) 開始（還有 \(mins) 分鐘）",
                            plain: "\(c.title) \(hm(c.start)) 開始，還有 \(mins) 分鐘", at: c.start))
        }
        // 2. 行事曆：行程和作業截止
        let events = await calendarItems(from: now.addingTimeInterval(-6 * 3600), to: now.addingTimeInterval(30 * 3600))
        for e in events {
            if isDeadline(e.title) {
                let due = e.allDay ? endOfDay(e.start) : e.end
                if let it = deadlineItem(key: "ev|\(e.id)", title: e.title, due: due, now: now) { out.append(it) }
                continue
            }
            guard !e.allDay, now >= e.start.addingTimeInterval(-leadS), now < e.start else { continue }
            // 跟課表同一堂（行事曆裡也放了課）就不重複講
            if classes.contains(where: { abs($0.start.timeIntervalSince(e.start)) < 600 }) { continue }
            let mins = Int(ceil(e.start.timeIntervalSince(now) / 60))
            out.append(Item(key: "event|\(e.id)|\(Int(e.start.timeIntervalSince1970))", kind: .event,
                            line: "行事曆上的「\(e.title)」\(hm(e.start)) 開始（還有 \(mins) 分鐘）",
                            plain: "\(e.title) \(hm(e.start)) 開始，還有 \(mins) 分鐘", at: e.start))
        }
        // 3. 提醒事項裡的作業
        for r in await reminderItems(from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(30 * 3600)) where isDeadline(r.title) {
            if let it = deadlineItem(key: "rem|\(r.id)", title: r.title, due: r.due, now: now) { out.append(it) }
        }
        return out
    }

    /// 作業截止：前一天晚上 8 點（到 10 點前都算）、截止前 3 小時（到截止前 30 分鐘都算）
    nonisolated private static func deadlineItem(key: String, title: String, due: Date, now: Date) -> Item? {
        guard due > now else { return nil }
        let name = cleanTitle(title)
        let dayBefore = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: due))!
        let eve = cal.date(bySettingHour: 20, minute: 0, second: 0, of: dayBefore)!
        let slot: String
        if now >= eve, now < eve.addingTimeInterval(2 * 3600), due.timeIntervalSince(now) > 6 * 3600 {
            slot = "eve"
        } else if now >= due.addingTimeInterval(-3 * 3600), now < due.addingTimeInterval(-30 * 60) {
            slot = "3h"
        } else {
            return nil
        }
        let day = ymd(due) == ymd(now) ? "今天" : ymd(due) == ymd(now.addingTimeInterval(86400)) ? "明天" : dayName(due)
        let left = due.timeIntervalSince(now)
        let leftText = left >= 3600 ? "還有大約 \(Int((left / 3600).rounded())) 小時" : "還有 \(Int(left / 60)) 分鐘"
        return Item(key: "\(key)|\(slot)", kind: .deadline,
                    line: "作業「\(name)」\(day) \(hm(due)) 截止（\(leftText)）",
                    plain: "\(name) \(day) \(hm(due)) 截止", at: due)
    }

    nonisolated static func isDeadline(_ title: String) -> Bool {
        let t = title.lowercased()
        return ["截止", "作業", "繳交", "deadline", "due"].contains { t.contains($0) }
    }

    nonisolated static func cleanTitle(_ t: String) -> String {
        var s = t.trimmingCharacters(in: .whitespaces)
        for p in ["截止：", "截止:", "截止 "] where s.hasPrefix(p) { s = String(s.dropFirst(p.count)) }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: 課表

    nonisolated struct Class: Sendable { let title: String; let start: Date; let end: Date }

    nonisolated static func classesOn(_ now: Date) -> [Class] {
        let day = ymd(now)
        guard day <= timetableEnd, !noClassDays.contains(day) else { return [] }
        let wd = cal.component(.weekday, from: now) - 1   // 0 = 週日
        return timetable.filter { $0.0 == wd }.compactMap { c in
            guard let s = at(c.1, on: now), let e = at(c.2, on: now) else { return nil }
            return Class(title: c.3, start: s, end: e)
        }
    }

    /// 現在正在上的課（名字）
    nonisolated static func classNow(_ now: Date) -> String? {
        classesOn(now).first { now >= $0.start && now < $0.end }?.title
    }

    nonisolated private static func at(_ hhmm: String, on day: Date) -> Date? {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2 else { return nil }
        return cal.date(bySettingHour: p[0], minute: p[1], second: 0, of: day)
    }

    // MARK: 行事曆、提醒事項

    nonisolated struct CalItem: Sendable { let id: String; let title: String; let start: Date; let end: Date; let allDay: Bool }
    nonisolated struct RemItem: Sendable { let id: String; let title: String; let due: Date }

    nonisolated static func calendarItems(from: Date, to: Date) async -> [CalItem] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let store = EKEventStore()
        let pred = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: pred).map { e in
            CalItem(id: e.calendarItemIdentifier, title: (e.title ?? "").replacingOccurrences(of: "\n", with: " "),
                    start: e.startDate, end: e.endDate, allDay: e.isAllDay)
        }
    }

    nonisolated static func reminderItems(from: Date, to: Date) async -> [RemItem] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        let store = EKEventStore()
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: from, ending: to, calendars: nil)
        return await withCheckedContinuation { (c: CheckedContinuation<[RemItem], Never>) in
            store.fetchReminders(matching: pred) { @Sendable list in
                let items = (list ?? []).compactMap { r -> RemItem? in
                    let t = (r.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty, var comps = r.dueDateComponents else { return nil }
                    // 沒設時間的提醒事項：當天 23:59 截止
                    if comps.hour == nil { comps.hour = 23; comps.minute = 59 }
                    comps.calendar = comps.calendar ?? Nudge.cal
                    comps.timeZone = comps.timeZone ?? Nudge.tz
                    guard let due = comps.date else { return nil }
                    return RemItem(id: r.calendarItemIdentifier, title: t, due: due)
                }
                c.resume(returning: items)
            }
        }
    }

    // MARK: 時間

    nonisolated static func inQuiet(_ now: Date, from: Int, to: Int) -> Bool {
        let c = cal.dateComponents([.hour, .minute], from: now)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if from == to { return false }
        return from < to ? (m >= from && m < to) : (m >= from || m < to)
    }

    nonisolated static func hm(_ d: Date) -> String { fmt("HH:mm").string(from: d) }
    nonisolated static func ymd(_ d: Date) -> String { fmt("yyyy-MM-dd").string(from: d) }
    nonisolated static func dayName(_ d: Date) -> String { fmt("M/d").string(from: d) }
    nonisolated private static func endOfDay(_ d: Date) -> Date {
        cal.date(bySettingHour: 23, minute: 59, second: 0, of: d) ?? d
    }
    nonisolated private static func fmt(_ f: String) -> DateFormatter {
        let x = DateFormatter()
        x.locale = Locale(identifier: "en_US_POSIX")
        x.timeZone = tz
        x.dateFormat = f
        return x
    }

    // MARK: 設定頁的「接下來會講什麼」（不問網站、不花錢）

    /// 接下來 30 小時她會主動講的事，一行一個（時間是她開口的時間）
    func preview() async -> [String] {
        let now = Date()
        var lines: [(Date, String)] = []
        let leadS = TimeInterval(lead * 60)
        for offset in 0...1 {
            let day = now.addingTimeInterval(Double(offset) * 86400)
            for c in Self.classesOn(day) where c.start > now {
                lines.append((c.start.addingTimeInterval(-leadS), "課：\(c.title) \(Self.hm(c.start))"))
            }
        }
        let classes = Self.classesOn(now) + Self.classesOn(now.addingTimeInterval(86400))
        for e in await Self.calendarItems(from: now, to: now.addingTimeInterval(48 * 3600)) {
            if Self.isDeadline(e.title) {
                let due = e.allDay ? Self.endOfDay(e.start) : e.end
                lines.append((due.addingTimeInterval(-3 * 3600), "作業：\(Self.cleanTitle(e.title)) \(Self.dayName(due)) \(Self.hm(due)) 截止"))
            } else if !e.allDay, e.start > now, !classes.contains(where: { abs($0.start.timeIntervalSince(e.start)) < 600 }) {
                lines.append((e.start.addingTimeInterval(-leadS), "行程：\(e.title) \(Self.hm(e.start))"))
            }
        }
        for r in await Self.reminderItems(from: now, to: now.addingTimeInterval(48 * 3600)) where Self.isDeadline(r.title) {
            lines.append((r.due.addingTimeInterval(-3 * 3600), "提醒事項：\(r.title) \(Self.dayName(r.due)) \(Self.hm(r.due))"))
        }
        let quiet = { (d: Date) in Self.inQuiet(d, from: self.quietFrom, to: self.quietTo) ? "（安靜時段，不講）" : "" }
        var out = lines.filter { $0.0.timeIntervalSince(now) < 30 * 3600 }.sorted { $0.0 < $1.0 }.prefix(12)
            .map { "\(Self.dayName($0.0)) \(Self.hm($0.0))  \($0.1)\(quiet($0.0))" }
        if out.isEmpty { out.append("接下來 30 小時沒有要講的") }
        // 最後一行：她讀得到什麼（沒東西時才知道是權限、還是 iPhone 沒有那個行事曆）
        out.append(Self.calendarDiag())
        return out
    }

    /// 行事曆讀不讀得到、讀到幾個、有沒有 Google 的
    nonisolated static func calendarDiag() -> String {
        let st = EKEventStore.authorizationStatus(for: .event)
        guard st == .fullAccess else {
            let why: String
            switch st {
            case .writeOnly: why = "只能新增，讀不到（到 iPhone 設定 → Vesper → 行事曆，改成「完整取用」）"
            case .denied: why = "被拒絕了（到 iPhone 設定 → Vesper → 行事曆，改成「完整取用」）"
            case .restricted: why = "被限制了"
            default: why = "還沒給"
            }
            let info = Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil
            return "行事曆權限：\(why)" + (info ? "" : "。Info 少了「Privacy - Calendars Full Access Usage Description」，App 沒辦法問你")
        }
        let store = EKEventStore()
        let cals = store.calendars(for: .event)
        let google = cals.contains { c in
            let s = (c.source.title + " " + c.title).lowercased()
            return s.contains("gmail") || s.contains("google")
        }
        let n = store.events(matching: store.predicateForEvents(withStart: Date(), end: Date().addingTimeInterval(48 * 3600), calendars: nil)).count
        return "行事曆：讀得到 \(cals.count) 個（\(google ? "有" : "沒有") Google 的），接下來 48 小時有 \(n) 個行程"
    }
}

/// 背景多要的時間：時間到系統要收回時一定要還
@MainActor
private final class NudgeBackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "VesperNudge") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// 捷徑「自動化」用：收到訊息或郵件時交給 Vesper，她覺得重要就直接講（不重要就不出聲）
struct MessageNudgeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Vesper 轉告訊息"
    static let description = IntentDescription("把剛收到的訊息交給 Vesper：她覺得值得馬上讓你知道，就用她的聲音說是誰傳的、大概說什麼。安靜時段、上課中、沒戴耳機時不出聲。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "誰傳的")
    var from: String

    @Parameter(title: "內容")
    var text: String

    @Parameter(title: "從哪裡（例如 訊息、郵件）", default: "")
    var source: String

    static var parameterSummary: some ParameterSummary {
        Summary("把 \(\.$from) 的 \(\.$text) 交給 Vesper") {
            \.$source
        }
    }

    func perform() async throws -> some IntentResult {
        await Nudge.shared.message(from: from, text: text, source: source)
        return .result()
    }
}
