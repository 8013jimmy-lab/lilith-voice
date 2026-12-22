// 讀寫聲音檔、轉 16kHz、整理空白
import AVFoundation
import Accelerate

enum AudioIO {
    /// 任何聲音檔（wav / mp3）→ 16kHz 單聲道 Float
    static func load16k(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inFmt = file.processingFormat
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: inBuf)
        return try resample16k(inBuf)
    }

    static func resample16k(_ inBuf: AVAudioPCMBuffer) throws -> [Float] {
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: inBuf.format, to: outFmt) else { return [] }
        let ratio = 16000 / inBuf.format.sampleRate
        let cap = AVAudioFrameCount(Double(inBuf.frameLength) * ratio + 1024)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return [] }
        var fed = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        if let err { throw err }
        let n = Int(outBuf.frameLength)
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
    }

    /// 存成 16-bit WAV
    static func writeWav(_ samples: [Float], sr: Int, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sr, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sr), channels: 1, interleaved: false)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buf)
    }

    /// 剪掉開頭結尾的空白、把太長的停頓縮短、調整音量（跟伺服器版 tidy 一樣）
    static func tidy(_ a: [Float], sr: Int, volume: Float, maxGap: Double = 0.28, edge: Double = 0.05, tail: Double = 0.15) -> [Float] {
        guard !a.isEmpty else { return a }
        let win = max(1, sr / 100)                       // 10ms 一格
        let frames = a.count / win
        var peak: Float = 0
        vDSP_maxmgv(a, 1, &peak, vDSP_Length(a.count))
        guard peak > 0, frames > 0 else { return a }
        let thr = peak * 0.02
        var loud = [Bool](repeating: false, count: frames)
        for i in 0..<frames {
            var m: Float = 0
            a.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + i * win, 1, &m, vDSP_Length(win)) }
            loud[i] = m > thr
        }
        guard let first = loud.firstIndex(of: true), var last = loud.lastIndex(of: true) else { return a }
        // 結尾的子音、鼻音（例如 me、am 的尾巴）比較小聲，用更低的門檻往後找，免得最後一個字被剪掉
        let soft = peak * 0.005
        let hardLast = last
        while last + 1 < frames && last - hardLast < 30 {   // 最多往後多留 0.3 秒
            var m: Float = 0
            a.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + (last + 1) * win, 1, &m, vDSP_Length(win)) }
            guard m > soft else { break }
            last += 1
        }
        let edgeF = Int(edge * 100), gapF = Int(maxGap * 100), tailF = Int(tail * 100)
        var out: [Float] = []
        out.reserveCapacity(a.count)
        var i = max(0, first - edgeF)
        let end = min(frames, last + 1 + tailF)
        while i < end {
            if !loud[i] && i > first && i < last {
                var j = i
                while j < last && !loud[j] { j += 1 }
                let keep = min(j - i, gapF)
                out += a[(i * win)..<((i + keep) * win)]
                i = j
            } else {
                out += a[(i * win)..<((i + 1) * win)]
                i += 1
            }
        }
        // 音量：邊收邊念時一句一個檔，每句要一樣大聲。
        // 只量有聲音的地方（句子裡的停頓不算），統一到同一個大小，再乘上使用者設定
        var sum: Double = 0
        var n = 0
        for f in first...last where loud[f] {
            for k in (f * win)..<min(a.count, (f + 1) * win) { sum += Double(a[k] * a[k]); n += 1 }
        }
        let rms = n > 0 ? Float((sum / Double(n)).squareRoot()) : 0
        let g = rms > 0 ? min(3, max(0.25, 0.12 / rms)) * volume : volume
        // 防破音：只壓太大的那幾個點，不再整句一起調小（以前某句有一個尖的點，整句就變小聲）
        let knee: Float = 0.7, room: Float = 0.25
        let res = out.map { x -> Float in
            let y = x * g, m = abs(y)
            guard m > knee else { return y }
            return (y < 0 ? -1 : 1) * (knee + room * tanhf((m - knee) / room))
        }
        return smoothEdges(res, sr: sr)
    }

    /// 換聲前先縮短句子裡的停頓（例如逗號）：底聲是乾淨的，停頓很好認；
    /// 換聲後停頓那段會帶一點雜音，tidy 認不出來就整段留著，聽起來停很久。
    /// 頭尾的空白不動（tidy 會處理），中間超過 maxGap 的空白縮成 maxGap
    static func shortenPauses(_ a: [Float], sr: Int, maxGap: Double = 0.25) -> [Float] {
        let win = max(1, sr / 100)                       // 10ms 一格
        let frames = a.count / win
        guard frames > 2 else { return a }
        var peak: Float = 0
        vDSP_maxmgv(a, 1, &peak, vDSP_Length(a.count))
        guard peak > 0 else { return a }
        let thr = peak * 0.01
        var loud = [Bool](repeating: false, count: frames)
        for i in 0..<frames {
            var m: Float = 0
            a.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + i * win, 1, &m, vDSP_Length(win)) }
            loud[i] = m > thr
        }
        guard let first = loud.firstIndex(of: true), let last = loud.lastIndex(of: true), last > first else { return a }
        let gapF = max(1, Int(maxGap * 100))
        var out: [Float] = []
        out.reserveCapacity(a.count)
        out += a[0..<(first * win)]
        var i = first
        while i <= last {
            if !loud[i] {
                var j = i
                while j < last && !loud[j] { j += 1 }
                let n = j - i
                if n > gapF {
                    // 留前後各一半，切口在最安靜的中間
                    let h = gapF / 2
                    out += a[(i * win)..<((i + h) * win)]
                    out += a[((j - (gapF - h)) * win)..<(j * win)]
                } else {
                    out += a[(i * win)..<(j * win)]
                }
                i = j
            } else {
                out += a[(i * win)..<((i + 1) * win)]
                i += 1
            }
        }
        out += a[((last + 1) * win)..<a.count]
        return out
    }

    /// 開頭結尾不爆音：去掉直流偏移、頭尾各淡入淡出幾毫秒，前面再墊一小段無聲
    /// （聲音從 0 開始，播放器剛啟動、喇叭剛切換時也不會「啪」一聲）
    static func smoothEdges(_ a: [Float], sr: Int, fadeIn: Double = 0.012, fadeOut: Double = 0.02, lead: Double = 0.04) -> [Float] {
        guard !a.isEmpty, sr > 0 else { return a }
        var mean: Float = 0
        vDSP_meanv(a, 1, &mean, vDSP_Length(a.count))
        var neg = -mean
        var x = [Float](repeating: 0, count: a.count)
        vDSP_vsadd(a, 1, &neg, &x, 1, vDSP_Length(a.count))
        let n = x.count
        let fi = min(n / 2, max(1, Int(fadeIn * Double(sr))))
        for i in 0..<fi {
            let g = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fi))   // 0 → 1，平滑的曲線
            x[i] *= Float(g)
        }
        let fo = min(n / 2, max(1, Int(fadeOut * Double(sr))))
        for i in 0..<fo {
            let g = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fo))
            x[n - 1 - i] *= Float(g)
        }
        return [Float](repeating: 0, count: max(0, Int(lead * Double(sr)))) + x
    }
}
