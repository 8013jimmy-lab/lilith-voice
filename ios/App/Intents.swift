// 給「捷徑」用的動作：輸入文字，回傳Isla 念的聲音檔
import AppIntents
import AVFoundation
import UIKit
import UserNotifications
import UniformTypeIdentifiers

struct SpeakIntent: AppIntent {
    static let title: LocalizedStringResource = "Isla 說話"
    static let description = IntentDescription("在手機上用 Isla 的聲音念出文字，回傳聲音檔。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 Isla 的聲音念 \(\.$text)")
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
    static let title: LocalizedStringResource = "Isla 念出來"
    static let description = IntentDescription("用 Isla 的聲音念出文字並直接播放，不等播完就繼續下一個動作（可以同時顯示字幕）。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 Isla 的聲音念出來 \(\.$text)")
    }

    func perform() async throws -> some IntentResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        try await IslaPlayer.shared.play(r.url)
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
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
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
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// 用「通知音效」念出來：iOS 不准 App 從背景開始播音樂，但准它發通知，通知的音效就是她的聲音。
/// 發完通知馬上往下走，捷徑接著「顯示結果」，字幕跟聲音就會同時出現。
/// 限制：靜音模式時沒聲音、音量跟著鈴聲音量、每個通知最多 30 秒（超過會自動切成好幾段接著播）。
struct NotifySpeakIntent: AppIntent {
    static let title: LocalizedStringResource = "Isla 通知念"
    static let description = IntentDescription("用 Isla 的聲音念出文字（透過通知音效播放），不等播完就繼續下一個動作。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用通知音效讓 Isla 念 \(\.$text)")
    }

    func perform() async throws -> some IntentResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw VoiceError.badOutput("isla 還沒有通知權限：打開 isla App 一次，按「允許」")
        }
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        try await NotifySound.post(r.samples, sr: r.sr, text: clean)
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
    static func post(_ samples: [Float], sr: Int, text: String) async throws {
        let dir = try soundsDir()
        // 清掉舊的（留最近 10 分鐘的，免得還在播的被刪）
        let old = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in old {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(d) > 600 { try? FileManager.default.removeItem(at: f) }
        }
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()   // 上一輪的字幕收掉

        let total = Double(samples.count) / Double(sr)
        let lines = sentences(text)
        let times = lineTimes(samples, sr: sr, lines: lines)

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

        for (n, ev) in events.enumerated() {
            let idx = times.lastIndex(where: { $0 <= ev.t + 0.6 }) ?? 0
            let content = UNMutableNotificationContent()
            content.title = "艾拉"
            content.body = lines[idx]
            if let s = ev.sound { content.sound = UNNotificationSound(named: UNNotificationSoundName(s)) }
            content.threadIdentifier = "isla-voice"
            let trigger: UNNotificationTrigger? = ev.t > 0.05 ? UNTimeIntervalNotificationTrigger(timeInterval: ev.t, repeats: false) : nil
            try await center.add(UNNotificationRequest(identifier: "isla-\(stamp)-e\(n)", content: content, trigger: trigger))
        }
        print("[Isla] 字幕 \(lines.count) 句、聲音 \(parts.count) 段，共 \(String(format: "%.1f", total)) 秒；時間 \(times.map { String(format: "%.1f", $0) })")
    }

    /// 把回覆切成句子；太短的句子併到下一句，免得字幕閃太快
    static func sentences(_ text: String) -> [String] {
        var raw: [String] = []
        var cur = ""
        let ends: Set<Character> = [".", "!", "?", "。", "！", "？", "…", "\n"]
        for ch in text {
            cur.append(ch)
            if ends.contains(ch) {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { raw.append(t) }
                cur = ""
            }
        }
        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { raw.append(tail) }
        var out: [String] = []
        var pending = ""
        for r in raw {
            pending = pending.isEmpty ? r : pending + " " + r
            if pending.count >= 18 { out.append(pending); pending = "" }
        }
        if !pending.isEmpty {
            if let last = out.popLast() { out.append(last + " " + pending) } else { out.append(pending) }
        }
        return out.isEmpty ? [text] : out
    }

    /// 估每句開始的秒數：先照字數比例猜，再往附近最安靜的地方對齊（句子之間會停頓）
    static func lineTimes(_ a: [Float], sr: Int, lines: [String]) -> [Double] {
        guard lines.count > 1 else { return [0] }
        let win = sr / 50   // 20ms 一格
        let nWin = a.count / win
        var energy = [Float](repeating: 0, count: nWin)
        for w in 0..<nWin {
            var e: Float = 0
            for j in (w * win)..<((w + 1) * win) { e += a[j] * a[j] }
            energy[w] = e
        }
        // 平滑一下（120ms），找的是「一段安靜」不是單一格
        var smooth = energy
        for w in 0..<nWin {
            var s: Float = 0
            let lo = max(0, w - 3), hi = min(nWin - 1, w + 3)
            for k in lo...hi { s += energy[k] }
            smooth[w] = s
        }
        let totalChars = Double(lines.reduce(0) { $0 + $1.count })
        let secPerWin = Double(win) / Double(sr)
        var times: [Double] = [0]
        var chars = 0.0
        var prevW = 0
        for k in 0..<(lines.count - 1) {
            chars += Double(lines[k].count)
            let guess = Int(chars / totalChars * Double(nWin))
            let reach = Int(1.5 / secPerWin)
            let lo = max(prevW + Int(0.8 / secPerWin), guess - reach)
            let hi = min(nWin - 1, guess + reach)
            var best = min(max(guess, lo), nWin - 1)
            if lo <= hi {
                var bestE = Float.greatestFiniteMagnitude
                for w in lo...hi where smooth[w] < bestE { bestE = smooth[w]; best = w }
            }
            prevW = best
            times.append(Double(best) * secPerWin)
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

struct IslaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SpeakIntent(), phrases: ["用 \(.applicationName) 說話"],
                    shortTitle: "Isla 說話", systemImageName: "waveform")
        AppShortcut(intent: NotifySpeakIntent(), phrases: ["用 \(.applicationName) 通知念"],
                    shortTitle: "Isla 通知念", systemImageName: "bell.badge")
        AppShortcut(intent: SpeakAndPlayIntent(), phrases: ["用 \(.applicationName) 念出來"],
                    shortTitle: "Isla 念出來", systemImageName: "speaker.wave.2")
    }
}
