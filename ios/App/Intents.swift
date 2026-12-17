// 給「捷徑」用的動作：輸入文字，回傳Isla 念的聲音檔
import AppIntents
import AVFoundation
import UIKit
import UserNotifications
import UniformTypeIdentifiers

struct SpeakIntent: AppIntent {
    static let title: LocalizedStringResource = "Vesper 說話"
    static let description = IntentDescription("在手機上用 Vesper 的聲音念出文字，回傳聲音檔。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 Vesper 的聲音念 \(\.$text)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        // 捷徑通常在背景呼叫：這時不能用 GPU
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        return .result(value: IntentFile(fileURL: r.url, filename: "isla.wav", type: .wav))
    }
}

/// 念出來就馬上往下走：聲音在背景繼續播，捷徑可以同時「顯示結果」當字幕。
/// 需要在 Xcode 開 Background Modes → Audio；AudioPlaybackIntent 讓系統准許它在背景開始播放。
struct SpeakAndPlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Vesper 念出來"
    static let description = IntentDescription("用 Vesper 的聲音念出文字並直接播放，不等播完就繼續下一個動作（可以同時顯示字幕）。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    @Parameter(title: "等她講完", default: false)
    var waitUntilDone: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("用 Vesper 的聲音念出來 \(\.$text)") {
            \.$waitUntilDone
        }
    }

    func perform() async throws -> some IntentResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let t0 = Date()
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        let tp = Date()
        do {
            try await IslaPlayer.shared.play(r.url)
            SpeedLog.add("念出來", start: t0, "\(r.timing)・開始播 \(SpeedLog.secs(tp)) 秒")
        } catch {
            // 背景搶不到聲音（例如 YouTube Music 正在播）→ 改用通知音效念（這時通知是有聲音的）
            print("[Isla] 直接播放失敗：\(error)，改用通知音效")
            let secs = try await NotifySound.post(r.samples, sr: r.sr, text: clean)
            SpeedLog.add("念出來（改用通知）", start: t0, "\(r.timing)・發通知 \(SpeedLog.secs(tp)) 秒")
            if waitUntilDone { try? await Task.sleep(nanoseconds: UInt64((secs + 0.5) * 1_000_000_000)) }
            return .result()
        }
        // 開著遊戲（例如寶可夢）時通知音效會被吃掉，用這個直接播；等她講完再讓捷徑往下（免得馬上又開始聽寫）
        if waitUntilDone {
            let secs = Double(r.samples.count) / Double(max(r.sr, 1))
            try? await Task.sleep(nanoseconds: UInt64((secs + 0.4) * 1_000_000_000))
        }
        return .result()
    }
}

/// 在背景播放 Isla 的聲音（播完自動把音樂還給其他 App）
@MainActor
final class IslaPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = IslaPlayer()
    private var player: AVAudioPlayer?

    func play(_ url: URL) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            // 耳機待命開著時，音訊模式是它的（還在聽名字、接耳機按鍵），不要換掉
            if !Wake.shared.wanted {
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            try session.setActive(true)
        } catch {
            // 背景時有些情況不准壓低別人的聲音，改成跟其他聲音混在一起播
            let code = (error as NSError).code
            let fourCC = String(bytes: withUnsafeBytes(of: UInt32(truncatingIfNeeded: code).bigEndian, Array.init), encoding: .ascii) ?? "?"
            print("[Isla] 音訊工作階段（壓低音樂）失敗：\(code) '\(fourCC)'，改用混音")
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        }
        player?.stop()
        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else { throw VoiceError.badOutput("播放失敗") }
        player = p
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.player = nil
            if !Wake.shared.wanted {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}

