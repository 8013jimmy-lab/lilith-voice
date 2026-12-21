// Vesper 陪看：讀螢幕廣播擴充存的最近幾張畫面和影片聲音，他問的時候才送去給她看
// 需要：App Groups（和 Broadcast 擴充同一組）、Info.plist 的 NSSpeechRecognitionUsageDescription
import AppIntents
import AVFoundation
import Combine
import ReplayKit
import Speech
import SwiftUI
import UIKit

enum ScreenWatch {
    /// 影片聲音轉文字用的語言；"off" = 不聽聲音
    static var listenLang: String {
        get { UserDefaults.standard.string(forKey: "watchListenLang") ?? "zh-TW" }
        set { UserDefaults.standard.set(newValue, forKey: "watchListenLang") }
    }

    static var isLive: Bool {
        guard let s = ScreenShared.status(), s.live else { return false }
        // 擴充被系統關掉時不一定來得及寫 live=false：最近 10 秒沒有新畫面就當作沒在廣播
        guard let last = ScreenShared.frames().last else { return Date().timeIntervalSince1970 - s.started < 10 }
        return Date().timeIntervalSince1970 - last.t < 10
    }

    /// 影片最近 15 秒的聲音 → 文字（裝置上辨識，最多等 6 秒；沒權限、沒聲音就回 nil）
    static func heardText() async -> String? {
        let lang = listenLang
        guard lang != "off", SFSpeechRecognizer.authorizationStatus() == .authorized,
              let raw = ScreenShared.recentAudio(), raw.count > 16000,   // 至少 0.5 秒
              let rec = SFSpeechRecognizer(locale: Locale(identifier: lang)), rec.isAvailable else { return nil }
        let samples: [Float] = raw.withUnsafeBytes { p in p.bindMemory(to: Int16.self).map { Float($0) / 32768 } }
        // 太小聲（靜音、只有背景音）就不辨識
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        guard rms > 0.005 else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-heard.wav")
        guard (try? AudioIO.writeWav(samples, sr: 16000, to: url)) != nil else { return nil }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.shouldReportPartialResults = false
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let box = OnceBox(cont)
            let task = rec.recognitionTask(with: req) { result, error in
                if let r = result, r.isFinal { box.finish(r.bestTranscription.formattedString) }
                else if error != nil { box.finish(nil) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { task.cancel(); box.finish(nil) }
        }
    }

    /// 她的話翻成繁體中文給字幕看（設定裡關掉、她講中文、沒網路或超過 6 秒都回空字串）
    static func translate(_ text: String) async -> String {
        let s = Settings.shared
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.subZh, !t.isEmpty, !BaseVoice.isChinese(t), !s.password.isEmpty,
              let url = URL(string: s.siteURL.trimmingCharacters(in: .whitespaces) + "/api/translate") else { return "" }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(s.password, forHTTPHeaderField: "x-password")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": t])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            print("[翻譯] 沒拿到翻譯")
            return ""
        }
        return (json["zh"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 捷徑「顯示結果」用：英文下面接一行中文
    nonisolated static func withZh(_ text: String, _ zh: String) -> String {
        zh.isEmpty ? text : text + "\n" + zh
    }

    /// 準備問 Vesper 的請求：他的話、最近的畫面、影片聲音
    private static func makeRequest(_ text: String, ctx: String, stream: Bool) async throws -> (req: URLRequest, frames: Int, info: String) {
        let s = Settings.shared
        guard !s.password.isEmpty, let url = URL(string: s.siteURL.trimmingCharacters(in: .whitespaces) + "/api/chat") else {
            throw VoiceError.badOutput("Vesper App 裡還沒填網站密碼")
        }
        let frames = ScreenShared.recentFrames()
        var body: [String: Any] = ["text": text]
        // 沒給 ctx 就自己讀手機的行程，問她「今天／明天有什麼」才答得出來
        var useCtx = ctx
        if useCtx.isEmpty { useCtx = await MorningBrief.phoneCtx() }
        if !useCtx.isEmpty { body["ctx"] = useCtx }   // 主捷徑原本放在網址 &ctx= 的東西
        if stream { body["stream"] = true }
        var heardInfo = "沒開直播"
        if !frames.isEmpty {
            body["frames"] = frames.map { ["data": $0.0.base64EncodedString(), "ago": Int($0.1.rounded())] }
            let th = Date()
            if listenLang == "off" { heardInfo = "畫面 \(frames.count) 張・影片聲音不聽" }
            else {
                let heard = await heardText()
                if let heard, !heard.isEmpty { body["heard"] = heard }
                heardInfo = "畫面 \(frames.count) 張・聽影片 \(SpeedLog.secs(th)) 秒"
            }
        }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(s.password, forHTTPHeaderField: "x-password")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return (req, frames.count, heardInfo)
    }

    /// 帶著最近的畫面問 Vesper；回傳 /api/chat 的整份 JSON
    static func ask(_ text: String, ctx: String = "") async throws -> [String: Any] {
        let t0 = Date()
        let (req, frameCount, heardInfo) = try await makeRequest(text, ctx: ctx, stream: false)
        let tr = Date()
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw VoiceError.badOutput("Vesper 網站回錯誤：\(json["error"] as? String ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")")
        }
        var out = json
        out["watched"] = frameCount   // 這次附了幾張畫面（0 = 沒在廣播）
        SpeedLog.add("看著回答", start: t0, "\(heardInfo)・網站回覆 \(SpeedLog.secs(tr)) 秒")
        return out
    }

    enum StreamEvent {
        case say(String)         // 她寫好的一句，可以先念
        case searching(String)   // 她開始上網查：先講這句（固定幾句，換好的聲音會存起來）
    }

    /// 邊收邊念版：網站寫好一句就先交給 onEvent，最後回傳整份 JSON。
    /// JSON 裡的 rest 是還沒送過、要接著念的部分（舊版網站沒有 rest，就是整段一次回）
    @MainActor static func askStream(_ text: String, ctx: String = "", onEvent: @MainActor (StreamEvent) -> Void) async throws -> [String: Any] {
        let t0 = Date()
        let (req, frameCount, heardInfo) = try await makeRequest(text, ctx: ctx, stream: true)
        let tr = Date()
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        var done: [String: Any]?
        var first: Date?
        var searched = false
        for try await line in bytes.lines {
            guard let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            if let e = obj["error"] as? String { throw VoiceError.badOutput("Vesper 網站回錯誤：\(e)") }
            guard code == 200 else { break }
            if let s = obj["say"] as? String, !s.isEmpty {
                if obj["searching"] as? Bool == true { searched = true; onEvent(.searching(s)) }
                else { if first == nil { first = Date() }; onEvent(.say(s)) }
                continue
            }
            if let d = obj["done"] as? [String: Any] { done = d; break }
            if obj["text"] != nil { done = obj; break }   // 舊版網站：整份 JSON 一次回
        }
        guard var out = done else {
            throw VoiceError.badOutput(code == 200 ? "Vesper 網站沒有回完" : "Vesper 網站回錯誤：HTTP \(code)")
        }
        out["watched"] = frameCount
        let firstInfo = first.map { "・第一句 \(SpeedLog.secs(tr, $0)) 秒" } ?? ""
        SpeedLog.add("看著回答", start: t0, "\(heardInfo)・網站回覆 \(SpeedLog.secs(tr)) 秒\(firstInfo)\(searched ? "・有上網查" : "")")
        return out
    }
}

/// continuation 只能 resume 一次
private final class OnceBox: @unchecked Sendable {
    private var cont: CheckedContinuation<String?, Never>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<String?, Never>) { cont = c }
    func finish(_ v: String?) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}

/// 捷徑動作：把他說的話連同螢幕畫面送給 Vesper，她看完回話（先直接播她的聲音，播不出來才用一則通知念）。
/// 回傳她的話（設定開著、她講英文時，下面多一行中文翻譯），捷徑接「顯示結果」就是字幕對話框。
struct WatchAskIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Vesper 看著回答"
    static let description = IntentDescription("把你說的話和螢幕廣播最近的畫面一起給 Vesper，她看完回你。沒有在廣播時就跟平常一樣聊天。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字", default: "")
    var text: String

