// 主畫面的背景聲音：跟著天空同一份天氣，下雨有雨聲、颳風有風聲、晚上有蟲鳴、打雷跟著閃電；
// 另外可以放一首背景音樂（App 裡名叫 VesperBGM 的 m4a/mp3/wav/aac/caf 檔）。
// 天氣的聲音都是程式即時產生的，不用聲音檔。Vesper 說話、聽你講話時會自動變小聲。
import AVFoundation
import Combine
import SwiftUI

@MainActor
final class Ambience: ObservableObject {
    static let shared = Ambience()

    /// 設定頁看得到的狀態，找不到聲音時用來查原因
    @Published private(set) var status = "還沒啟動"
    private var lastError = ""
    private var testUntil: Date?

    private let engine = AVAudioEngine()
    private let bgm = AVAudioPlayerNode()
    private var state: AmbState?
    private var bgmFile: AVAudioFile?
    private var built = false, running = false, wanted = false
    /// 引擎正在聲音執行緒上開（開引擎會卡畫面，所以不在主執行緒上開）
    private var starting = false
    /// 引擎開不起來時，下次再試的時間（不要每秒都在主執行緒上重試，會卡畫面）
    private var retryAt = Date.distantPast
    /// 天氣聲和音樂都是 0：引擎先停著省電，有聲音再開
    private var idle = false
    private var lastThunder = -1
    private var last: (weather: WeatherNow, night: Double, t: Double)?
    private var fadeTask: Task<Void, Never>?

    /// App 裡的背景音樂檔（拖進 Xcode、勾 Vesper App target，名字叫 VesperBGM）
    static var bgmURL: URL? {
        for ext in ["m4a", "mp3", "wav", "aac", "caf"] {
            if let u = Bundle.main.url(forResource: "VesperBGM", withExtension: ext) { return u }
        }
        return nil
    }

    func start() {
        wanted = true
        build()
        run()
    }

    func stop() {
        wanted = false
        if running { engine.pause() }
        running = false
        refreshStatus()
    }

    /// 設定頁「試聽雨聲」：不管天氣，大雨 5 秒
    func test() {
        testUntil = Date().addingTimeInterval(5)
        start()
        if let l = last { update(weather: l.weather, night: l.night, t: l.t, talk: .idle) }
        else { update(weather: WeatherNow(), night: 0, t: 0, talk: .idle) }
    }

    func refreshStatus() {
        let s = AVAudioSession.sharedInstance()
        var parts: [String] = []
        parts.append(running && engine.isRunning ? "引擎播放中" : (idle ? "沒有聲音，引擎先停著省電" : (built ? "引擎沒在跑" : "引擎還沒建立")))
        if !lastError.isEmpty { parts.append("錯誤：" + lastError) }
        if Self.bgmURL == nil { parts.append("找不到 VesperBGM") }
        else if bgmFile == nil { parts.append("VesperBGM 讀不出來") }
        else { parts.append(bgm.isPlaying ? "音樂播放中" : "音樂沒在播") }
        let d = UserDefaults.standard
        parts.append(String(format: "天氣聲 %@ %.0f%%、音樂 %@ %.0f%%",
                            (d.object(forKey: "ambOn") as? Bool ?? true) ? "開" : "關", (d.object(forKey: "ambVolume") as? Double ?? 0.6) * 100,
                            (d.object(forKey: "bgmOn") as? Bool ?? true) ? "開" : "關", (d.object(forKey: "bgmVolume") as? Double ?? 0.35) * 100))
        if let st = state { parts.append(String(format: "雨 %.2f 風 %.2f 夜 %.2f 總音量 %.2f", st.rain, st.wind, st.night, st.master)) }
        parts.append("模式 \(s.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: ""))、手機音量 \(Int(s.outputVolume * 100))%")
        let text = parts.joined(separator: "\n")
        if text != status { status = text }
    }

