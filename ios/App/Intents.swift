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

    static func post(_ samples: [Float], sr: Int, text: String) async throws {
        let dir = try soundsDir()
        // 清掉舊的（留最近 10 分鐘的，免得還在播的被刪）
        let old = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in old {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(d) > 600 { try? FileManager.default.removeItem(at: f) }
        }
        let parts = split(samples, sr: sr)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        var offset = 0.0
        let center = UNUserNotificationCenter.current()
        for (i, part) in parts.enumerated() {
            let name = "isla-\(stamp)-\(i).wav"
            try AudioIO.writeWav(part, sr: sr, to: dir.appendingPathComponent(name))
            let content = UNMutableNotificationContent()
            content.title = "艾拉"
            content.body = i == 0 ? text : "…"
            content.sound = UNNotificationSound(named: UNNotificationSoundName(name))
            content.threadIdentifier = "isla-voice"
            let trigger: UNNotificationTrigger? = offset > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: offset, repeats: false) : nil
            try await center.add(UNNotificationRequest(identifier: name, content: content, trigger: trigger))
            offset += Double(part.count) / Double(sr)
        }
        print("[Isla] 通知音效：\(parts.count) 段，共 \(String(format: "%.1f", offset)) 秒")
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