    @Parameter(title: "情境（ctx）", default: "")
    var ctx: String

    @Parameter(title: "念出來", default: true)
    var speak: Bool

    @Parameter(title: "等她講完", default: true)
    var waitUntilDone: Bool

    @Parameter(title: "回傳完整 JSON", default: false)
    var fullJSON: Bool

    /// 主捷徑用：她回 swipe 時直接叫 OPPO 滑，捷徑不用另外分支
    @Parameter(title: "叫 OPPO 滑", default: false)
    var autoSwipe: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("讓 Vesper 看著畫面回答 \(\.$text)") {
            \.$ctx
            \.$speak
            \.$waitUntilDone
            \.$fullJSON
            \.$autoSwipe
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 沒說話也沒在廣播：第一次安靜結束，不跳錯誤通知。
        // 但 10 秒內又是空的，就報錯讓捷徑停下來：捷徑裡如果是「聽寫 → 看著回答」一直重複，
        // 聽寫馬上結束（沒聽到字）時會一秒一次無限循環
        if clean.isEmpty && ScreenShared.recentFrames().isEmpty {
            let now = Date().timeIntervalSince1970
            let last = UserDefaults.standard.double(forKey: "watchEmptyAt")
            UserDefaults.standard.set(now, forKey: "watchEmptyAt")
            if now - last < 10 {
                UserDefaults.standard.set(0, forKey: "watchEmptyAt")
                throw PlainError("沒聽到你說話，先停下來")
            }
            return .result(value: "")
        }
        // 等網站回話的這段時間，順便把換聲模型載好。
        // 不念的時候也載：捷徑下一步「Vesper 通知念」會用到，隔很久沒用時可以省掉載入的那 0.6 秒
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        Isla.shared.preloadSoon(background: !active)
        let cleanCtx = ctx.trimmingCharacters(in: .whitespacesAndNewlines)
        var json: [String: Any]
        let reply: String
        // 念出來的話就邊收邊念：網站寫好一句就換聲、先播，播的時候換下一句（跟 App 裡叫她一樣）
        var sp: ShortcutSpeaker?
        if speak { sp = ShortcutSpeaker(background: !active) }
        if let sp {
            do {
                json = try await ScreenWatch.askStream(clean, ctx: cleanCtx) { ev in
                    switch ev {
                    case .say(let s): sp.q.add(s)
                    case .searching(let s): if sp.q.isIdle { sp.q.add(s, cacheable: true) }
                    }
                }
            } catch {
                await sp.stop()
                throw error
            }
        } else {
            json = try await ScreenWatch.ask(clean, ctx: cleanCtx)
        }
        reply = json["text"] as? String ?? ""
        // 中文翻譯跟念同時跑
        let zhTask = Task { await ScreenWatch.translate(reply) }
        if autoSwipe, json["action"] as? String == "swipe", let cmd = json["command"] as? String, !cmd.isEmpty {
            // 滑不成也照樣回話；把錯誤放進 JSON 的 swipeError，捷徑想看再看
            do { try await ReelMouse.shared.send(ReelSwipeIntent.normalize(cmd)) }
            catch { json["swipeError"] = error.localizedDescription }
        }
        if let sp {
            sp.gotFull(reply)
            await sp.finish(rest: (json["rest"] as? String) ?? reply, waitUntilDone: waitUntilDone)
        }
        let zh = await zhTask.value
        if !zh.isEmpty { json["zh"] = zh }
        if fullJSON {
            // 給捷徑分支用：action（例如 swipe）、command、links…都在裡面
            let data = try JSONSerialization.data(withJSONObject: json)
            return .result(value: String(data: data, encoding: .utf8) ?? "{}")
        }
        return .result(value: ScreenWatch.withZh(reply, zh))
    }
}

