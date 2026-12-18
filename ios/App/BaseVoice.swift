// 底聲：先用 Aria（從你的網站取得）念出來，拿不到時改用 iPhone 內建英文語音
import AVFoundation

enum BaseVoice {
    /// 大部分是中文才用台灣中文的底聲（HsiaoChen）
    static func isChinese(_ text: String) -> Bool {
        var cjk = 0, latin = 0
        for u in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) { cjk += 1 }
            else if CharacterSet.letters.contains(u) && u.isASCII { latin += 1 }
        }
        return cjk > 0 && cjk * 3 >= latin   // 一個中文字大約等於三個英文字母
    }

    /// 回傳 16kHz 單聲道的底聲
    static func speak(_ text: String) async throws -> [Float] {
        let parts = split(text)
        if parts.count > 1, let a = try? await speakMixed(parts), !a.isEmpty { return a }
        return try await speakOne(text)
    }

    private static func speakOne(_ text: String) async throws -> [Float] {
        if let a = try? await aria(text), !a.isEmpty { return a }
        return try await system(text)
    }

    private static func isHan(_ u: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value)
    }

    /// 英文句子裡夾中文（例如叫他「守呈」）：切成一段一段，英文用 Aria、中文用 HsiaoChen 念，
    /// 不然 Aria 念不出中文字。只有英文字母、中文字會決定是哪一種，空白標點跟著前一段
    static func split(_ text: String) -> [(text: String, zh: Bool)] {
        var out: [(text: String, zh: Bool)] = []
        var cur = "", curZh: Bool? = nil
        for u in text.unicodeScalars {
            let kind: Bool? = isHan(u) ? true : (CharacterSet.letters.contains(u) && u.isASCII ? false : nil)
            if let k = kind, let c = curZh, k != c {
                out.append((text: cur, zh: c)); cur = ""
            }
            if let k = kind { curZh = k }
            cur.unicodeScalars.append(u)
        }
        if !cur.isEmpty { out.append((text: cur, zh: curZh ?? false)) }
        // 只有一種、或切太碎（大段中文裡夾很多英文歌名之類）：照舊整句一起念
        if out.count < 2 || out.count > 7 { return [(text: text, zh: isChinese(text))] }
        return out
    }

    /// 每段分開拿底聲（同時拿），去掉每段頭尾的靜音再接起來；中間有標點就停頓久一點
    private static func speakMixed(_ parts: [(text: String, zh: Bool)]) async throws -> [Float] {
        let audios = try await withThrowingTaskGroup(of: (Int, [Float]).self) { g in
            for (i, p) in parts.enumerated() {
                g.addTask { (i, try await speakOne(p.text.trimmingCharacters(in: .whitespacesAndNewlines))) }
            }
            var r = [[Float]](repeating: [], count: parts.count)
            for try await (i, a) in g { r[i] = a }
            return r
        }
        print("[Isla] 底聲：中英分段 \(parts.map { ($0.zh ? "中:" : "英:") + $0.text }.joined(separator: " | "))")
        var out: [Float] = []
        for (i, a) in audios.enumerated() {
            let t = trimSilence(a)
            if t.isEmpty { continue }
            if !out.isEmpty {
                // 只看接縫：上一段最後一個字、這一段第一個字是不是標點
                let prev = parts[i - 1].text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.last
                let next = parts[i].text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.first
                let marks = ",.!?;:，。！？；：、…".unicodeScalars
                let pause = [prev, next].contains { $0.map { marks.contains($0) } ?? false }
                out += [Float](repeating: 0, count: Int(16000 * (pause ? 0.22 : 0.05)))
            }
            out += t
        }
        return out
    }

    /// 去掉頭尾的靜音，各留 30 毫秒（16kHz）
    static func trimSilence(_ a: [Float], threshold: Float = 0.01) -> [Float] {
        guard let first = a.firstIndex(where: { abs($0) > threshold }),
              let last = a.lastIndex(where: { abs($0) > threshold }) else { return [] }
        let pad = 480
        return Array(a[max(0, first - pad)...min(a.count - 1, last + pad)])
    }

    /// 網站的 /api/aria 會回傳 Aria 念的 WAV（金鑰放在網站上，不放在手機裡）
    static func aria(_ text: String) async throws -> [Float] {
        let s = Settings.shared
        guard !s.siteURL.isEmpty, !s.password.isEmpty,
              var c = URLComponents(string: s.siteURL.trimmingCharacters(in: .whitespaces) + "/api/aria") else { return [] }
        c.queryItems = [URLQueryItem(name: "text", value: text), URLQueryItem(name: "rate", value: String(s.rate))]
        if isChinese(text) { c.queryItems?.append(URLQueryItem(name: "voice", value: "zh-TW-HsiaoChenNeural")) }
        guard let url = c.url else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(s.password, forHTTPHeaderField: "x-password")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200, data.count > 100 else {
            print("[Isla] Aria 拿不到：\((resp as? HTTPURLResponse)?.statusCode ?? 0) \(String(data: data.prefix(200), encoding: .utf8) ?? "")")
            return []
        }
        // Azure 回傳 WAV，Edge 回傳 MP3
        let ext = (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("mpeg") ? "mp3" : "wav"
        print("[Isla] 底聲：Aria（\(ext)）")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aria-\(UUID().uuidString).\(ext)")   // 分段同時拿，檔名要不一樣
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp)
        return try AudioIO.load16k(tmp)
    }

    /// iPhone 內建語音（離線也能用）
    @MainActor
    static func system(_ text: String) async throws -> [Float] {
        let utt = AVSpeechUtterance(string: text)
        // 優先用下載過的高品質女聲（Ava／Zoe 等 Premium），比較接近 Aria
        let zh = isChinese(text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(zh ? "zh-TW" : "en") }
        func pick(_ q: AVSpeechSynthesisVoiceQuality) -> AVSpeechSynthesisVoice? {
            let f = voices.filter { $0.quality == q && $0.gender == .female }
            return f.first { $0.name.hasPrefix("Ava") } ?? f.first { $0.name.hasPrefix("Zoe") }
                ?? f.first { $0.language == "en-US" } ?? f.first
        }
        utt.voice = pick(.premium) ?? pick(.enhanced) ?? voices.first { $0.gender == .female }
            ?? AVSpeechSynthesisVoice(language: zh ? "zh-TW" : "en-US")
        print("[Isla] 底聲：\(utt.voice?.name ?? "?")（\(utt.voice?.quality == .premium ? "Premium" : utt.voice?.quality == .enhanced ? "Enhanced" : "預設")）")
        utt.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        let job = SystemSpeech()
        return await withCheckedContinuation { cont in
            job.run(utt) { cont.resume(returning: $0) }
        }
    }
}

