// Isla 的換聲引擎（Core ML 版）：在 iPhone 上把一段聲音換成她的音色。
// 步驟跟 ios/ref_coreml.py 一模一樣（那是 Python 版的標準答案）。
import Accelerate
import CoreML
import CryptoKit
import Foundation

struct VoiceConfig: Decodable {
    let sr: Int
    let hidden: Int
    let upp: Int
    let inter: Int
    let sine_amp: Double
    let noise_std: Double
    let har_w: Double
    let har_b: Double
    let buckets: [Int]
    let index_n: Int?
    let index_dim: Int?
    let pitch: String?
}

enum VoiceError: LocalizedError {
    case missing(String)
    case badOutput(String)
    var errorDescription: String? {
        switch self {
        case .missing(let s): return "找不到模型檔：\(s)（Models 資料夾有加進 App 嗎？）"
        case .badOutput(let s): return "模型輸出不對：\(s)"
        }
    }
}

final class VoiceEngine {
    static let sr16 = 16000
    private static let hop = 160
    private static let f0Min: Double = 50
    private static let f0Max: Double = 1100
    private static let yinW = 640
    private static let tauMin = 14     // 16000 / 1100
    private static let tauMax = 320    // 16000 / 50
    private static let yinTh = 0.15

    let config: VoiceConfig
    private let contentvecURL: URL
    private let voiceURL: URL
    private var pitchURL: URL?
    private var melBasis: [Float] = []   // [128 * 513]
    private var dftCos: [Float] = []     // [1024 * 513]，已乘上 Hann 窗
    private var dftSin: [Float] = []
    private var loaded: [String: MLModel] = [:]
    /// 現在是不是在背景（捷徑、鎖定螢幕）。
    /// 前景：音色模型用 GPU（量過 GPU 0.8 秒、CPU 2.1 秒）；背景 iOS 不讓用 GPU，全部用 CPU。
    /// GPU 版和 CPU 版分開記，前景背景換來換去不會把對方丟掉
    var background = false
    private var loadOrder: [String] = []
    private var index: [Float] = []      // [indexN * dim]
    private var indexNorms: [Float] = []
    private var indexN = 0
    private var dim = 768