/// 用「通知音效」念出來：iOS 不准 App 從背景開始播音樂，但准它發通知，通知的音效就是她的聲音。
/// 發完通知馬上往下走，捷徑接著「顯示結果」，字幕跟聲音就會同時出現。
/// 限制：靜音模式時沒聲音、音量跟著鈴聲音量、每個通知最多 30 秒（超過會自動切成好幾段接著播）。
struct NotifySpeakIntent: AppIntent {
    static let title: LocalizedStringResource = "Vesper 通知念"
    static let description = IntentDescription("用 Vesper 的聲音念出文字（透過通知音效播放），不等播完就繼續下一個動作。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    @Parameter(title: "等她講完", default: true)
    var waitUntilDone: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("用通知音效讓 Vesper 念 \(\.$text)") {
            \.$waitUntilDone
        }
    }

    func perform() async throws -> some IntentResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw VoiceError.badOutput("isla 還沒有通知權限：打開 isla App 一次，按「允許」")
        }
        let t0 = Date()
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        let tp = Date()
        let secs = try await NotifySound.post(r.samples, sr: r.sr, text: clean)
        SpeedLog.add("通知念", start: t0, "\(r.timing)・發通知 \(SpeedLog.secs(tp)) 秒")
        // 等她講完才往下走，免得捷徑馬上又開始聽寫、把她的話蓋掉
        if waitUntilDone {
            try? await Task.sleep(nanoseconds: UInt64((secs + 0.5) * 1_000_000_000))
        }
        return .result()
    }
}

enum NotifySound {
    static let maxSeconds = 28.0

