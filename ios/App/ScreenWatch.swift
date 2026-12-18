// Vesper 陪看：讀螢幕廣播擴充存的最近幾張畫面和影片聲音，他問的時候才送去給她看
// 需要：App Groups（和 Broadcast 擴充同一組）、Info.plist 的 NSSpeechRecognitionUsageDescription
import AppIntents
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
        if !ctx.isEmpty { body["ctx"] = ctx }   // 主捷徑原本放在網址 &ctx= 的東西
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
    @MainActor static func askStream(_ text: String, onEvent: @MainActor (StreamEvent) -> Void) async throws -> [String: Any] {
        let t0 = Date()
        let (req, frameCount, heardInfo) = try await makeRequest(text, ctx: "", stream: true)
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

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty && ScreenShared.recentFrames().isEmpty {
            throw VoiceError.badOutput("還沒開始螢幕廣播：控制中心長按錄影鍵，選 Vesper，按開始廣播")
        }
        // 等網站回話的這段時間，順便把換聲模型載好。
        // 不念的時候也載：捷徑下一步「Vesper 通知念」會用到，隔很久沒用時可以省掉載入的那 0.6 秒
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        Isla.shared.preloadSoon(background: !active)
        var json = try await ScreenWatch.ask(clean, ctx: ctx.trimmingCharacters(in: .whitespacesAndNewlines))
        let reply = json["text"] as? String ?? ""
        if autoSwipe, json["action"] as? String == "swipe", let cmd = json["command"] as? String, !cmd.isEmpty {
            // 滑不成也照樣回話；把錯誤放進 JSON 的 swipeError，捷徑想看再看
            do { try await ReelMouse.shared.send(ReelSwipeIntent.normalize(cmd)) }
            catch { json["swipeError"] = error.localizedDescription }
        }
        // 中文翻譯跟換聲、念同時跑
        let zhTask = Task { await ScreenWatch.translate(reply) }
        if speak, !reply.isEmpty {
            let ts = Date()
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            let r = try await Isla.shared.speak(reply, background: !active)
            let tp = Date()
            let (secs, how) = try await VoiceOut.say(r, text: reply)
            SpeedLog.add("看著回答・念", start: ts, "\(r.timing)・\(how) \(SpeedLog.secs(tp)) 秒")
            if waitUntilDone { try? await Task.sleep(nanoseconds: UInt64((secs + 0.5) * 1_000_000_000)) }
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