    private func build() {
        guard !built else { return }
        built = true
        do { try AVAudioSession.sharedInstance().setActive(true) } catch { lastError = "啟用聲音：\(error.localizedDescription)" }
        let hw = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let rate = hw > 0 ? hw : 44100
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        let st = AmbState(sr: rate)
        state = st
        let src = Self.makeSource(st, fmt)
        engine.attach(src)
        engine.connect(src, to: engine.mainMixerNode, format: fmt)
        engine.attach(bgm)
        if let u = Self.bgmURL, let f = try? AVAudioFile(forReading: u) {
            bgmFile = f
            engine.connect(bgm, to: engine.mainMixerNode, format: f.processingFormat)
        }
        bgm.volume = 0
        // 換聲音模式（她開始說話、聽你講）時系統會停掉引擎，這裡接回來
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.running = false
                self?.run()
            }
        }
        // 來電、別的 App 搶走聲音之後接回來
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.running = false
                self?.run()
            }
        }
    }

    private func run() {
        defer { refreshStatus() }
        guard wanted, built, state != nil, !idle, !starting else { return }
        if running && engine.isRunning { return }
        // 她開始說話、聽你講時會換聲音模式，系統停掉這個引擎、這裡馬上重開。
        // 開引擎會讓執行緒停一下，放在聲音執行緒上開，放開手指那一下畫面才不會卡
        starting = true
        // 從 0 開始，開好再慢慢放大（直接全音量開始會啪一聲）
        fadeTask?.cancel()
        engine.mainMixerNode.outputVolume = 0
        let ref = AudioRef(engine)
        Task { @MainActor in
            do {
                try await AudioQ.run {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    ref.value.prepare()
                    try ref.value.start()
                }
            } catch {
                starting = false
                lastError = "引擎：\(error.localizedDescription)"
                print("[Session] 背景聲音引擎開不起來：\((error as NSError).code)｜\(AudioSess.describe())")
                running = false
                retryAt = Date().addingTimeInterval(5)
                print("[Vesper] 背景聲音開不起來，5 秒後再試：\(error.localizedDescription)")
                refreshStatus()
                return
            }
            starting = false
            // 開的這段時間被關掉了（離開畫面、聲音都調成 0）：再停回去
            guard wanted, !idle else {
                AudioQ.later { ref.value.pause() }
                refreshStatus()
                return
            }
            started()
            refreshStatus()
        }
    }

    /// 引擎開好了：接著放音樂
    private func started() {
        retryAt = .distantPast
        lastError = ""
        running = true
        if let f = bgmFile {
            if !bgm.isPlaying {
                bgm.stop()
                for _ in 0..<200 { bgm.scheduleFile(f, at: nil) }   // 排 200 次＝一直重複
            }
            bgm.play()
        }
        fadeIn()
    }

    /// 0.4 秒內從無聲慢慢放大
    private func fadeIn() {
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            for i in 1...20 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard let self, !Task.isCancelled else { return }
                let x = Float(i) / 20
                self.engine.mainMixerNode.outputVolume = x * x
            }
        }
    }

    /// 主畫面每秒叫一次；她說話或聽你講的時候也會叫
    func update(weather w: WeatherNow, night: Double, t: Double, talk: Talk.Phase) {
        last = (w, night, t)
        defer { refreshStatus() }
        let testing = (testUntil ?? .distantPast) > Date()
        let d = UserDefaults.standard
        let on = d.object(forKey: "ambOn") as? Bool ?? true
        let vol = d.object(forKey: "ambVolume") as? Double ?? 0.6
        let bOn = d.object(forKey: "bgmOn") as? Bool ?? true
        let bVol = d.object(forKey: "bgmVolume") as? Double ?? 0.35
        // 天氣聲、音樂都關掉（或音量 0）：引擎停著，不用一直算聲音
        let silent = !testing && !(on && vol > 0) && !(bOn && bVol > 0 && bgmFile != nil)
        if silent {
            if running { engine.pause(); running = false; print("[Vesper] 背景聲音都是 0，引擎先停著") }
            idle = true
        } else {
            idle = false
            if wanted && !(running && engine.isRunning) && Date() >= retryAt { running = false; run() }
        }
        guard let st = state else { return }
        let duck: Double
        switch talk {
        case .idle: duck = 1
        case .listening, .thinking: duck = 0.1      // 麥克風開著，盡量安靜
        case .greeting, .speaking: duck = 0.3
        }
        st.rain = Float(testing ? 1 : w.rain)
        st.wind = Float(max(0.08, w.windiness, w.rain * 0.3, w.thunder ? 0.4 : 0))
        st.night = Float(night)
        st.master = Float(testing ? 0.8 : (on ? vol * duck : 0))
        bgm.volume = Float(bOn ? bVol * duck : 0)
        // 雷聲：跟畫面上的閃電同一組時間，閃完 1～4 秒才傳過來
        if w.thunder {
            let k = Int(t / 9)
            if k != lastThunder, hash01(k, 51) > 0.35 {
                let s = Double(k) * 9 + hash01(k, 52) * 6 + 1.2 + hash01(k, 53) * 2.5
                if t >= s { lastThunder = k; st.thunderCount += 1 }
            }
        }
    }

    /// 戶外場景：篝火的劈啪聲、湖水拍岸聲（0～1）；回到房間設回 0
    func setPlace(fire: Double, water: Double) {
        guard let st = state else { return }
        st.fire = Float(fire)
        st.water = Float(water)
    }

    func talkChanged(_ phase: Talk.Phase) {
        if let l = last { update(weather: l.weather, night: l.night, t: l.t, talk: phase) }
    }

    // 聲音執行緒會呼叫這個區塊，不能綁在主執行緒
    nonisolated private static func makeSource(_ st: AmbState, _ fmt: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: fmt) { _, _, frames, list -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(list)
            guard let first = abl.first, let data = first.mData else { return noErr }
            st.render(data.assumingMemoryBound(to: Float.self), Int(frames))
            return noErr
        }
    }
}