    /// 聲音檔要放在 App 的 Library/Sounds 才能當通知音效
    static func soundsDir() throws -> URL {
        let lib = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = lib.appendingPathComponent("Sounds", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 一句一句當字幕：第一則通知帶整段聲音（會震一次），之後每句是「無聲」橫幅，
    /// 在她念到那句的時間點跳出來，不會再震。
    @discardableResult
    static func post(_ samples: [Float], sr: Int, text: String) async throws -> Double {
        let dir = try soundsDir()
        // 清掉舊的（留最近 10 分鐘的，免得還在播的被刪）
        let old = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in old {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(d) > 600 { try? FileManager.default.removeItem(at: f) }
        }
        let center = UNUserNotificationCenter.current()
        // 上一輪的字幕收掉（只收字幕，她傳的訊息留著）
        let oldSubs = await center.deliveredNotifications().filter { $0.request.content.threadIdentifier == "isla-voice" }
        center.removeDeliveredNotifications(withIdentifiers: oldSubs.map { $0.request.identifier })

        let total = Double(samples.count) / Double(sr)
        let (start, span) = speechSpan(samples, sr: sr)
        // iOS 的橫幅換太快會排隊、越來越慢，所以每條字幕至少停 minGap 秒
        let count = max(1, Int(span / minGap))
        let lines = sentences(text, count: count)
        let times = lineTimes(lines, start: start, span: span)

        // 聲音：超過 28 秒才切段
        let parts = split(samples, sr: sr)
        var soundAt: [(Double, String)] = []
        var off = 0.0
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        for (i, part) in parts.enumerated() {
            let name = "isla-\(stamp)-\(i).wav"
            try AudioIO.writeWav(part, sr: sr, to: dir.appendingPathComponent(name))
            soundAt.append((off, name))
            off += Double(part.count) / Double(sr)
        }

        // 合併成時間軸：每個時間點一則通知，字幕是當下那句；有聲音段就掛上去
        var events: [(t: Double, sound: String?)] = times.map { (t: $0, sound: String?.none) }
        for (t, name) in soundAt {
            if let k = events.firstIndex(where: { abs($0.t - t) < 0.6 }) { events[k].sound = name }
            else { events.append((t: t, sound: Optional(name))) }
        }
        events.sort { $0.t < $1.t }

        // 記下每則「本來該跳出來」和「整段念完」的時間：晚到的（例如專注模式擋著、解鎖才送）就知道是舊的
        let now = Date().timeIntervalSince1970
        for (n, ev) in events.enumerated() {
            let idx = times.lastIndex(where: { $0 <= ev.t + 0.05 }) ?? 0
            let content = UNMutableNotificationContent()
            content.title = "Vesper"
            content.body = lines[idx]
            if let s = ev.sound { content.sound = UNNotificationSound(named: UNNotificationSoundName(s)) }
            content.threadIdentifier = "isla-voice"
            content.userInfo = ["at": now + ev.t, "end": now + total]
            let trigger: UNNotificationTrigger? = ev.t > 0.05 ? UNTimeIntervalNotificationTrigger(timeInterval: ev.t, repeats: false) : nil
            try await center.add(UNNotificationRequest(identifier: "isla-\(stamp)-e\(n)", content: content, trigger: trigger))
        }
        print("[Isla] 字幕 \(lines.count) 句、聲音 \(parts.count) 段，共 \(String(format: "%.1f", total)) 秒；時間 \(times.map { String(format: "%.1f", $0) })")
        return total
    }

    /// 回到 App、或手機解鎖時：念完的字幕通知全部收掉，該跳卻還沒跳的舊通知也取消，
    /// 免得專注模式擋下來的字幕一解鎖就整串跳出來、再念一遍
    static func clearOld(_ why: String = "回到 App") {
        let center = UNUserNotificationCenter.current()
        let now = Date().timeIntervalSince1970
        center.getDeliveredNotifications { list in
            let old = list.filter {
                guard $0.request.content.threadIdentifier == "isla-voice" else { return false }
                let end = $0.request.content.userInfo["end"] as? Double ?? ($0.date.timeIntervalSince1970 + 60)
                return now > end + 2
            }
            if !old.isEmpty {
                print("[Notify] \(why)：收掉 \(old.count) 則念完的字幕通知")
                center.removeDeliveredNotifications(withIdentifiers: old.map { $0.request.identifier })
            }
        }
        center.getPendingNotificationRequests { list in
            let stale = list.filter {
                guard $0.content.threadIdentifier == "isla-voice", let at = $0.content.userInfo["at"] as? Double else { return false }
                return now > at + 5
            }
            if !stale.isEmpty {
                print("[Notify] \(why)：取消 \(stale.count) 則過時的字幕通知")
                center.removePendingNotificationRequests(withIdentifiers: stale.map { $0.identifier })
            }
        }
    }

    /// 這則字幕通知是不是晚到的（比本來該跳的時間晚超過 5 秒）
    static func isLate(_ n: UNNotification) -> Bool {
        let at = n.request.content.userInfo["at"] as? Double ?? n.date.timeIntervalSince1970
        return Date().timeIntervalSince1970 - at > 5
    }

    /// 每條字幕最少停幾秒（太短 iOS 會排隊，字幕越來越慢）
    static let minGap = 2.5

    /// 把文字平均切成 count 條（英文照詞、中文照字），每條字數差不多
    static func sentences(_ text: String, count: Int) -> [String] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let zh = BaseVoice.isChinese(t)
        let units: [String] = zh ? t.filter { !$0.isWhitespace }.map { String($0) }
                                 : t.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !units.isEmpty else { return [t] }
        let n = min(count, max(1, units.count / (zh ? 3 : 2)))   // 每條至少 2 個詞／3 個字
        var out: [String] = []
        for k in 0..<n {
            let lo = units.count * k / n, hi = units.count * (k + 1) / n
            out.append(units[lo..<hi].joined(separator: zh ? "" : " "))
        }
        return out
    }

    /// 通知從排程到真的跳出來會慢一點，所以字幕提早排（App 裡可以調）
    static var lead: Double { Settings.shared.subLead }

    /// 她真正開口的時間和講話長度（去掉頭尾的安靜）
    static func speechSpan(_ a: [Float], sr: Int) -> (Double, Double) {
        let win = sr / 50   // 20ms
        let nWin = a.count / win
        guard nWin > 2 else { return (0, Double(a.count) / Double(sr)) }
        let secPerWin = Double(win) / Double(sr)
        var rms = [Float](repeating: 0, count: nWin)
        for w in 0..<nWin {
            var e: Float = 0
            for j in (w * win)..<((w + 1) * win) { e += a[j] * a[j] }
            rms[w] = (e / Float(win)).squareRoot()
        }
        let thr = rms.sorted()[Int(Double(nWin - 1) * 0.8)] * 0.12
        let first = rms.firstIndex(where: { $0 > thr }) ?? 0
        let last = rms.lastIndex(where: { $0 > thr }) ?? (nWin - 1)
        return (Double(first) * secPerWin, max(0.5, Double(last - first) * secPerWin))
    }

    /// 每條字幕開始的秒數：照字數平均分配，節奏穩定
    static func lineTimes(_ lines: [String], start: Double, span: Double) -> [Double] {
        guard lines.count > 1 else { return [0] }
        let weights = lines.map { Double($0.count) }
        let totalW = weights.reduce(0, +)
        var times: [Double] = [0]
        var acc = 0.0
        for k in 0..<(lines.count - 1) {
            acc += weights[k]
            times.append(max(0.1, start + acc / totalW * span - lead))
        }
        return times
    }

    /// 超過 28 秒就在最安靜的地方切開
    static func split(_ a: [Float], sr: Int) -> [[Float]] {
        let maxLen = Int(maxSeconds * Double(sr))
        guard a.count > maxLen else { return [a] }
        var out: [[Float]] = []
        var start = 0
        let win = sr / 50   // 20ms
        while a.count - start > maxLen {
            let lo = start + maxLen - 3 * sr, hi = start + maxLen
            var best = hi, bestE = Float.greatestFiniteMagnitude
            var i = max(lo, start + win)
            while i + win <= hi {
                var e: Float = 0
                for j in i..<(i + win) { e += a[j] * a[j] }
                if e < bestE { bestE = e; best = i + win / 2 }
                i += win
            }
            out.append(Array(a[start..<best]))
            start = best
        }
        out.append(Array(a[start...]))
        return out
    }
}

/// 只傳一則文字通知（不出聲念），通知是從 Vesper App 發的，所以會顯示她的圖示、也吃 Vesper 專注模式的允許清單
struct MessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Vesper 傳訊息"
    static let description = IntentDescription("讓 Vesper 傳一則文字通知給你，不念出來。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    @Parameter(title: "響提示音", default: false)
    var withSound: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Vesper 傳訊息 \(\.$text)") {
            \.$withSound
        }
    }

    func perform() async throws -> some IntentResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let content = UNMutableNotificationContent()
        content.title = "Vesper"
        content.body = clean
        if withSound { content.sound = .default }
        content.threadIdentifier = "vesper-message"
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "msg-\(Int(Date().timeIntervalSince1970 * 1000))", content: content, trigger: nil))
        return .result()
    }
}

struct IslaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SpeakIntent(), phrases: ["用 \(.applicationName) 說話"],
                    shortTitle: "Vesper 說話", systemImageName: "waveform")
        AppShortcut(intent: NotifySpeakIntent(), phrases: ["用 \(.applicationName) 通知念"],
                    shortTitle: "Vesper 通知念", systemImageName: "bell.badge")
        AppShortcut(intent: MessageIntent(), phrases: ["用 \(.applicationName) 傳訊息"],
                    shortTitle: "Vesper 傳訊息", systemImageName: "message")
        AppShortcut(intent: WatchAskIntent(), phrases: ["用 \(.applicationName) 看著回答"],
                    shortTitle: "Vesper 看著回答", systemImageName: "eye")
        AppShortcut(intent: SpeakAndPlayIntent(), phrases: ["用 \(.applicationName) 念出來"],
                    shortTitle: "Vesper 念出來", systemImageName: "speaker.wave.2")
    }
}
