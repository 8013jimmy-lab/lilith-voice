// 把文字變成Isla 的聲音檔：底聲 → 換聲 → 整理 → WAV
import Foundation
import UIKit

actor Isla {
    static let shared = Isla()
    private var engine: VoiceEngine?

    private func loadEngine() throws -> VoiceEngine {
        if let e = engine { return e }
        // Models 是藍色資料夾參照時會在這裡；如果 Xcode 把檔案攤平放進 App，就直接在 App 根目錄找
        guard let dir = Bundle.main.url(forResource: "Models", withExtension: nil) ?? Bundle.main.resourceURL else {
            throw VoiceError.missing("Models 資料夾")
        }
        let e = try VoiceEngine(modelDir: dir)
        engine = e
        return e
    }

    /// 先把模型載入記憶體，第一句就不會等太久
    func warmUp() async throws { try await preload(background: false) }

    /// 真的在背景嗎：呼叫的人說在背景，或 App 現在不在前景（例如鎖定時用耳機叫她）。
    /// 在前景才用 GPU，背景 iOS 不讓用 GPU
    private static func inBackground(_ caller: Bool) async -> Bool {
        if caller { return true }
        return await MainActor.run { UIApplication.shared.applicationState != .active }
    }

    /// 把上次用的長度的模型先載好。捷徑一開始就叫，跟等網站、等底聲同時進行
    func preload(background: Bool) async throws {
        let bg = await Self.inBackground(background)
        let e = try loadEngine()
        e.background = bg
        let t = Date()
        try e.preload()
        lastUse = Date()
        armIdle()
        print("[Isla] 先載入模型 \(String(format: "%.1f", Date().timeIntervalSince(t))) 秒（\(bg ? "背景 CPU" : "前景 GPU")）")
    }

    /// 捷徑一開始呼叫：在旁邊先載模型，不擋住後面的事
    nonisolated func preloadSoon(background: Bool, priority: TaskPriority = .userInitiated) {
        Task.detached(priority: priority) { try? await Isla.shared.preload(background: background) }
    }

    struct Result {
        let url: URL
        let seconds: Double
        let timing: String
        let samples: [Float]
        let sr: Int
    }

    /// 底聲（網路或系統語音）跟載入模型同時進行，誰慢就等誰
    nonisolated func speak(_ text: String, background: Bool = false) async throws -> Result {
        let t0 = Date()
        async let baseTask = BaseVoice.speak(text)
        try await preload(background: background)
        let t1 = Date()
        let raw = try await baseTask
        let base = AudioIO.shortenPauses(raw, sr: 16000)   // 逗號等停頓先縮短（底聲是 16kHz）
        let t2 = Date()
        let bg = await Self.inBackground(background)
        return try await finish(base, background: bg, t0: t0, t1: t1, t2: t2)
    }

    // MARK: 閒著就放掉模型
    // 耳機待命時 App 一直開著，換聲模型（好幾百 MB）一直留在記憶體，手機記憶體吃緊時容易被系統關掉。
    // 在背景、90 秒沒用就全部放掉；下次叫她時再載（第一句會慢一點）
    private var lastUse = Date()
    private var idleTask: Task<Void, Never>?

    /// 開始計時：90 秒後如果在背景、這段時間都沒用，就把模型放掉
    nonisolated func scheduleIdleUnload() {
        Task { await self.armIdle() }
    }

    private func armIdle() {
        idleTask?.cancel()
        idleTask = Task {
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            guard !Task.isCancelled else { return }
            await self.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        guard Date().timeIntervalSince(lastUse) >= 85, engine != nil else { return }
        let bg = await MainActor.run { UIApplication.shared.applicationState != .active }
        let talking = await MainActor.run { Talk.shared.active }
        guard bg, !talking else { return }
        engine?.unloadAll()
        print("[Isla] 在背景閒著 90 秒，換聲模型先放掉")
    }

    private func finish(_ base: [Float], background: Bool, t0: Date, t1: Date, t2: Date) throws -> Result {
        let e = try loadEngine()
        e.background = background
        lastUse = Date()
        armIdle()
        let s = Settings.shared
        let wav = try e.convert(base, indexRate: s.indexRate, pitchShift: s.pitch)
        let t3 = Date()
        let out = AudioIO.tidy(wav, sr: e.config.sr, volume: s.volume)
        // 每段一個不重複的檔名：App 裡一段在播（或排著等播）時，下一段已經在換聲，
        // 用秒數當檔名會撞名，清舊檔也會把還沒播的那段刪掉
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("isla-\(UUID().uuidString).wav")
        try AudioIO.writeWav(out, sr: e.config.sr, to: url)
        cleanOld(except: url)
        let f = { (a: Date, b: Date) in String(format: "%.1f", b.timeIntervalSince(a)) }
        return Result(url: url, seconds: Double(out.count) / Double(e.config.sr),
                      timing: "載入模型 \(f(t0, t1)) 秒・底聲 \(f(t1, t2)) 秒・換聲 \(f(t2, t3)) 秒（\(e.unitsName)：\(e.breakdown)）",
                      samples: out, sr: e.config.sr)
    }

    /// 只刪 10 分鐘以前的：比較新的可能還排著等播、或捷徑正要複製
    private func cleanOld(except keep: URL) {
        let tmp = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cutoff = Date().addingTimeInterval(-600)
        for f in files where f.lastPathComponent.hasPrefix("isla-") && f != keep {
            let made = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if made < cutoff { try? FileManager.default.removeItem(at: f) }
        }
    }
}

/// 速度紀錄：從捷徑叫她時，每一段花了幾秒。存在手機裡，App 的「速度紀錄」看得到（最新的在最上面，留 30 筆）
enum SpeedLog {
    private static let key = "speedLog"
    private static let lock = NSLock()

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.S"
        return f.string(from: d)
    }

    static func secs(_ a: Date, _ b: Date = Date()) -> String { String(format: "%.1f", b.timeIntervalSince(a)) }

    /// start：這段從什麼時候開始（看兩段之間隔多久，就知道捷徑本身花了多少）
    static func add(_ name: String, start: Date, _ detail: String) {
        let line = "\(stamp(start)) \(name)：\(detail)（共 \(secs(start)) 秒）"
        print("[Speed] \(line)")
        lock.lock(); defer { lock.unlock() }
        var a = UserDefaults.standard.stringArray(forKey: key) ?? []
        a.insert(line, at: 0)
        UserDefaults.standard.set(Array(a.prefix(30)), forKey: key)
    }

    static var lines: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
