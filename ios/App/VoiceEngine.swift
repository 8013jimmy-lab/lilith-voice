// Isla 的換聲引擎：在 iPhone 上把一段聲音換成她的音色。
// 步驟跟 ios/ref_infer.py 一模一樣（那是 Python 版的標準答案）。
import Accelerate
import Foundation
import onnxruntime_objc

struct VoiceConfig: Decodable {
    let sr: Int
    let index_n: Int?
    let index_dim: Int?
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
    private static let swiftHop = 256
    private static let f0Min: Float = 50
    private static let f0Max: Float = 1100

    let config: VoiceConfig
    private let env: ORTEnv
    private let contentvec: ORTSession
    private let swiftF0: ORTSession
    private let generator: ORTSession
    private var index: [Float] = []      // [indexN * dim]
    private var indexNorms: [Float] = []
    private var indexN = 0
    private var dim = 768

    init(modelDir: URL) throws {
        func path(_ name: String) throws -> String {
            let u = modelDir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: u.path) else { throw VoiceError.missing(name) }
            return u.path
        }
        let cfgData = try Data(contentsOf: URL(fileURLWithPath: try path("config.json")))
        config = try JSONDecoder().decode(VoiceConfig.self, from: cfgData)
        env = try ORTEnv(loggingLevel: .warning)
        let opts = try ORTSessionOptions()
        try opts.setIntraOpNumThreads(Int32(max(2, ProcessInfo.processInfo.activeProcessorCount - 2)))
        try opts.setGraphOptimizationLevel(.all)
        contentvec = try ORTSession(env: env, modelPath: try path("contentvec.onnx"), sessionOptions: opts)
        swiftF0 = try ORTSession(env: env, modelPath: try path("swift.onnx"), sessionOptions: opts)
        generator = try ORTSession(env: env, modelPath: try path("lilith.onnx"), sessionOptions: opts)