/// 捷徑看到的錯誤訊息照原文顯示（VoiceError 會在前面加「模型輸出不對：」）
struct PlainError: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

/// 捷徑 B 邊收邊念：一段換好聲就直接播，播的時候換下一段。
/// 直接播不出來（背景搶不到聲音）時，剩下的話最後合成「一則」通知念，不會一句一則跳通知。
@MainActor
final class ShortcutSpeaker {
    let q = SpeechQueue()
    private let background: Bool
    private var runner: Task<Void, Never>?
    private var leftover = ""          // 直接播失敗後還沒念的話
    private var leftURLs: [URL] = []   // 那些話已經換好聲的檔（備案直接用，不用再換一次聲）
    private var leftMissing = false    // 有一句換聲失敗：備案只好整段重換
    private var failed = false
    private var playingUntil = Date()  // 目前這段大概播到什麼時候
    private let t0 = Date()
    private var firstAt: Date?
    private var sessionAt: Date?        // 聲音要到手的時間
    private var playErr = ""            // 直接播第一次失敗的錯誤碼
    private var retries = 0             // 直接播重試了幾次
    private var files: [String] = []    // 每句聲音檔：幾個字、幾秒、最大聲（速度紀錄用，查沒聲音）
    private var firstTiming: String?   // 第一段換聲各花多久
    private var pieceNo = 0
    private var checks: [String] = []   // 每句開播半秒後的檢查（速度紀錄用）
    var fullText = ""                   // 整段回覆，直接播時拿來跳一則字幕通知
    private var subtitled = false

