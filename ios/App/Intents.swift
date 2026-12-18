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
            print("[Isla] 直接播放失敗：\(error)，改用一則通知的音效")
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
    /// 捷徑邊收邊念時為 true：一段播完先不把聲音還給別的 App，等最後一段念完才還
    var holding = false
    /// 邊收邊念時聲音已經設好、要到手：後面幾段不再重設模式（重設會讓別的 App 的音樂一下壓低一下放開、她的音量跟著忽大忽小）
    var heldReady = false
    /// 最近被打斷的紀錄（開始/結束, 時間），速度紀錄用
    var interrupts: [(Bool, Date)] = []

    override init() {
        super.init()
        // 被別的聲音打斷（例如 Siri）後，聲音要重新要
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let t = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                IslaPlayer.shared.interrupts.append((t == .began, Date()))
                if IslaPlayer.shared.interrupts.count > 20 { IslaPlayer.shared.interrupts.removeFirst() }
                if t == .began { IslaPlayer.shared.heldReady = false }
            }
        }
    }

    func play(_ url: URL) throws {
        if !(holding && heldReady) { try activate() }
        player?.stop()
        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else {
            heldReady = false   // 下次重新要聲音
            throw VoiceError.badOutput("播放失敗［\(Self.describe())］")
        }
        player = p
    }

    /// 播不出來時記下當時的聲音狀態，下次看速度紀錄就知道卡在哪
    static func describe() -> String {
        let s = AVAudioSession.sharedInstance()
        let cat = s.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = s.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let app = UIApplication.shared.applicationState == .active ? "前景" : "背景"
        return "\(app)・\(cat)/\(mode)・選項\(s.categoryOptions.rawValue)・別的聲音\(s.isOtherAudioPlaying ? "有" : "無")・耳機待命\(Wake.shared.wanted ? "開" : "關")"
    }

    /// 錯誤碼（四個字母那種，例如 '!int' = 別人占著聲音不讓插）
    nonisolated static func code(_ error: Error) -> String {
        let code = (error as NSError).code
        let fourCC = String(bytes: withUnsafeBytes(of: UInt32(truncatingIfNeeded: code).bigEndian, Array.init), encoding: .ascii) ?? ""
        let readable = fourCC.count == 4 && fourCC.unicodeScalars.allSatisfy { (0x21...0x7e).contains($0.value) }
        return readable ? "'\(fourCC)'" : "\(code)"
    }

    /// 把聲音要過來（不播）。捷徑邊收邊念時先要，等第一句換好聲時就能馬上播
    func activate() throws {
        let session = AVAudioSession.sharedInstance()
        // 耳機待命開著時，模式是它的（錄音＋播放），這裡只要求開聲音，失敗也不改成別的模式（改了會弄壞待命的麥克風）
        if Wake.shared.wanted {
            try session.setActive(true)
            if holding { heldReady = true }
            return
        }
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
        if holding { heldReady = true }
    }

    /// 邊收邊念結束：最後一段播完（after 秒後）把聲音還給別的 App
    func release(after: Double) {
        Task { @MainActor in
            if after > 0 { try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000)) }
            self.holding = false
            self.heldReady = false
            if self.player?.isPlaying != true, !Wake.shared.wanted {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let done = ObjectIdentifier(player)
        Task { @MainActor in
            // 這個「播完了」可能晚到：下一段已經開始播了就不要動它（以前會把下一段停掉，話念到一半斷掉）
            guard let cur = self.player, ObjectIdentifier(cur) == done else { return }
            self.player = nil
            if !Wake.shared.wanted && !self.holding {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}

/// 「Vesper 通知念」：先直接播她的聲音；背景播不出來（例如別的 App 占著聲音）才改用「一則」通知的音效念。
/// 不再一句一則跳通知當字幕：字幕請在捷徑裡接「顯示結果」，用這個動作回傳的文字（就是 Siri 那個對話框）；
/// 設定開著、她講英文時，回傳的文字下面多一行中文翻譯。
/// 限制：改用通知念的時候，靜音模式沒聲音、音量跟著鈴聲音量。
struct NotifySpeakIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Vesper 通知念"
    static let description = IntentDescription("用 Vesper 的聲音念出文字（先直接播，播不出來才用通知音效），回傳這段文字給「顯示結果」當字幕。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    @Parameter(title: "等她講完", default: true)
    var waitUntilDone: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("讓 Vesper 念 \(\.$text)") {
            \.$waitUntilDone
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        let t0 = Date()
        // 中文翻譯跟換聲、念同時跑
        let zhTask = Task { await ScreenWatch.translate(clean) }
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        let tp = Date()
        let (secs, how) = try await VoiceOut.say(r, text: clean)
        SpeedLog.add("通知念", start: t0, "\(r.timing)・\(how) \(SpeedLog.secs(tp)) 秒")
        // 等她講完才往下走，免得捷徑馬上又開始聽寫、把她的話蓋掉
        if waitUntilDone {
            try? await Task.sleep(nanoseconds: UInt64((secs + 0.5) * 1_000_000_000))
        }
        let zh = await zhTask.value
        return .result(value: ScreenWatch.withZh(clean, zh))
    }
}

/// 捷徑念她的話：先直接播；播不出來才用一則通知的音效念
enum VoiceOut {
    /// 回傳她講多久（秒）和用什麼方式念的
    static func say(_ r: Isla.Result, text: String) async throws -> (Double, String) {
        do {
            try await IslaPlayer.shared.play(r.url)
            return (r.seconds, "直接播")
        } catch {
            print("[Isla] 直接播放失敗：\(error)，改用通知音效")
            let st = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard st == .authorized || st == .provisional else {
                throw VoiceError.badOutput("播不出聲音，isla 也還沒有通知權限：打開 isla App 一次，按「允許」")
            }
            let secs = try await NotifySound.post(r.samples, sr: r.sr, text: text)
            return (secs, "改用通知")
        }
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

    /// 她的聲音當通知音效：一則通知念一段，內容是她整段話（超過 28 秒才切成好幾則接著播）。
    /// 不再一句一則跳字幕，免得專注模式擋著、解鎖時整串跳出來。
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
        // 上一次念的收掉（她傳的訊息留著）
        let oldSubs = await center.deliveredNotifications().filter { $0.request.content.threadIdentifier == "isla-voice" }
        center.removeDeliveredNotifications(withIdentifiers: oldSubs.map { $0.request.identifier })

        let total = Double(samples.count) / Double(sr)
        let parts = split(samples, sr: sr)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        // 記下每則「本來該跳出來」和「整段念完」的時間：晚到的（例如專注模式擋著、解鎖才送）就知道是舊的
        let now = Date().timeIntervalSince1970
        var off = 0.0
        for (i, part) in parts.enumerated() {
            let name = "isla-\(stamp)-\(i).wav"
            try AudioIO.writeWav(part, sr: sr, to: dir.appendingPathComponent(name))
            let content = UNMutableNotificationContent()
            content.title = "Vesper"
            content.body = i == 0 ? text : "（接著念）"
            content.sound = UNNotificationSound(named: UNNotificationSoundName(name))
            content.threadIdentifier = "isla-voice"
            content.userInfo = ["at": now + off, "end": now + total]
            let trigger: UNNotificationTrigger? = off > 0.05 ? UNTimeIntervalNotificationTrigger(timeInterval: off, repeats: false) : nil
            try await center.add(UNNotificationRequest(identifier: "isla-\(stamp)-\(i)", content: content, trigger: trigger))
            off += Double(part.count) / Double(sr)
        }
        print("[Isla] 通知念 \(parts.count) 段，共 \(String(format: "%.1f", total)) 秒")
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