    init(modelDir: URL) throws {
        func file(_ name: String) throws -> URL {
            let u = modelDir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: u.path) else { throw VoiceError.missing(name) }
            return u
        }
        config = try JSONDecoder().decode(VoiceConfig.self, from: Data(contentsOf: try file("config.json")))
        // Xcode 可能已經把 .mlpackage 編譯成 .mlmodelc；沒有的話在手機上編譯
        func mlmodel(_ name: String) throws -> URL {
            let c = modelDir.appendingPathComponent("\(name).mlmodelc")
            if FileManager.default.fileExists(atPath: c.path) { return c }
            return try Self.compiled(try file("\(name).mlpackage"), name: name)
        }
        contentvecURL = try mlmodel("ContentVec")
        voiceURL = try mlmodel("IslaVoice")
        if config.pitch == "rmvpe" {
            pitchURL = try mlmodel("Pitch")
            let raw = try Data(contentsOf: try file("mel.bin"))
            melBasis = [Float](repeating: 0, count: Self.nMels * Self.nBins)
            _ = melBasis.withUnsafeMutableBytes { raw.copyBytes(to: $0) }
            let n = Self.nFFT
            dftCos = [Float](repeating: 0, count: n * Self.nBins)
            dftSin = [Float](repeating: 0, count: n * Self.nBins)
            for i in 0..<n {
                let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n))
                for k in 0..<Self.nBins {
                    let a = 2 * Double.pi * Double(i * k % n) / Double(n)
                    dftCos[i * Self.nBins + k] = Float(w * cos(a))
                    dftSin[i * Self.nBins + k] = Float(w * sin(a))
                }
            }
        }

        if let n = config.index_n, n > 0, let d = config.index_dim {
            let raw = try Data(contentsOf: try file("index.bin"))
            var halfs = [UInt16](repeating: 0, count: n * d)
            _ = halfs.withUnsafeMutableBytes { raw.copyBytes(to: $0) }
            index = halfs.map { Float(Float16(bitPattern: $0)) }
            indexN = n
            dim = d
            indexNorms = (0..<n).map { i in
                var s: Float = 0
                index.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * d, 1, &s, vDSP_Length(d)) }
                return s
            }
        }
    }

    /// 最長一次處理幾秒（扣掉前後補邊）
    var maxSeconds: Int { (config.buckets.last ?? 24) - 2 }

    /// 16kHz 單聲道的聲音 → Isla 的聲音（取樣率 config.sr）
    func convert(_ audio16: [Float], indexRate: Float = 0.75, pitchShift: Double = 0) throws -> [Float] {
        usedModels.removeAll(); usedANE.removeAll(); usedGPU = false; stageRun.removeAll(); stageLoad.removeAll()
        convertStart = Date()
        defer { convertEnd = Date() }
        let maxLen = maxSeconds * Self.sr16
        guard audio16.count > maxLen else { return try convertOne(audio16, indexRate: indexRate, pitchShift: pitchShift) }
        // 太長就平均切段，各自換聲再接起來
        let parts = (audio16.count + maxLen - 1) / maxLen
        let size = (audio16.count + parts - 1) / parts
        var out: [Float] = []
        for p in 0..<parts {
            let a = p * size, b = min(audio16.count, a + size)
            out += try convertOne(Array(audio16[a..<b]), indexRate: indexRate, pitchShift: pitchShift)
        }
        return out
    }

    private func convertOne(_ audio16: [Float], indexRate: Float, pitchShift: Double) throws -> [Float] {
        let pad = Self.sr16
        let x = Self.reflectPad(audio16, pad)
        let fits = config.buckets.filter { $0 * Self.sr16 >= x.count }
        guard let smallest = fits.first else {
            throw VoiceError.badOutput("太長了（\(x.count / Self.sr16) 秒）")
        }
        // 已經載入的長度裝得下就直接用（後面補零），不用為了短一點的長度重新載入模型（每次要好幾秒）
        // 但太大（超過兩倍）就不划算了：多跑的時間比載入還久，改載入剛好的長度
        let sec = fits.first(where: { $0 <= smallest * 2 && isLoaded(sec: $0) }) ?? smallest
        Self.lastBucket = sec
        let T = sec * 100
        var pLen = x.count / Self.hop

        // 音高：有 RMVPE 模型就用它，不然用 YIN
        var f0 = try (pitchURL != nil ? rmvpe(x, sec: sec, pLen: pLen) : Self.yin(x, pLen: pLen))
        if pitchShift != 0 {
            let k = pow(2, pitchShift / 12)
            for i in f0.indices { f0[i] *= k }
        }

        // ContentVec：聽懂說了什麼
        var xin = x
        xin += [Float](repeating: 0, count: sec * Self.sr16 - x.count)
        let cv = try model(contentvecURL, function: "s\(sec)")
        var t0 = Date()
        let cvOut = try cv.prediction(from: try Self.provider([
            "audio": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: xin, shape: [1, xin.count])),
        ]))
        guard let fv = cvOut.featureValue(for: "feats")?.multiArrayValue else { throw VoiceError.badOutput("feats") }
        stageRun["聽內容", default: 0] += Date().timeIntervalSince(t0)
        print("[Isla] ContentVec \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
        let featsArr = MLShapedArray<Float>(converting: fv)
        guard featsArr.shape.count == 3 else { throw VoiceError.badOutput("feats \(featsArr.shape)") }
        let d = featsArr.shape[2]
        let f = min(featsArr.shape[1], pLen / 2 + 1)
        let feats = blendIndex(Array(featsArr.scalars[0..<(f * d)]), frames: f, dim: d, rate: indexRate)
        pLen = min(pLen, f * 2)

        // 組成固定長度 T 的輸入（後面補零，用 lengths 遮掉）
        var phone = [Float](repeating: 0, count: T * d)
        for i in 0..<pLen {
            let src = (i / 2) * d
            phone.withUnsafeMutableBufferPointer { dst in
                feats.withUnsafeBufferPointer { s in
                    (dst.baseAddress! + i * d).update(from: s.baseAddress! + src, count: d)
                }
            }
        }
        var f0T = [Double](repeating: 0, count: T)
        for i in 0..<pLen { f0T[i] = f0[i] }
        var pitch = [Int32](repeating: 1, count: T)
        let c = Self.coarse(Array(f0[0..<pLen]))
        for i in 0..<pLen { pitch[i] = c[i] }
        let har = Self.harmonic(f0T, config)
        let noise = Self.gaussArray(config.inter * T)

        let vin = try voiceInput(phone: phone, pitch: pitch, len: pLen, noise: noise, har: har, T: T, d: d)
        let onGPU = useGPU(voiceURL)
        let voice = try model(voiceURL, function: "s\(sec)")
        t0 = Date()
        let out: MLFeatureProvider
        do { out = try voice.prediction(from: vin) }
        catch let error where onGPU {
            // GPU 跑失敗（例如換聲到一半 App 被切到背景）：這次改用 CPU 重跑
            print("[Isla] GPU 音色失敗，改用 CPU：\(error)")
            gpuFails += 1
            usedGPU = false
            out = try cpuModel(voiceURL, function: "s\(sec)").prediction(from: vin)
        }
        stageRun["音色", default: 0] += Date().timeIntervalSince(t0)
        print("[Isla] 音色 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
        guard let av = out.featureValue(for: "audio")?.multiArrayValue else { throw VoiceError.badOutput("audio") }
        var wav = Array(MLShapedArray<Float>(converting: av).scalars.prefix(pLen * config.upp))
        let cut = config.sr * pad / Self.sr16
        if wav.count > 2 * cut { wav = Array(wav[cut..<(wav.count - cut)]) }
        return wav
    }

    // MARK: - Core ML 模型

    /// .mlpackage 第一次用時在手機上編譯，存起來下次直接用
    private static func compiled(_ pkg: URL, name: String) throws -> URL {
        let fm = FileManager.default
        let dir = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("IslaModels", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("\(name).mlmodelc")
        let marker = dir.appendingPathComponent("\(name).version")
        let manifest = (try? Data(contentsOf: pkg.appendingPathComponent("Manifest.json"))) ?? Data()
        let version = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        if fm.fileExists(atPath: dst.path), (try? String(contentsOf: marker, encoding: .utf8)) == version {
            return dst
        }
        let tmp = try MLModel.compileModel(at: pkg)
        try? fm.removeItem(at: dst)
        try fm.moveItem(at: tmp, to: dst)
        try version.write(to: marker, atomically: true, encoding: .utf8)
        return dst
    }

    /// 哪些模型（檔名/長度）已經在神經引擎上準備成功；只有這些在背景會用神經引擎，其他照舊用 CPU
    static var aneOK: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "aneOK") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "aneOK") }
    }

    /// 上一次換聲每個模型花的秒數（跑、載入分開），速度紀錄要列
    private var stageRun: [String: Double] = [:]
    private var stageLoad: [String: Double] = [:]
    private func stageName(_ url: URL) -> String {
        url == contentvecURL ? "聽內容" : (url == voiceURL ? "音色" : "音高")
    }
    private var convertStart = Date()
    private var convertEnd = Date()
    /// 例如「聽內容 1.2・音色 2.0（載入 0.8）・音高 0.4・其他 0.3」，其他＝模型以外的整理計算
    var breakdown: String {
        let f = { (x: Double) in String(format: "%.1f", x) }
        var parts = ["聽內容", "音色", "音高"].compactMap { n -> String? in
            guard let r = stageRun[n] else { return nil }
            let l = stageLoad[n] ?? 0
            return l >= 0.05 ? "\(n) \(f(r))（載入 \(f(l))）" : "\(n) \(f(r))"
        }
        let used = stageRun.values.reduce(0, +) + stageLoad.values.reduce(0, +)
        parts.append("其他 \(f(max(0, convertEnd.timeIntervalSince(convertStart) - used)))")
        return parts.joined(separator: "・")
    }

    /// 上一次換聲用到的模型，和其中用神經引擎的（速度紀錄要標）
    private var usedModels: Set<String> = []
    private var usedANE: Set<String> = []
    private var usedGPU = false

    /// 現在用哪種晶片：前景 CPU；背景預設 CPU，開了神經引擎就標幾個模型用了神經引擎
    var unitsName: String {
        guard background else { return usedGPU ? "前景 音色 GPU" : "前景 CPU" }
        if usedANE.isEmpty { return "背景 CPU" }
        return usedANE.count == usedModels.count ? "背景 神經引擎" : "背景 神經引擎 \(usedANE.count)/\(usedModels.count)"
    }

    /// 先在前景把每種長度的模型用神經引擎編譯一次（第一次很久），之後背景載入就快了。
    /// 哪個模型神經引擎不支援，就記下來、之後那個模型都用 CPU，不再浪費時間試
    func prepareANE(progress: (ANEStep) -> Void) -> [String] {
        var models = [("聽內容", contentvecURL), ("音色", voiceURL)]
        if let p = pitchURL { models.append(("音高", p)) }
        let buckets = config.buckets
        // 先把全部格子列出來（等待中），畫面才看得到總共有哪些
        for sec in buckets { for (name, _) in models { progress(ANEStep(model: name, sec: sec, state: .waiting)) } }
        var ok = Set<String>(), failed = Set<String>(), lines: [String] = []
        for sec in buckets {
            for (name, url) in models {
                if failed.contains(name) { progress(ANEStep(model: name, sec: sec, state: .skipped)); continue }
                let t = Date()
                progress(ANEStep(model: name, sec: sec, state: .running(t)))
                let cfg = MLModelConfiguration()
                cfg.computeUnits = .cpuAndNeuralEngine
                cfg.functionName = "s\(sec)"
                do {
                    _ = try MLModel(contentsOf: url, configuration: cfg)
                    ok.insert(url.lastPathComponent + "/s\(sec)")
                    let secs = Date().timeIntervalSince(t)
                    print("[Isla] 神經引擎準備 \(url.lastPathComponent)/s\(sec)，\(Int(secs)) 秒")
                    progress(ANEStep(model: name, sec: sec, state: .done(secs)))
                } catch {
                    failed.insert(name)
                    print("[Isla] 神經引擎不支援 \(url.lastPathComponent)/s\(sec)：\(error)")
                    let why = String(error.localizedDescription.prefix(80))
                    progress(ANEStep(model: name, sec: sec, state: .failed(why, Date().timeIntervalSince(t))))
                    lines.append("\(name)：\(sec) 秒長度不行，這個之後用 CPU")
                }
            }
        }
        Self.aneOK = ok
        return lines
    }

    /// 上次換聲用的長度（秒）。下次一叫就先載入這個長度，大部分句子剛好用得上
    static var lastBucket: Int {
        get { let v = UserDefaults.standard.integer(forKey: "lastBucket"); return v > 0 ? v : 6 }
        set { UserDefaults.standard.set(newValue, forKey: "lastBucket") }
    }

    /// 先把上次用的長度的三個模型載入記憶體（已經在就不做事），
    /// 這樣等網站回話、等底聲的時候就順便載好，換聲時不用再等
    func preload() throws {
        let sec = config.buckets.contains(Self.lastBucket) ? Self.lastBucket : (config.buckets.first ?? 6)
        guard !isLoaded(sec: sec) else { return }
        var urls = [contentvecURL, voiceURL]
        if let p = pitchURL { urls.insert(p, at: 0) }
        for u in urls { _ = try model(u, function: "s\(sec)") }
    }

    private func useANE(_ base: String) -> Bool {
        background && Settings.shared.useANE && Self.aneOK.contains(base)
    }

    /// 前景時音色用 GPU。其他兩個模型本來就快（0.1～0.5 秒），留在 CPU，省記憶體也少一次載入
    private func useGPU(_ url: URL) -> Bool { !background && gpuFails < 2 && url == voiceURL }
    /// GPU 失敗幾次了（例如換聲到一半剛好切到背景）。失敗兩次，這次開 App 之後就都用 CPU
    private var gpuFails = 0

    private func cacheKey(_ url: URL, _ function: String) -> String {
        let base = url.lastPathComponent + "/" + function
        if useGPU(url) { return base + "/gpu" }
        return base + (useANE(base) ? "/ane" : "/cpu")
    }

    /// 這個長度的三個模型是不是都已經在記憶體裡
    private func isLoaded(sec: Int) -> Bool {
        var urls = [contentvecURL, voiceURL]
        if let p = pitchURL { urls.append(p) }
        return urls.allSatisfy { loaded[cacheKey($0, "s\(sec)")] != nil }
    }

    private func model(_ url: URL, function: String) throws -> MLModel {
        let base = url.lastPathComponent + "/" + function
        let gpu = useGPU(url)
        let ane = !gpu && useANE(base)
        usedModels.insert(url.lastPathComponent)
        if ane { usedANE.insert(url.lastPathComponent) }
        if gpu { usedGPU = true }
        let key = cacheKey(url, function)
        if let m = loaded[key] {
            // 最近用過的排到最後，最久沒用的先丟
            loadOrder.removeAll { $0 == key }
            loadOrder.append(key)
            return m
        }
        let cfg = MLModelConfiguration()
        // 前景的音色用 GPU；其他用 CPU。
        // 開了神經引擎開關、而且這個模型準備成功過，背景才用神經引擎
        cfg.computeUnits = gpu ? .cpuAndGPU : (ane ? .cpuAndNeuralEngine : .cpuOnly)
        cfg.functionName = function
        let t = Date()
        print("[Isla] 載入 \(key)…")
        let m: MLModel
        do { m = try MLModel(contentsOf: url, configuration: cfg) }
        catch let error where gpu {
            // GPU 版載不起來：這次改載 CPU 版
            print("[Isla] GPU 載入失敗，改用 CPU：\(error)")
            gpuFails += 1
            usedGPU = false
            return try cpuModel(url, function: function)
        }
        // GPU 第一次跑會先花幾秒準備（之前看過一次 9.5 秒），載入時先空跑一次，真的換聲就不用等
        if gpu, let sec = Int(function.dropFirst()) { try? warmVoice(m, sec: sec) }
        stageLoad[stageName(url), default: 0] += Date().timeIntervalSince(t)
        print("[Isla] 載入 \(key) 完成，\(String(format: "%.1f", Date().timeIntervalSince(t))) 秒")
        loaded[key] = m
        loadOrder.append(key)
        // 最多同時留 8 個（兩種長度各三個 CPU 模型，加上前景兩個 GPU 音色），省記憶體
        while loadOrder.count > 8 { loaded.removeValue(forKey: loadOrder.removeFirst()) }
        return m
    }

    /// GPU 出問題時拿 CPU 版（暫時當作在背景）
    private func cpuModel(_ url: URL, function: String) throws -> MLModel {
        let was = background
        background = true
        defer { background = was }
        return try model(url, function: function)
    }

    /// 音色模型的輸入（真的換聲和空跑共用）
    private func voiceInput(phone: [Float], pitch: [Int32], len: Int, noise: [Float], har: [Float], T: Int, d: Int) throws -> MLFeatureProvider {
        try Self.provider([
            "phone": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: phone, shape: [1, T, d])),
            "pitch": MLFeatureValue(shapedArray: MLShapedArray<Int32>(scalars: pitch, shape: [1, T])),
            "lengths": MLFeatureValue(shapedArray: MLShapedArray<Int32>(scalars: [Int32(len)], shape: [1])),
            "noise": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: noise, shape: [1, config.inter, T])),
            "har": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: har, shape: [1, 1, T * config.upp])),
        ])
    }

    /// 用全是 0 的輸入空跑一次 GPU 音色模型
    private func warmVoice(_ m: MLModel, sec: Int) throws {
        let T = sec * 100
        let t = Date()
        _ = try m.prediction(from: try voiceInput(phone: [Float](repeating: 0, count: T * dim),
                                                  pitch: [Int32](repeating: 1, count: T), len: T,
                                                  noise: [Float](repeating: 0, count: config.inter * T),
                                                  har: [Float](repeating: 0, count: T * config.upp), T: T, d: dim))
        print("[Isla] GPU 音色 s\(sec) 空跑 \(String(format: "%.1f", Date().timeIntervalSince(t))) 秒")
    }

    private static func provider(_ d: [String: MLFeatureValue]) throws -> MLFeatureProvider {
        try MLDictionaryFeatureProvider(dictionary: d)
    }

    // MARK: - 音高（RMVPE，跟 ref_coreml.py 的 rmvpe() 一樣）

    private static let nFFT = 1024
    private static let nBins = 513
    private static let nMels = 128

    private func rmvpe(_ x: [Float], sec: Int, pLen: Int) throws -> [Double] {
        guard let url = pitchURL else { return [] }
        var xin = x
        xin += [Float](repeating: 0, count: sec * Self.sr16 - x.count)
        let frames = xin.count / Self.hop + 1
        var mel = melSpec(xin, frames: frames)          // [128][frames]
        let T = (frames + 31) / 32 * 32
        if T > frames {
            // 時間軸反射補到 32 的倍數
            var padded = [Float](repeating: 0, count: Self.nMels * T)
            for m in 0..<Self.nMels {
                for j in 0..<T {
                    let src = j < frames ? j : 2 * (frames - 1) - j
                    padded[m * T + j] = mel[m * frames + max(0, src)]
                }
            }
            mel = padded
        }
        let pm = try model(url, function: "s\(sec)")
        let tp = Date()
        let out = try pm.prediction(from: try Self.provider([
            "mel": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: mel, shape: [1, Self.nMels, T])),
        ]))
        stageRun["音高", default: 0] += Date().timeIntervalSince(tp)
        guard let hv = out.featureValue(for: "hidden")?.multiArrayValue else { throw VoiceError.badOutput("hidden") }
        let hidden = MLShapedArray<Float>(converting: hv).scalars   // [T * 360]
        return Self.rmvpeDecode(hidden, frames: min(pLen, T))
            + [Double](repeating: 0, count: max(0, pLen - T))
    }

    /// log-mel：1024 點 Hann 窗、每 160 點一格、前後反射補 512（DFT 用矩陣乘法算）
    private func melSpec(_ x: [Float], frames: Int) -> [Float] {
        let n = Self.nFFT, half = n / 2, bins = Self.nBins
        var xp = [Float](repeating: 0, count: x.count + n)
        xp.replaceSubrange(half..<(half + x.count), with: x)
        for i in 1...half {
            xp[half - i] = x[min(i, x.count - 1)]
            xp[half + x.count - 1 + i] = x[max(0, x.count - 1 - i)]
        }
        var framed = [Float](repeating: 0, count: frames * n)
        for f in 0..<frames {
            framed.withUnsafeMutableBufferPointer { dst in
                xp.withUnsafeBufferPointer { src in
                    (dst.baseAddress! + f * n).update(from: src.baseAddress! + f * Self.hop, count: n)
                }
            }
        }
        var re = [Float](repeating: 0, count: frames * bins)
        var im = [Float](repeating: 0, count: frames * bins)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(frames), Int32(bins), Int32(n),
                    1, framed, Int32(n), dftCos, Int32(bins), 0, &re, Int32(bins))
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(frames), Int32(bins), Int32(n),
                    1, framed, Int32(n), dftSin, Int32(bins), 0, &im, Int32(bins))
        var mag = [Float](repeating: 0, count: frames * bins)
        var magN = Int32(mag.count)
        re.withUnsafeBufferPointer { r in
            im.withUnsafeBufferPointer { m in
                mag.withUnsafeMutableBufferPointer { g in
                    vDSP_vmma(r.baseAddress!, 1, r.baseAddress!, 1, m.baseAddress!, 1, m.baseAddress!, 1,
                              g.baseAddress!, 1, vDSP_Length(g.count))
                    vvsqrtf(g.baseAddress!, g.baseAddress!, &magN)
                }
            }
        }
        var mel = [Float](repeating: 0, count: Self.nMels * frames)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(Self.nMels), Int32(frames), Int32(bins),
                    1, melBasis, Int32(bins), mag, Int32(bins), 0, &mel, Int32(frames))
        var minMel: Float = 1e-5
        var melN = Int32(mel.count)
        mel.withUnsafeMutableBufferPointer { b in
            vDSP_vthr(b.baseAddress!, 1, &minMel, b.baseAddress!, 1, vDSP_Length(b.count))
            vvlogf(b.baseAddress!, b.baseAddress!, &melN)
        }
        return mel
    }

    static func rmvpeDecode(_ hidden: [Float], frames: Int, thred: Float = 0.03) -> [Double] {
        let c = 360
        var f0 = [Double](repeating: 0, count: frames)
        for t in 0..<frames {
            let row = t * c
            var mx: Float = 0
            var bi: vDSP_Length = 0
            hidden.withUnsafeBufferPointer { vDSP_maxvi($0.baseAddress! + row, 1, &mx, &bi, vDSP_Length(c)) }
            let best = Int(bi)
            if mx <= thred { continue }
            var num = 0.0, den = 0.0
            for k in max(0, best - 4)...min(c - 1, best + 4) {
                let w = Double(hidden[row + k])
                num += w * (20 * Double(k) + 1997.3794084376191)
                den += w
            }
            guard den > 0 else { continue }
            f0[t] = 10 * pow(2, (num / den) / 1200)
        }
        return f0
    }

    // MARK: - 音高（YIN，每 10ms 一格）

    static func yin(_ x: [Float], pLen: Int) -> [Double] {
        let span = yinW + tauMax
        let half = span / 2
        let scale = Double(quantileAbs(x, 0.999))
        let gate = Float((0.02 * scale) * (0.02 * scale))
        var xp = [Float](repeating: 0, count: half)
        xp += x
        xp += [Float](repeating: 0, count: span)
        var f0 = [Double](repeating: 0, count: pLen)
        var d = [Double](repeating: 0, count: tauMax + 1)
        var cm = [Double](repeating: 1, count: tauMax + 1)
        xp.withUnsafeBufferPointer { buf in
            for i in 0..<pLen {
                let seg = buf.baseAddress! + i * hop
                var energy: Float = 0
                vDSP_measqv(seg, 1, &energy, vDSP_Length(yinW))
                if energy < gate { continue }
                for t in 0...tauMax {
                    var s: Float = 0
                    vDSP_distancesq(seg, 1, seg + t, 1, &s, vDSP_Length(yinW))
                    d[t] = Double(s)
                }
                var run = 0.0
                for t in 1...tauMax {
                    run += d[t]
                    cm[t] = d[t] * Double(t) / max(run, 1e-12)
                }
                var tau = -1
                var t = tauMin
                while t < tauMax {
                    if cm[t] < yinTh {
                        while t + 1 < tauMax && cm[t + 1] < cm[t] { t += 1 }
                        tau = t
                        break
                    }
                    t += 1
                }
                if tau < 0 { continue }
                let a = cm[tau - 1], b = cm[tau], c = cm[tau + 1]
                let den = a - 2 * b + c
                let shift = abs(den) > 1e-12 ? (a - c) / (2 * den) : 0
                let f = Double(sr16) / (Double(tau) + shift)
                if f >= f0Min && f <= f0Max { f0[i] = f }
            }
        }
        // 中位數濾波（3 格）
        var out = f0
        if pLen >= 3 {
            for i in 1..<(pLen - 1) {
                let w = [f0[i - 1], f0[i], f0[i + 1]].sorted()
                out[i] = w[1]
            }
        }
        return out
    }

    // MARK: - NSF 正弦波音源（原本在模型裡）

    /// 音高 → 給音色模型的諧波（整段一次用向量運算算，比一個一個樣本算快很多）
    static func harmonic(_ f0: [Double], _ cfg: VoiceConfig) -> [Float] {
        let sr = Double(cfg.sr), upp = cfg.upp
        let total = f0.count * upp
        guard total > 0 else { return [] }
        var phase = [Float](repeating: 0, count: total)
        var sineAmp = [Float](repeating: 0, count: total)
        var noiseAmp = [Float](repeating: 0, count: total)
        var cum = 0.0
        phase.withUnsafeMutableBufferPointer { ph in
            sineAmp.withUnsafeMutableBufferPointer { sa in
                noiseAmp.withUnsafeMutableBufferPointer { na in
                    for t in 0..<f0.count {
                        let inc = f0[t] / sr
                        if t > 0 {
                            let prev = f0[t - 1] / sr
                            let rem = fmod(prev * Double(upp) + 0.5, 1.0) - 0.5
                            cum = fmod(cum + rem, 1.0)
                        }
                        // 這一格的相位：inc*(k+1) + cum，k = 0..upp-1
                        var start = Float(inc + cum), step = Float(inc)
                        vDSP_vramp(&start, &step, ph.baseAddress! + t * upp, 1, vDSP_Length(upp))
                        let voiced = f0[t] > 0
                        var s = Float(voiced ? cfg.sine_amp : 0)
                        var n = Float(voiced ? cfg.noise_std : cfg.sine_amp / 3)
                        vDSP_vfill(&s, sa.baseAddress! + t * upp, 1, vDSP_Length(upp))
                        vDSP_vfill(&n, na.baseAddress! + t * upp, 1, vDSP_Length(upp))
                    }
                }
            }
        }
        let gauss = gaussArray(total)
        var out = [Float](repeating: 0, count: total)
        let len = vDSP_Length(total)
        var cnt = Int32(total)
        var twoPi = Float(2 * Double.pi)
        var w = Float(cfg.har_w), b = Float(cfg.har_b)
        phase.withUnsafeMutableBufferPointer { ph in
            out.withUnsafeMutableBufferPointer { o in
                let p = ph.baseAddress!, op = o.baseAddress!
                vDSP_vsmul(p, 1, &twoPi, p, 1, len)
                vvsinf(op, p, &cnt)                                   // sin(2π·相位)
                vDSP_vmul(op, 1, sineAmp, 1, op, 1, len)              // × 正弦大小
                vDSP_vmul(gauss, 1, noiseAmp, 1, p, 1, len)           // 雜訊 × 雜訊大小
                vDSP_vadd(op, 1, p, 1, op, 1, len)
                vDSP_vsmsa(op, 1, &w, &b, op, 1, len)                 // × har_w + har_b
                vvtanhf(op, op, &cnt)
            }
        }
        return out
    }

    /// 一次產生 n 個標準常態亂數（Box-Muller，向量化）
    static func gaussArray(_ n: Int) -> [Float] {
        guard n > 0 else { return [] }
        let m = (n + 1) / 2
        var bits = [UInt32](repeating: 0, count: 2 * m)
        bits.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        var u = [Float](repeating: 0, count: 2 * m)
        var out = [Float](repeating: 0, count: 2 * m)
        var scale = Float(1.0 / 4294967296.0), offset = Float(0.5 / 4294967296.0)
        var minusTwo: Float = -2, twoPi = Float(2 * Double.pi)
        var cnt = Int32(m)
        let len = vDSP_Length(m)
        vDSP_vfltu32(bits, 1, &u, 1, vDSP_Length(2 * m))
        u.withUnsafeMutableBufferPointer { ub in
            out.withUnsafeMutableBufferPointer { ob in
                let u1 = ub.baseAddress!, u2 = u1 + m
                let r = ob.baseAddress!, z2 = r + m
                vDSP_vsmsa(u1, 1, &scale, &offset, u1, 1, vDSP_Length(2 * m))  // 變成 (0, 1)
                vvlogf(r, u1, &cnt)
                vDSP_vsmul(r, 1, &minusTwo, r, 1, len)
                vvsqrtf(r, r, &cnt)                                  // r = √(-2 ln u1)
                vDSP_vsmul(u2, 1, &twoPi, u2, 1, len)
                vvsinf(z2, u2, &cnt)
                vDSP_vmul(z2, 1, r, 1, z2, 1, len)                   // r·sin
                vvcosf(u1, u2, &cnt)
                vDSP_vmul(r, 1, u1, 1, r, 1, len)                    // r·cos
            }
        }
        return Array(out.prefix(n))
    }

    // MARK: - index（加強像她的程度）

    private func blendIndex(_ feats: [Float], frames f: Int, dim d: Int, rate: Float) -> [Float] {
        guard indexN > 0, rate > 0, d == dim, f > 0 else { return feats }
        // 距離² = |a|² - 2 a·b + |b|²
        var dots = [Float](repeating: 0, count: f * indexN)
        feats.withUnsafeBufferPointer { a in
            index.withUnsafeBufferPointer { b in
                dots.withUnsafeMutableBufferPointer { c in
                    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(f), Int32(indexN), Int32(d),
                                1, a.baseAddress!, Int32(d), b.baseAddress!, Int32(d), 0, c.baseAddress!, Int32(indexN))
                }
            }
        }
        var out = [Float](repeating: 0, count: feats.count)
        let k = min(8, indexN)
        let n = vDSP_Length(indexN), dl = vDSP_Length(d)
        var row = [Float](repeating: 0, count: indexN)
        var near = [Float](repeating: 0, count: d)
        var minusTwo: Float = -2
        var lo: Float = 1e-12, hi = Float.greatestFiniteMagnitude
        var keep = rate, mix = 1 - rate
        feats.withUnsafeBufferPointer { fb in
        dots.withUnsafeBufferPointer { db in
        index.withUnsafeBufferPointer { ib in
        indexNorms.withUnsafeBufferPointer { nb in
        row.withUnsafeMutableBufferPointer { rb in
        near.withUnsafeMutableBufferPointer { eb in
        out.withUnsafeMutableBufferPointer { ob in
            let r = rb.baseAddress!, e = eb.baseAddress!
            for i in 0..<f {
                let fi = fb.baseAddress! + i * d
                var an: Float = 0
                vDSP_svesq(fi, 1, &an, dl)
                // 距離² = |a|² - 2 a·b + |b|²
                vDSP_vsma(db.baseAddress! + i * indexN, 1, &minusTwo, nb.baseAddress!, 1, r, 1, n)
                vDSP_vsadd(r, 1, &an, r, 1, n)
                vDSP_vclip(r, 1, &lo, &hi, r, 1, n)
                // 找最近的 k 個：每次取最小的，再把它設成無限大
                var idx = [Int](), wts = [Float]()
                for _ in 0..<k {
                    var mv: Float = 0
                    var mi: vDSP_Length = 0
                    vDSP_minvi(r, 1, &mv, &mi, n)
                    idx.append(Int(mi))
                    wts.append(1 / (mv * mv))
                    r[Int(mi)] = .infinity
                }
                let ws = wts.reduce(0, +)
                vDSP_vclr(e, 1, dl)
                for t in 0..<k {
                    var wt = wts[t] / ws
                    vDSP_vsma(ib.baseAddress! + idx[t] * d, 1, &wt, e, 1, e, 1, dl)
                }
                // 輸出 = rate × 最近的 + (1 - rate) × 原本的
                vDSP_vsmsma(e, 1, &keep, fi, 1, &mix, ob.baseAddress! + i * d, 1, dl)
            }
        }}}}}}}
        return out
    }

    // MARK: - 小工具

    static func reflectPad(_ x: [Float], _ n0: Int) -> [Float] {
        let n = min(n0, x.count - 1)
        guard n > 0 else { return x }
        let left = (1...n).reversed().map { x[$0] }
        let right = (1...n).map { x[x.count - 1 - $0] }
        return left + x + right
    }

    static func quantileAbs(_ x: [Float], _ q: Double) -> Float {
        guard !x.isEmpty else { return 0 }
        let s = x.map { abs($0) }.sorted()
        let pos = q * Double(s.count - 1)
        let lo = Int(pos), hi = min(lo + 1, s.count - 1)
        let fr = Float(pos - Double(lo))
        return s[lo] * (1 - fr) + s[hi] * fr
    }

    static func coarse(_ f0: [Double]) -> [Int32] {
        let melMin = 1127 * log(1 + f0Min / 700)
        let melMax = 1127 * log(1 + f0Max / 700)
        return f0.map { f in
            var mel = 1127 * log(1 + f / 700)
            if mel > 0 { mel = (mel - melMin) * 254 / (melMax - melMin) + 1 }
            mel = min(max(mel, 1), 255)
            return Int32(mel.rounded(.toNearestOrEven))
        }
    }
}

/// 準備神經引擎時，每個模型、每種長度的一格
struct ANEStep: Sendable, Identifiable {
    enum State: Sendable {
        case waiting
        case running(Date)
        case done(Double)
        case failed(String, Double)
        case skipped
    }
    let model: String
    let sec: Int
    var state: State
    var id: String { model + "/\(sec)" }
}