    /// 整段回覆收到了：已經開口的話現在就跳字幕
    func gotFull(_ t: String) {
        fullText = t
        guard firstAt != nil, !subtitled, !t.isEmpty else { return }
        subtitled = true
        let estimate = Double(t.count) * 0.25 + 2
        Task { await NotifySound.subtitle(t, seconds: estimate) }
    }
    private var runDone = false         // 全部換完、最後一段開始播了
    private var returnedEarly = false   // 話太長，捷徑先回、她在背景接著念

    init(background: Bool) {
        self.background = background
        IslaPlayer.shared.holding = true   // 段跟段之間不要把聲音還給別的 App
        // 等網站、換聲的同時先把聲音要過來：Siri 剛聽完你說話，聲音常常還沒放開，要不到就每 0.3 秒再要一次
        // 要到聲音後馬上開始播無聲；iOS 有時要好幾秒才准開始播（紀錄裡 5～8 秒），播不起來就一直再試，最多 12 秒
        Task {
            for _ in 0..<40 {
                if self.firstAt != nil || self.runDone { return }
                if (try? IslaPlayer.shared.activate()) != nil {
                    if self.sessionAt == nil { self.sessionAt = Date() }
                    self.startKeepAlive()
                    if self.keepAlive != nil { self.silenceAt = Date(); return }
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        runner = Task { await self.run() }
    }

    // MARK: 先放無聲，保住播放權
    // 隔一陣子沒用她時，模型要重新載入，第一句要等比較久才好。App 在背景、一直沒在播東西，
    // iOS 就不准她「開始」播（直接播失敗、沒聲音）。捷徑剛開始時是准的，所以一要到聲音就先播無聲，
    // 等第一句好了直接接上，對 iOS 來說是「一直在播」。
    private var keepAlive: AVAudioPlayer?
    private var silenceAt: Date?       // 無聲開始播的時間（速度紀錄用）

    private func startKeepAlive() {
        guard keepAlive == nil, firstAt == nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vb-silence.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? AudioIO.writeWav([Float](repeating: 0, count: 16000), sr: 16000, to: url)
        }
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.numberOfLoops = -1
        if p.play() { keepAlive = p }
    }

    private func stopKeepAlive() {
        keepAlive?.stop()
        keepAlive = nil
    }

    private func nextItem() async -> (String, Bool)? {
        await q.next()
    }

    /// 聲音檔有幾秒、最大聲是滿格的幾 %（0% 就是檔案本身沒聲音）
    private static func fileInfo(_ url: URL) -> (Double, Int) {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: buf)) != nil, let ch = buf.floatChannelData else { return (0, 0) }
        var peak: Float = 0
        for c in 0..<Int(buf.format.channelCount) {
            for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(ch[c][i])) }
        }
        return (Double(f.length) / f.processingFormat.sampleRate, Int((peak * 100).rounded()))
    }

    /// 直接播；要不到聲音就每 0.3 秒再試。
    /// 第一句最多等到開始後 7 秒：用 Siri 叫她時，Siri 會先把 App 的聲音（包括耳機待命）打斷，
    /// 要等 Siri 放開，背景才准開始播；有時候 Siri 很晚才放。之後的句子最多等約 3 秒
    private func playRetrying(_ url: URL) async throws {
        // 第一句：最多等到開始後 12 秒（現在播不出來只跳字幕、不改用通知念，所以多等幾秒值得）
        let until = firstAt == nil ? max(Date().addingTimeInterval(5), t0.addingTimeInterval(12)) : Date().addingTimeInterval(3.3)
        var attempt = 0
        while true {
            do { try IslaPlayer.shared.play(url); return }
            catch {
                if attempt == 0 && playErr.isEmpty {
                    playErr = error is VoiceError
                        ? error.localizedDescription.replacingOccurrences(of: "模型輸出不對：", with: "")
                        : IslaPlayer.code(error)
                }
                attempt += 1
                retries += 1
                if Date() >= until { throw error }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func run() async {
        while let item = await nextItem() {
            let text = item.0
            let filler = item.1
            if Task.isCancelled { break }
            if failed && filler { continue }
            guard let voiced = try? await Self.voice(text, cacheable: filler, background: background) else {
                if failed { leftover = SpeechQueue.join(leftover, text); leftMissing = true }
                continue
            }
            let url = voiced.0, timing = voiced.1
            // 直接播已經失敗：後面的句子照樣換聲（跟收網站同時進行），存起來給備案用
            if failed { leftover = SpeechQueue.join(leftover, text); leftURLs.append(url); continue }
            if firstTiming == nil, !filler { firstTiming = timing.components(separatedBy: "（").first }
            // 查完的話已經到了，「我查一下」就不念
            if filler && q.saidAny { continue }
            let wait = playingUntil.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            do {
                try await playRetrying(url)
                stopKeepAlive()
                if firstAt == nil { firstAt = Date() }
                pieceNo += 1
                let no = pieceNo, route = IslaPlayer.routeInfo()
                // 開播半秒後看她是不是還在播（紀錄寫「直接播」但沒聽到聲音時，看得出是哪一步）
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    let on = IslaPlayer.shared.isPlaying
                    if no == 1 || !on { self.checks.append("第\(no)句\(on ? "在播" : "半秒後沒在播")・\(route)") }
                }
                if !subtitled, !fullText.isEmpty {
                    // 直接播出聲了：跳一則沒聲音的字幕（整段回覆收到之後才知道全文）
                    subtitled = true
                    let estimate = Double(fullText.count) * 0.25 + 2
                    Task { await NotifySound.subtitle(self.fullText, seconds: estimate) }
                }
                q.markSaid(text, filler: filler)
                let (secs, peak) = Self.fileInfo(url)
                files.append("\(text.count)字\(String(format: "%.1f", secs))秒峰\(peak)%")
                playingUntil = Date().addingTimeInterval(secs + 0.15)
            } catch {
                print("[捷徑邊念] 直接播放失敗：\(error)，剩下的最後一起念")
                failed = true
                if !filler { leftover = text; leftURLs = [url] }
            }
        }
        await wrapUp()
    }

    /// 網站回完：把剩下的交給排隊，等她全部念完（waitUntilDone）才回到捷徑，
    /// 免得捷徑下一步「聽寫」在她講到一半時開始、把她的話切掉。
    /// 只在超過 90 秒時才先回（保險，免得捷徑卡住）
    func finish(rest: String, waitUntilDone: Bool) async {
        q.add(rest)
        q.finish()
        let deadline = t0.addingTimeInterval(90)
        while Date() < deadline {
            if runDone && (!waitUntilDone || playingUntil.addingTimeInterval(0.3) <= Date()) { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        returnedEarly = true
        print("[捷徑邊念] 超過 90 秒，捷徑先回，她接著念")
    }

    /// 備案的聲音：已經換好聲的句子直接接起來（中間停 0.15 秒），不用整段再換一次；接不起來才重換
    private func backupAudio() async -> Isla.Result? {
        var all: [Float] = []
        var sr = 0
        var ok = !leftURLs.isEmpty && !leftMissing
        for u in leftURLs where ok {
            guard let f = try? AVAudioFile(forReading: u),
                  let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
                  (try? f.read(into: buf)) != nil, let ch = buf.floatChannelData else { ok = false; break }
            let r = Int(f.processingFormat.sampleRate)
            if sr == 0 { sr = r } else if sr != r { ok = false; break }
            if !all.isEmpty { all += [Float](repeating: 0, count: sr * 15 / 100) }
            all += Array(UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
        }
        if ok, sr > 0, !all.isEmpty {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("vb-\(UUID().uuidString).wav")
            if (try? AudioIO.writeWav(all, sr: sr, to: url)) != nil {
                return Isla.Result(url: url, seconds: Double(all.count) / Double(sr), timing: "", samples: all, sr: sr)
            }
        }
        return try? await Isla.shared.speak(leftover, background: background)
    }

    /// 全部換完、開始播了：剩下沒念出來的補念、記速度、最後一段播完把聲音還回去
    private func wrapUp() async {
        if failed, !leftover.isEmpty, let r = await backupAudio() {
            if firstAt != nil {
                // 已經直接念過幾句：剩下的也直接播（再試一次），不改用通知，免得音量突然變成鈴聲音量
                let wait = playingUntil.timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                if (try? await playRetrying(r.url)) != nil {
                    playingUntil = Date().addingTimeInterval(r.seconds + 0.3)
                }
            } else if (try? await playRetrying(r.url)) != nil {
                // 一句都還沒念出來：整段再直接播一次
                playingUntil = Date().addingTimeInterval(r.seconds + 0.3)
                await NotifySound.subtitle(fullText.isEmpty ? leftover : fullText, seconds: r.seconds + 2)
                subtitled = true
            } else {
                // 還是播不出來：只跳一則沒聲音的字幕，不改用通知的聲音念。
                // 通知聲音跟著鈴聲音量，跟直接播（媒體音量）大小不一樣，會忽大忽小
                await NotifySound.subtitle(fullText.isEmpty ? leftover : fullText, seconds: 10)
                subtitled = true
            }
        }
        if !subtitled, firstAt != nil, !fullText.isEmpty {
            subtitled = true
            await NotifySound.subtitle(fullText, seconds: max(1, playingUntil.timeIntervalSinceNow) + 2)
        }
        let first = firstAt.map { "・開口 \(SpeedLog.secs(t0, $0)) 秒" } ?? ""
        let sess = (sessionAt.map { "・聲音到手 \(SpeedLog.secs(t0, $0)) 秒" } ?? "・聲音一直要不到")
            + (silenceAt.map { "・無聲開播 \(SpeedLog.secs(t0, $0)) 秒" } ?? "")
        let err = playErr.isEmpty ? "" : "・播放錯誤 \(playErr) 重試 \(retries) 次"
        if firstAt != nil { try? await Task.sleep(nanoseconds: 600_000_000) }   // 等最後一句的檢查
        let chk = (checks.isEmpty ? "" : "・" + checks.joined(separator: "・"))
            + (files.isEmpty ? "" : "・聲音檔 " + files.joined(separator: "／"))
        let tm = firstTiming.map { "・第一段 \($0)" } ?? ""
        let early = returnedEarly ? "・話長，捷徑先回" : ""
        let ints = IslaPlayer.shared.interrupts.filter { $0.1 >= t0 }
            .map { "\($0.0 ? "打斷" : "放開")\(SpeedLog.secs(t0, $0.1))" }.joined(separator: " ")
        let intInfo = ints.isEmpty ? "" : "・聲音被\(ints) 秒"
        SpeedLog.add("看著回答・邊收邊念", start: t0, "\(failed ? (firstAt == nil ? "直接播失敗，再試一次" : "中途播不出來，剩下的再直接播") : "直接播")\(first)\(sess)\(err)\(tm)\(intInfo)\(chk)\(early)")
        stopKeepAlive()
        runDone = true
        IslaPlayer.shared.release(after: max(0, playingUntil.timeIntervalSinceNow))
    }

    /// 出錯：還沒念的都不念了
    func stop() async {
        stopKeepAlive()
        q.dropWaiting()
        q.finish()
        runner?.cancel()
        await runner?.value
        IslaPlayer.shared.release(after: max(0, playingUntil.timeIntervalSinceNow))
    }

    /// 換聲。「我查一下」這種固定的話存起來（和 App 裡同一份快取）；其他的複製成自己的檔，免得被下一段清掉
    private static func voice(_ text: String, cacheable: Bool, background: Bool) async throws -> (URL, String) {
        let s = Settings.shared
        let key = "v4|\(text)|\(s.pitch)|\(s.indexRate)|\(s.volume)|\(s.rate)"   // 跟 Talk.voice 一樣
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("greet-" + String(h, radix: 36) + ".wav")
        if cacheable, FileManager.default.fileExists(atPath: cache.path) { return (cache, "快取") }
        let r = try await Isla.shared.speak(text, background: background)
        let fm = FileManager.default
        if cacheable { try? fm.removeItem(at: cache); try? fm.copyItem(at: r.url, to: cache); return (cache, r.timing) }
        let mine = fm.temporaryDirectory.appendingPathComponent("vb-\(UUID().uuidString).wav")
        try fm.copyItem(at: r.url, to: mine)
        // 舊的段落 10 分鐘後清掉
        let old = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in old where f.lastPathComponent.hasPrefix("vb-") {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(d) > 600 { try? fm.removeItem(at: f) }
        }
        return (mine, r.timing)
    }
}

/// App 畫面上的「陪看」區塊
struct ScreenWatchSection: View {
    @State private var live = ScreenWatch.isLive
    @State private var lastAgo: Double?
    @State private var preview: UIImage?
    @State private var lang = ScreenWatch.listenLang
    @State private var speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized
    @State private var groupOK = ScreenShared.dir != nil
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            HStack {
                BroadcastButton().frame(width: 44, height: 44)
                VStack(alignment: .leading) {
                    Text(live ? "廣播中，她看得到" : "沒有在廣播")
                    if let a = lastAgo { Text("最新畫面：\(Int(a)) 秒前").font(.footnote).foregroundStyle(.secondary) }
                }
            }
            if let img = preview {
                Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 220)
            }
            Picker("影片聲音", selection: $lang) {
                Text("中文").tag("zh-TW")
                Text("英文").tag("en-US")
                Text("不聽").tag("off")
            }
            .onChange(of: lang) { _, v in ScreenWatch.listenLang = v }
            if !speechOK && lang != "off" {
                Button("允許語音辨識（聽影片在說什麼）") {
                    SFSpeechRecognizer.requestAuthorization { st in
                        DispatchQueue.main.async { speechOK = st == .authorized }
                    }
                }
            }
            if !groupOK {
                Text("App Group 沒設定好：Xcode 兩個 Target 都要加同一個 App Group（\(ScreenShared.groupID)）")
                    .font(.footnote).foregroundStyle(.red)
            }
        } header: { Text("陪看（螢幕廣播）") } footer: {
            Text("按左邊的圓鈕或控制中心長按錄影鍵，選 Vesper 開始廣播。畫面只存在手機上，你用「Vesper 看著回答」問她時才送最近幾張給她。Netflix 這類有保護的影片錄下來是黑的。")
        }
        .onReceive(timer) { _ in refresh() }
        .onAppear { refresh() }
    }

    private func refresh() {
        live = ScreenWatch.isLive
        let f = ScreenShared.recentFrames(maxAge: 3600)
        lastAgo = f.last?.1
        preview = f.last.flatMap { UIImage(data: $0.0) }
    }
}

/// 系統的「開始廣播」按鈕，預先選好 Vesper 的擴充
struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".Broadcast"
        v.showsMicrophoneButton = false
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
