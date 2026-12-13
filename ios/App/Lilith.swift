// 把文字變成莉莉絲的聲音檔：底聲 → 換聲 → 整理 → WAV
import Foundation

actor Lilith {
    static let shared = Lilith()
    private var engine: VoiceEngine?

    private func loadEngine() throws -> VoiceEngine {
        if let e = engine { return e }
        guard let dir = Bundle.main.url(forResource: "Models", withExtension: nil) else {
            throw VoiceError.missing("Models 資料夾")
        }
        let e = try VoiceEngine(modelDir: dir)
        engine = e
        return e
    }

    /// 先把模型載入記憶體，第一句就不會等太久
    func warmUp() throws { _ = try loadEngine() }

    struct Result {
        let url: URL
        let seconds: Double
        let timing: String
    }

    func speak(_ text: String) async throws -> Result {
        let t0 = Date()
        let e = try loadEngine()
        let t1 = Date()
        let base = try await BaseVoice.speak(text)
        let t2 = Date()
        let s = Settings.shared
        let wav = try e.convert(base, indexRate: s.indexRate)
        let t3 = Date()
        let out = AudioIO.tidy(wav, sr: e.config.sr, volume: s.volume)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lilith-\(Int(t0.timeIntervalSince1970)).wav")
        try AudioIO.writeWav(out, sr: e.config.sr, to: url)
        cleanOld(except: url)
        let f = { (a: Date, b: Date) in String(format: "%.1f", b.timeIntervalSince(a)) }
        return Result(url: url, seconds: Double(out.count) / Double(e.config.sr),
                      timing: "載入 \(f(t0, t1))s・底聲 \(f(t1, t2))s・換聲 \(f(t2, t3))s")
    }

    private func cleanOld(except keep: URL) {
        let tmp = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("lilith-") && f != keep {
            try? FileManager.default.removeItem(at: f)
        }
    }
}