/// 收集內建語音念出來的聲音
final class SystemSpeech: @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()
    private var chunks: [Float] = []
    private var done = false

    func run(_ utt: AVSpeechUtterance, finish: @escaping ([Float]) -> Void) {
        synth.write(utt) { [self] buffer in
            guard !done else { return }
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                done = true
                finish(chunks)
                return
            }
            if let part = try? AudioIO.resample16k(pcm) { chunks += part }
        }
    }
}

/// App 設定（在 App 畫面裡填一次就好）
final class Settings: @unchecked Sendable {
    static let shared = Settings()
    private let d = UserDefaults.standard
    var siteURL: String {
        get { d.string(forKey: "siteURL") ?? "https://lilith-assistant.netlify.app" }
        set { d.set(newValue, forKey: "siteURL") }
    }
    var password: String {
        get { d.string(forKey: "password") ?? "" }
        set { d.set(newValue, forKey: "password") }
    }
    var volume: Float {
        get { d.object(forKey: "volume") as? Float ?? 0.8 }
        set { d.set(newValue, forKey: "volume") }
    }
    var indexRate: Float {
        get { d.object(forKey: "indexRate") as? Float ?? 0.75 }
        set { d.set(newValue, forKey: "indexRate") }
    }
    /// 音高（半音），正的比較尖
    var pitch: Double {
        get { d.object(forKey: "pitch") as? Double ?? 0 }
        set { d.set(newValue, forKey: "pitch") }
    }
    /// 背景（捷徑）換聲用神經引擎，不用 CPU。要先在 App 裡按「準備神經引擎」
    var useANE: Bool {
        get { d.bool(forKey: "useANE") }
        set { d.set(newValue, forKey: "useANE") }
    }
    /// 她講英文時，字幕下面加中文翻譯（App 字幕和捷徑回傳的文字都是）
    var subZh: Bool {
        get { d.object(forKey: "subZh") as? Bool ?? true }
        set { d.set(newValue, forKey: "subZh") }
    }
    var rate: Int {
        get { d.object(forKey: "rate") as? Int ?? -5 }
        set { d.set(newValue, forKey: "rate") }
    }
}
