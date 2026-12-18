// 她說要做的事，真的在手機上做：鬧鐘（AlarmKit）、提醒事項、行事曆（EventKit）
// 做不到就老實講，不能嘴上說好、手機卻沒動。
// 按掉她設的鬧鐘會念早安簡報（MorningBrief.swift）
// Info 要加：
//   NSAlarmKitUsageDescription（鬧鐘）
//   NSCalendarsFullAccessUsageDescription（Privacy - Calendars Full Access Usage Description，早安簡報讀行事曆）
//   NSRemindersFullAccessUsageDescription（Privacy - Reminders Full Access Usage Description）
//   NSCalendarsWriteOnlyAccessUsageDescription（Privacy - Calendars Write Only Usage Description）
import AlarmKit
import EventKit
import Foundation
import SwiftUI

@available(iOS 26.0, *)
nonisolated struct VesperAlarmMeta: AlarmMetadata {}

enum PhoneActions {
    nonisolated struct Outcome: Sendable {
        /// 有值就用這句取代她原本要講的話（例如「沒設成功」）
        var say: String?
        /// 畫面上的小字
        var note: String
    }

    nonisolated private struct Fail: Error { let why: String }

    /// 先做鬧鐘、提醒、行事曆，再讓她開口。沒有這些動作就回 nil。
    @MainActor
    static func run(_ json: [String: Any], reply: String) async -> Outcome? {
        var list = (json["actions"] as? [[String: Any]]) ?? []
        if list.isEmpty, let t = json["action"] as? String {
            var a = json; a["type"] = t; list = [a]
        }
        let zh = BaseVoice.isChinese(reply)   // 英文句子裡只有「守呈」兩個中文字，還是算英文
        var oks: [String] = []
        var fails: [String] = []
        for a in list {
            let type = a["type"] as? String ?? ""
            let title = (a["title"] as? String) ?? ""
            let when = (a["when"] as? String) ?? ""
            do {
                switch type {
                case "alarm":
                    guard #available(iOS 26.0, *) else {
                        throw Fail(why: zh ? "鬧鐘要 iOS 26 以上才能設" : "Alarms need iOS 26 or newer")
                    }
                    let d = try await alarm(when: when, title: title)
                    oks.append("⏰ 鬧鐘 \(clock(d)) 設好了")
                case "reminder":
                    try await reminder(title: title, when: when)
                    oks.append("✓ 提醒：\(title)\(when.isEmpty ? "" : " \(when)")")
                case "event":
                    try await event(title: title, when: when, end: (a["end"] as? String) ?? "", location: (a["location"] as? String) ?? "")
                    oks.append("✓ 行事曆：\(title) \(when)")
                case "message":
                    throw Fail(why: zh ? "傳訊息在這個畫面還不能用" : "I can't send messages from here yet")
                case "media":
                    throw Fail(why: zh ? "控制音樂在這個畫面還不能用" : "I can't control music from here yet")
                default:
                    continue
                }
            } catch let f as Fail {
                fails.append(f.why)
            } catch {
                fails.append(error.localizedDescription)
            }
        }
        if oks.isEmpty && fails.isEmpty { return nil }
        if fails.isEmpty { return Outcome(say: nil, note: oks.joined(separator: "\n")) }
        let why = fails.joined(separator: "；")
        let say = zh ? "抱歉，我沒做成：\(why)。你先自己設一下好嗎？" : "Sorry, that didn't work: \(why). Could you set it yourself for now?"
        return Outcome(say: say, note: (oks + ["沒做成：\(why)"]).joined(separator: "\n"))
    }

    // MARK: 鬧鐘

    @available(iOS 26.0, *)
    nonisolated static func alarm(when: String, title: String) async throws -> Date {
        guard Bundle.main.object(forInfoDictionaryKey: "NSAlarmKitUsageDescription") != nil else {
            throw Fail(why: "App 的 Info 還沒加 NSAlarmKitUsageDescription，不能設鬧鐘")
        }
        let date = try alarmDate(when)
        let m = AlarmManager.shared
        var st = m.authorizationState
        if st == .notDetermined { st = try await m.requestAuthorization() }
        guard st == .authorized else { throw Fail(why: "鬧鐘權限沒開（設定 → Vesper → 鬧鐘）") }
        let stop = AlarmButton(text: "停止", textColor: .white, systemImageName: "stop.circle")
        let name = title.isEmpty ? "Vesper 叫你起床" : title
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: name), stopButton: stop)
        let attrs = AlarmAttributes(presentation: AlarmPresentation(alert: alert), metadata: VesperAlarmMeta(), tintColor: Color.orange)
        // 按「停止」時跑 VesperAlarmStopIntent：停掉鬧鐘、念早安簡報（MorningBrief.swift）
        let id = UUID()
        let config = AlarmManager.AlarmConfiguration(schedule: .fixed(date), attributes: attrs,
                                                     stopIntent: VesperAlarmStopIntent(alarmID: id))
        _ = try await m.schedule(id: id, configuration: config)
        // 早上在背景要讀行事曆、提醒事項：趁 App 開著先問權限（不等你按，她照樣往下講）
        Task { @MainActor in await MorningBrief.askAccess() }
        return date
    }

    /// "07:00" → 下一次的 07:00；"2026-12-18 07:00" → 那一刻
    nonisolated static func alarmDate(_ when: String) throws -> Date {
        let w = when.trimmingCharacters(in: .whitespaces)
        if w.count > 5, let d = full(w) {
            guard d > Date() else { throw Fail(why: "\(w) 已經過了") }
            return d
        }
        let parts = w.suffix(5).split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else {
            throw Fail(why: "看不懂時間「\(w)」")
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var c = DateComponents(); c.hour = parts[0]; c.minute = parts[1]; c.second = 0
        guard let d = cal.nextDate(after: Date(), matching: c, matchingPolicy: .nextTime) else {
            throw Fail(why: "看不懂時間「\(w)」")
        }
        return d
    }

    // MARK: 提醒事項、行事曆

    nonisolated static func reminder(title: String, when: String) async throws {
        guard Bundle.main.object(forInfoDictionaryKey: "NSRemindersFullAccessUsageDescription") != nil else {
            throw Fail(why: "App 的 Info 還沒加提醒事項的權限說明")
        }
        let store = EKEventStore()
        guard try await store.requestFullAccessToReminders() else { throw Fail(why: "提醒事項權限沒開") }
        let r = EKReminder(eventStore: store)
        r.title = title.isEmpty ? "Vesper 的提醒" : title
        r.calendar = store.defaultCalendarForNewReminders()
        if !when.isEmpty {
            guard let d = full(when) else { throw Fail(why: "看不懂時間「\(when)」") }
            r.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: d)
            r.addAlarm(EKAlarm(absoluteDate: d))
        }
        try store.save(r, commit: true)
    }

    nonisolated static func event(title: String, when: String, end: String, location: String) async throws {
        guard Bundle.main.object(forInfoDictionaryKey: "NSCalendarsWriteOnlyAccessUsageDescription") != nil
                || Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil else {
            throw Fail(why: "App 的 Info 還沒加行事曆的權限說明")
        }
        guard let start = full(when) else { throw Fail(why: "看不懂時間「\(when)」") }
        let store = EKEventStore()
        // 已經給過權限（早安簡報要的完整權限也算）就不用再問；
        // 要問時照 Info 裡有的那個說明問，問了沒寫說明的那種權限 App 會直接閃退
        let status = EKEventStore.authorizationStatus(for: .event)
        let allowed: Bool
        if status == .fullAccess || status == .writeOnly {
            allowed = true
        } else if Bundle.main.object(forInfoDictionaryKey: "NSCalendarsWriteOnlyAccessUsageDescription") != nil {
            allowed = try await store.requestWriteOnlyAccessToEvents()
        } else {
            allowed = try await store.requestFullAccessToEvents()
        }
        guard allowed else { throw Fail(why: "行事曆權限沒開") }
        let e = EKEvent(eventStore: store)
        e.title = title.isEmpty ? "Vesper 排的行程" : title
        e.startDate = start
        e.endDate = full(end) ?? start.addingTimeInterval(3600)
        if !location.isEmpty { e.location = location }
        e.calendar = store.defaultCalendarForNewEvents
        try store.save(e, span: .thisEvent)
    }

    // MARK: 時間

    /// 網站給的是台北時間 "YYYY-MM-DD HH:mm"
    nonisolated static func full(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Taipei")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: String(s.trimmingCharacters(in: .whitespaces).prefix(16)))
    }

    nonisolated static func clock(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M/d HH:mm"
        return f.string(from: d)
    }
}
