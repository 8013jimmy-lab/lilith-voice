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
    /// 是不是從捷徑在背景叫的（只影響神經引擎開關和速度紀錄的標示）。
    /// 前景、背景現在都用 CPU，所以換模式不用清掉已載入的模型，不會每次重新載入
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
        usedModels.removeAll(); usedANE.removeAll(); stageRun.removeAll(); stageLoad.removeAll()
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
        let sec = fits.first(where: { isLoaded(sec: $0) }) ?? smallest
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
        var rng = SystemRandomNumberGenerator()
        let har = Self.harmonic(f0T, config, &rng)
        let noise = (0..<(config.inter * T)).map { _ in Float(Self.gauss(&rng)) }

        let voice = try model(voiceURL, function: "s\(sec)")
        t0 = Date()
        let out = try voice.prediction(from: try Self.provider([
            "phone": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: phone, shape: [1, T, d])),
            "pitch": MLFeatureValue(shapedArray: MLShapedArray<Int32>(scalars: pitch, shape: [1, T])),
            "lengths": MLFeatureValue(shapedArray: MLShapedArray<Int32>(scalars: [Int32(pLen)], shape: [1])),
            "noise": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: noise, shape: [1, config.inter, T])),
            "har": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: har, shape: [1, 1, T * config.upp])),
        ]))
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
    /// 例如「聽內容 1.2・音色 2.0（載入 0.8）・音高 0.4」
    var breakdown: String {
        let f = { (x: Double) in String(format: "%.1f", x) }
        return ["聽內容", "音色", "音高"].compactMap { n -> String? in
            guard let r = stageRun[n] else { return nil }
            let l = stageLoad[n] ?? 0
            return l >= 0.05 ? "\(n) \(f(r))（載入 \(f(l))）" : "\(n) \(f(r))"
        }.joined(separator: "・")
    }

    /// 上一次換聲用到的模型，和其中用神經引擎的（速度紀錄要標）
    private var usedModels: Set<String> = []
    private var usedANE: Set<String> = []

    /// 現在用哪種晶片：前景 CPU；背景預設 CPU，開了神經引擎就標幾個模型用了神經引擎
    var unitsName: String {
        guard background else { return "前景 CPU" }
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

    private func useANE(_ base: String) -> Bool {
        background && Settings.shared.useANE && Self.aneOK.contains(base)
    }

    private func cacheKey(_ url: URL, _ function: String) -> String {
        let base = url.lastPathComponent + "/" + function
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
        let ane = useANE(base)
        usedModels.insert(url.lastPathComponent)
        if ane { usedANE.insert(url.lastPathComponent) }
        let key = cacheKey(url, function)
        if let m = loaded[key] {
            // 最近用過的排到最後，最久沒用的先丟
            loadOrder.removeAll { $0 == key }
            loadOrder.append(key)
            return m
        }
        let cfg = MLModelConfiguration()
        // 前景、背景都用 CPU：量過 GPU 沒比較快，還偶爾卡很久，而且兩種混用會一直重新載入。
        // 開了神經引擎開關、而且這個模型準備成功過，背景才用神經引擎
        cfg.computeUnits = ane ? .cpuAndNeuralEngine : .cpuOnly
        cfg.functionName = function
        let t = Date()
        print("[Isla] 載入 \(key)…")
        let m = try MLModel(contentsOf: url, configuration: cfg)
        stageLoad[stageName(url), default: 0] += Date().timeIntervalSince(t)
        print("[Isla] 載入 \(key) 完成，\(String(format: "%.1f", Date().timeIntervalSince(t))) 秒")
        loaded[key] = m
        loadOrder.append(key)
        // 最多同時留 6 個（兩種長度各三個模型），省記憶體
        while loadOrder.count > 6 { loaded.removeValue(forKey: loadOrder.removeFirst()) }
        return m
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
        for i in 0..<x.count { xp[half + i] = x[i] }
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
        for i in 0..<mag.count { mag[i] = sqrtf(re[i] * re[i] + im[i] * im[i]) }
        var mel = [Float](repeating: 0, count: Self.nMels * frames)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(Self.nMels), Int32(frames), Int32(bins),
                    1, melBasis, Int32(bins), mag, Int32(bins), 0, &mel, Int32(frames))
        for i in 0..<mel.count { mel[i] = logf(max(mel[i], 1e-5)) }
        return mel
    }

    static func rmvpeDecode(_ hidden: [Float], frames: Int, thred: Float = 0.03) -> [Double] {
        let c = 360
        var f0 = [Double](repeating: 0, count: frames)
        for t in 0..<frames {
            let row = t * c
            var best = 0
            var mx: Float = -1
            for k in 0..<c where hidden[row + k] > mx { mx = hidden[row + k]; best = k }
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

    static func harmonic(_ f0: [Double], _ cfg: VoiceConfig, _ rng: inout SystemRandomNumberGenerator) -> [Float] {
        let sr = Double(cfg.sr), upp = cfg.upp
        var out = [Float](repeating: 0, count: f0.count * upp)
        var cum = 0.0
        for t in 0..<f0.count {
            let inc = f0[t] / sr
            if t > 0 {
                let prev = f0[t - 1] / sr
                let rem = fmod(prev * Double(upp) + 0.5, 1.0) - 0.5
                cum = fmod(cum + rem, 1.0)
            }
            let voiced = f0[t] > 0
            let amp = voiced ? cfg.noise_std : cfg.sine_amp / 3
            for k in 0..<upp {
                let phase = inc * Double(k + 1) + cum
                let sine = voiced ? sin(2 * Double.pi * phase) * cfg.sine_amp : 0
                let wave = sine + amp * gauss(&rng)
                out[t * upp + k] = Float(tanh(cfg.har_w * wave + cfg.har_b))
            }
        }
        return out
    }

    static func gauss(_ rng: inout SystemRandomNumberGenerator) -> Double {
        let u1 = Double.random(in: Double.ulpOfOne..<1, using: &rng)
        let u2 = Double.random(in: 0..<1, using: &rng)
        return sqrt(-2 * log(u1)) * cos(2 * Double.pi * u2)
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
        var out = feats
        let k = 8
        for i in 0..<f {
            var an: Float = 0
            feats.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * d, 1, &an, vDSP_Length(d)) }
            var best: [(Float, Int)] = []
            best.reserveCapacity(k + 1)
            for j in 0..<indexN {
                let dist = max(an - 2 * dots[i * indexN + j] + indexNorms[j], 1e-12)
                if best.count < k || dist < best[best.count - 1].0 {
                    let pos = best.firstIndex { $0.0 > dist } ?? best.count
                    best.insert((dist, j), at: pos)
                    if best.count > k { best.removeLast() }
                }
            }
            var w = best.map { 1 / ($0.0 * $0.0) }
            let ws = w.reduce(0, +)
            for t in w.indices { w[t] /= ws }
            for c in 0..<d {
                var near: Float = 0
                for t in 0..<best.count { near += index[best[t].1 * d + c] * w[t] }
                out[i * d + c] = rate * near + (1 - rate) * feats[i * d + c]
            }
        }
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