/// 即時產生的天氣聲。目標音量由主執行緒寫，聲音執行緒慢慢滑過去。
nonisolated final class AmbState: @unchecked Sendable {
    var rain: Float = 0, wind: Float = 0, night: Float = 0, master: Float = 0
    var fire: Float = 0, water: Float = 0
    var thunderCount = 0

    private let sr: Float
    private var gRain: Float = 0, gWind: Float = 0, gNight: Float = 0, gMaster: Float = 0
    private var seed: UInt32 = 0x9E3779B9
    private var rainLP: Float = 0, rainLow: Float = 0
    private var drop: Float = 0, dropPh: Float = 0, dropStep: Float = 0
    private var windLP: Float = 0, windLP2: Float = 0, gustT: Double = 0
    private var crT: Double = 0, crPh1: Float = 0, crPh2: Float = 0
    private var thEnv: Float = 0, thLP: Float = 0, thLP2: Float = 0, thSeen = 0
    private var gFire: Float = 0, gWater: Float = 0
    private var fireLP: Float = 0, fireLP2: Float = 0, pop: Float = 0, popHP: Float = 0, popPrev: Float = 0
    private var waveT: Double = 0, waterLP: Float = 0, waterLow: Float = 0, plip: Float = 0, plipPh: Float = 0, plipStep: Float = 0

    init(sr: Double) { self.sr = Float(sr) }

    @inline(__always) private func white() -> Float {
        seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
        return Float(seed) / Float(UInt32.max) * 2 - 1
    }

    func render(_ out: UnsafeMutablePointer<Float>, _ n: Int) {
        let glide = 1 / (sr * 0.8)
        let twoPi = Float.pi * 2
        let dt = 1 / Double(sr)
        let thDecay = powf(0.001, 1 / (sr * 5))           // 雷聲 5 秒散掉
        if thunderCount != thSeen { thSeen = thunderCount; thEnv = 1 }
        // 總音量是 0 而且已經滑到 0：整段直接是無聲，不用一個一個算（只開音樂、天氣聲關掉時）
        if master == 0 && gMaster < 0.00001 {
            gMaster = 0
            out.update(repeating: 0, count: n)
            return
        }
        for i in 0..<n {
            gRain += (rain - gRain) * glide
            gWind += (wind - gWind) * glide
            gNight += (night - gNight) * glide
            gMaster += (master - gMaster) * glide * 4
            gFire += (fire - gFire) * glide
            gWater += (water - gWater) * glide

            // 雨：去掉低頻的沙沙聲，加上偶爾打在窗上的水滴（沒下雨就不算）
            var s: Float = 0
            if gRain > 0.0002 || rain > 0 {
                let w = white()
                rainLP += (w - rainLP) * 0.45
                rainLow += (rainLP - rainLow) * 0.03
                s = (rainLP - rainLow) * 0.32 * gRain
            }
            if gRain > 0.0002, (white() + 1) * 0.5 < 0.00022 * gRain {
                drop = 0.6 + 0.4 * (white() + 1) * 0.5
                dropStep = twoPi * (1800 + 1600 * (white() + 1) * 0.5) / sr
            }
            if drop > 0.0005 {
                dropPh += dropStep
                if dropPh > twoPi { dropPh -= twoPi }
                s += sinf(dropPh) * drop * 0.06 * gRain
                drop *= 0.9984
            }

            // 風：慢慢起伏的低沉呼呼聲
            gustT += dt
            let gust = Float(0.55 + 0.45 * sin(gustT * 0.7) * sin(gustT * 0.26 + 1))
            let c = 0.003 + 0.018 * gust * gWind
            windLP += (white() - windLP) * c
            windLP2 += (windLP - windLP2) * c
            s += windLP2 * 9 * gWind * (0.35 + 0.65 * gust)

            // 晚上的蟲鳴（下雨就不叫）
            if gNight > 0.01 {
                crT += dt
                let bugs = gNight * max(0, 1 - gRain * 1.5) * 0.022
                let t1 = crT.truncatingRemainder(dividingBy: 0.9)
                if t1 < 0.3 {
                    let p = Float((t1 * 26).truncatingRemainder(dividingBy: 1))
                    crPh1 += twoPi * 4800 / sr
                    if crPh1 > twoPi { crPh1 -= twoPi }
                    s += sinf(crPh1) * powf(sinf(Float.pi * p), 2) * bugs
                }
                let t2 = (crT * 1.13 + 0.4).truncatingRemainder(dividingBy: 1.3)
                if t2 < 0.25 {
                    let p = Float((t2 * 22).truncatingRemainder(dividingBy: 1))
                    crPh2 += twoPi * 4250 / sr
                    if crPh2 > twoPi { crPh2 -= twoPi }
                    s += sinf(crPh2) * powf(sinf(Float.pi * p), 2) * bugs * 0.7
                }
            }

            // 雷：一聲裂響後低低地轟隆
            if thEnv > 0.0005 {
                let tw = white()
                thLP += (tw - thLP) * 0.006
                thLP2 += (thLP - thLP2) * 0.02
                let crack = tw * powf(thEnv, 14) * 0.35
                s += (thLP2 * 70 * thEnv + crack)
                thEnv *= thDecay
            }

            // 篝火：低低的呼呼聲，加上一下一下的劈啪
            if gFire > 0.001 {
                fireLP += (white() - fireLP) * 0.02
                fireLP2 += (fireLP - fireLP2) * 0.05
                s += fireLP2 * 2.2 * gFire
                if (white() + 1) * 0.5 < 0.0007 * gFire * (1 - 0.6 * gRain) {
                    pop = 0.5 + 0.5 * (white() + 1) * 0.5
                }
                if pop > 0.001 {
                    let n = white()
                    popHP = 0.6 * (popHP + n - popPrev)
                    popPrev = n
                    s += popHP * pop * 0.5 * gFire
                    pop *= 0.992
                }
            }

            // 湖水：一波一波拍岸，偶爾小魚跳一下
            if gWater > 0.001 {
                waveT += dt
                let wave = Float(0.5 + 0.5 * sin(waveT * 2 * .pi * 0.17) * sin(waveT * 2 * .pi * 0.061 + 0.7))
                waterLP += (white() - waterLP) * 0.08
                waterLow += (waterLP - waterLow) * 0.006
                s += (waterLP - waterLow) * 0.55 * wave * wave * gWater
                if (white() + 1) * 0.5 < 0.00002 * gWater {
                    plip = 1
                    plipStep = twoPi * (650 + 500 * (white() + 1) * 0.5) / sr
                }
                if plip > 0.001 {
                    plipPh += plipStep
                    plipStep *= 1.00012
                    if plipPh > twoPi { plipPh -= twoPi }
                    s += sinf(plipPh) * plip * 0.05 * gWater
                    plip *= 0.9975
                }
            }

            out[i] = tanhf(s * gMaster)
        }
    }
}