        if let n = config.index_n, n > 0, let d = config.index_dim {
            let raw = try Data(contentsOf: URL(fileURLWithPath: try path("index.bin")))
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

    /// 16kHz 單聲道的聲音 → Isla 的聲音（取樣率 config.sr）
    func convert(_ audio16: [Float], indexRate: Float = 0.75, pitchShift: Float = 0) throws -> [Float] {
        let pad = Self.sr16
        let x = Self.reflectPad(audio16, pad)
        var pLen = x.count / Self.hop

        var f0 = try pitch(x, pLen: pLen)
        if pitchShift != 0 {
            let k = powf(2, pitchShift / 12)
            for i in f0.indices { f0[i] *= k }
        }

        // ContentVec：聽懂說了什麼
        let (featsRaw, frames) = try runFloat(contentvec, input: "audio", data: x, shape: [1, x.count], output: "feats")
        guard frames.count == 3 else { throw VoiceError.badOutput("feats \(frames)") }
        let f = frames[1], d = frames[2]
        var feats = blendIndex(featsRaw, frames: f, dim: d, rate: indexRate)
        // 每格複製成兩格（20ms → 10ms）
        var up = [Float](repeating: 0, count: f * 2 * d)
        for i in 0..<f {
            for r in 0..<2 {
                up.withUnsafeMutableBufferPointer { dst in
                    feats.withUnsafeBufferPointer { src in
                        (dst.baseAddress! + (i * 2 + r) * d).update(from: src.baseAddress! + i * d, count: d)
                    }
                }
            }
        }
        feats = up
        pLen = min(pLen, f * 2)

        let coarse = Self.coarse(Array(f0[0..<pLen]))
        let inputs: [String: ORTValue] = [
            "phone": try Self.tensor(Array(feats[0..<(pLen * d)]), [1, pLen, d]),
            "phone_lengths": try Self.tensor([Int64(pLen)], [1]),
            "sid": try Self.tensor([Int64(0)], [1]),
            "rate": try Self.tensor([Float(1)], [1]),
            "pitch": try Self.tensor(coarse, [1, pLen]),
            "nsff0": try Self.tensor(Array(f0[0..<pLen]), [1, pLen]),
        ]
        let out = try generator.run(withInputs: inputs, outputNames: ["audio"], runOptions: nil)
        guard let audio = out["audio"] else { throw VoiceError.badOutput("no audio") }
        var wav = try Self.floats(audio)
        let cut = config.sr * pad / Self.sr16
        if wav.count > 2 * cut { wav = Array(wav[cut..<(wav.count - cut)]) }
        return wav
    }

    // MARK: - 音高（SWIFT）

    private func pitch(_ x: [Float], pLen: Int) throws -> [Float] {
        var xs = x
        let scale = Self.quantileAbs(x, 0.999)
        if scale > 0 { var s = 1 / scale; vDSP_vsmul(x, 1, &s, &xs, 1, vDSP_Length(x.count)) }
        let inputs: [String: ORTValue] = [
            "audio": try Self.tensor(xs, [1, xs.count]),
            "fmin": try Self.tensor([Self.f0Min], []),
            "fmax": try Self.tensor([Self.f0Max], []),
        ]
        let out = try swiftF0.run(withInputs: inputs, outputNames: ["pitch", "confidence"], runOptions: nil)
        guard let p = out["pitch"], let c = out["confidence"] else { throw VoiceError.badOutput("pitch") }
        let pitch = try Self.floats(p)
        var conf = try Self.floats(c)
        let n = conf.count
        // 太小聲的格子不算有音高
        if xs.count >= n * Self.swiftHop {
            for i in 0..<n {
                var m: Float = 0
                xs.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + i * Self.swiftHop, 1, &m, vDSP_Length(Self.swiftHop)) }
                if m < 1e-3 { conf[i] = 0 }
            }
        }
        let ts = (0..<n).map { Double($0) * Double(Self.swiftHop) / Double(Self.sr16) }
        let tt = (0..<pLen).map { Double($0) * Double(Self.hop) / Double(Self.sr16) }
        var vt: [Double] = [], vl: [Double] = []
        for i in 0..<n where conf[i] >= 0.5 && pitch[i].isFinite && pitch[i] > 0 {
            vt.append(ts[i]); vl.append(log2(Double(pitch[i])))
        }
        guard !vt.isEmpty else { return [Float](repeating: 0, count: pLen) }
        let confD = conf.map(Double.init)
        return tt.map { t in
            if Self.interp(t, ts, confD, left: 0, right: 0) < 0.5 { return 0 }
            return Float(exp2(Self.interp(t, vt, vl, left: vl.first!, right: vl.last!)))
        }
    }

    // MARK: - index（加強像她的程度）

    private func blendIndex(_ feats: [Float], frames f: Int, dim d: Int, rate: Float) -> [Float] {
        guard indexN > 0, rate > 0, d == dim else { return feats }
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
            // 找最近的 8 個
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

    private func runFloat(_ s: ORTSession, input: String, data: [Float], shape: [Int], output: String) throws -> ([Float], [Int]) {
        let out = try s.run(withInputs: [input: try Self.tensor(data, shape)], outputNames: [output], runOptions: nil)
        guard let v = out[output] else { throw VoiceError.badOutput(output) }
        let shp = try v.tensorTypeAndShapeInfo().shape.map { $0.intValue }
        return (try Self.floats(v), shp)
    }

    static func tensor(_ a: [Float], _ shape: [Int]) throws -> ORTValue {
        let data = a.withUnsafeBufferPointer { NSMutableData(bytes: $0.baseAddress, length: max(1, $0.count) * 4) }
        return try ORTValue(tensorData: data, elementType: .float, shape: shape.map { NSNumber(value: $0) })
    }

    static func tensor(_ a: [Int64], _ shape: [Int]) throws -> ORTValue {
        let data = a.withUnsafeBufferPointer { NSMutableData(bytes: $0.baseAddress, length: max(1, $0.count) * 8) }
        return try ORTValue(tensorData: data, elementType: .int64, shape: shape.map { NSNumber(value: $0) })
    }

    static func floats(_ v: ORTValue) throws -> [Float] {
        let data = try v.tensorData() as Data
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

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

    static func coarse(_ f0: [Float]) -> [Int64] {
        let melMin = 1127 * log(1 + Double(f0Min) / 700)
        let melMax = 1127 * log(1 + Double(f0Max) / 700)
        return f0.map { f in
            var mel = 1127 * log(1 + Double(f) / 700)
            if mel > 0 { mel = (mel - melMin) * 254 / (melMax - melMin) + 1 }
            mel = min(max(mel, 1), 255)
            return Int64(mel.rounded(.toNearestOrEven))
        }
    }

    /// 跟 numpy.interp 一樣的線性內插（xs 要遞增）
    static func interp(_ t: Double, _ xs: [Double], _ ys: [Double], left: Double, right: Double) -> Double {
        guard let first = xs.first, let last = xs.last else { return left }
        if t < first { return left }
        if t > last { return right }
        var lo = 0, hi = xs.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if xs[mid] <= t { lo = mid } else { hi = mid }
        }
        if xs[hi] == xs[lo] { return ys[lo] }
        let r = (t - xs[lo]) / (xs[hi] - xs[lo])
        return ys[lo] + r * (ys[hi] - ys[lo])
    }
}
