// 底聲：先用 Aria（從你的網站取得）念出來，拿不到時改用 iPhone 內建英文語音
import AVFoundation

enum BaseVoice {
    /// 回傳 16kHz 單聲道的底聲
    static func speak(_ text: String) async throws -> [Float] {
        if let a = try? await aria(text), !a.isEmpty { return a }
        return try await system(text)
    }

    /// 網站的 /api/aria 會回傳 Aria 念的 WAV（金鑰放在網站上，不放在手機裡）
    static func aria(_ text: String) async throws -> [Float] {
        let s = Settings.shared
        guard !s.siteURL.isEmpty, !s.password.isEmpty,
              var c = URLComponents(string: s.siteURL.trimmingCharacters(in: .whitespaces) + "/api/aria") else { return [] }
        c.queryItems = [URLQueryItem(name: "text", value: text), URLQueryItem(name: "rate", value: String(s.rate))]
        guard let url = c.url else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(s.password, forHTTPHeaderField: "x-password")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, data.count > 100 else { return [] }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aria.wav")
        try data.write(to: tmp)
        return try AudioIO.load16k(tmp)
    }

    /// iPhone 內建語音（離線也能用）
    @MainActor
    static func system(_ text: String) async throws -> [Float] {
        let utt = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
        utt.voice = voices.first { $0.quality == .premium } ?? voices.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: "en-US")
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
    var rate: Int {
        get { d.object(forKey: "rate") as? Int ?? -5 }
        set { d.set(newValue, forKey: "rate") }
    }
}
