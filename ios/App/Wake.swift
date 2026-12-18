// 鎖定螢幕、戴著耳機也能叫 Vesper：
//   1. 按一下耳機（像暫停音樂那樣）→ 她開始聽你講；對話中再按一下就結束
//   2. 喊「Vesper」→ 平常只用很便宜的音量偵測，有人開口說一小段話才用 iPhone 內建的英文辨識確認是不是她的名字
// 需要：Xcode → Signing & Capabilities → Background Modes 勾「Audio, AirPlay, and Picture in Picture」
//       Info 的「Privacy - Microphone Usage Description」「Privacy - Speech Recognition Usage Description」（主畫面對話本來就要）
// 原理：開著的時候一直播一段無聲的聲音，App 鎖定後才不會被暫停，按耳機也才會傳給 Vesper（她會變成「正在播放」的 App）。
import Accelerate
import AVFoundation
import Combine
import MediaPlayer
import Speech
import UIKit

@MainActor
final class Wake: ObservableObject {
    static let shared = Wake()

    /// 設定頁看得到的狀態
    @Published private(set) var status = "關著"

    var pressOn: Bool { UserDefaults.standard.bool(forKey: "wakePress") }
    var nameOn: Bool { UserDefaults.standard.bool(forKey: "wakeName") }
    var wanted: Bool { pressOn || nameOn }

    private var engine: AVAudioEngine?
    private var tapped = false
    private var ear: WakeEar?
    private var paused = false          // 正在對話：麥克風讓給對話
    private var interrupted = false     // 來電、別的 App 開始放音樂：先不搶回來
    private var observing = false
    private var commandsOn = false
    private var watchdog: Timer?
    private var quietUntil = Date.distantPast
    private var lastPress = Date.distantPast
    private var foregroundAt = Date.distantPast
    /// App 在前景（看得到主畫面）：這時候聽名字用手機的麥克風，藍牙耳機才不會切成通話音質
    private(set) var front = true

    // MARK: 開關

    /// App 開起來、回到前景、設定改了的時候叫：照開關啟動或關掉
    func apply() {
        if wanted { start() } else { shutdown() }
    }

    /// 回到前景：之前被別的 App 打斷的話，這時候再接回來
    func foreground() {
        foregroundAt = Date()
        front = true
        interrupted = false
        apply()
    }

    /// 離開主畫面（鎖定、回桌面、拉下通知中心）：還沒進背景前，把聽名字換成耳機的麥克風。
    /// 進了背景才換的話，iPhone 常常不讓 App 重開麥克風
    func leaving() {
        guard front else { return }
        front = false
        guard wanted, nameOn, !paused, !interrupted, !Talk.shared.active else { return }
        print("[Wake] 離開畫面，聽名字換用耳機麥克風")
        startEngine(listen: true)
    }

    /// 開「喊名字」之前先要麥克風和語音辨識的權限
    func askPermissions() async -> Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSMicrophoneUsageDescription"] != nil, info["NSSpeechRecognitionUsageDescription"] != nil else {
            status = "Info 要先加麥克風和語音辨識的說明"
            return false
        }
        let speech = await Self.speechAuthorized()
        let mic = await AVAudioApplication.requestRecordPermission()
        if !speech || !mic { status = "要在設定 → Vesper 打開麥克風和語音辨識" }
        return speech && mic
    }

    nonisolated private static func speechAuthorized() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable s in c.resume(returning: s == .authorized) }
        }
    }

    private func start() {
        observe()
        setCommands(pressOn)
        if watchdog == nil {
            // 每 5 秒看一下：耳機拔掉、換路線之後引擎停了就重開（被別的 App 打斷時不搶）
            watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
                Task { @MainActor in Wake.shared.check() }
            }
        }
        if interrupted { status = "被別的聲音打斷，回到 App 會接回來"; return }
        startEngine(listen: !paused && nameOn)
    }

    private func shutdown() {
        watchdog?.invalidate(); watchdog = nil
        setCommands(false)
        stopEngine()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if !Talk.shared.active {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        }
        status = "關著"
    }

    private func check() {
        guard wanted, !interrupted else { return }
        // 對話中聲音和麥克風都是對話的，這裡什麼都不碰
        if paused || Talk.shared.active { return }
        if engine?.isRunning != true {
            print("[Wake] 引擎停了，重開")
            startEngine(listen: nameOn)
        }
    }

    // MARK: 對話時讓出麥克風

    /// 對話開始：自己的引擎整個停掉，聲音和麥克風全部交給對話（一次只有一個在用）。
    /// 對話開著麥克風，鎖定螢幕時 App 一樣不會被暫停
    func pause() {
        guard wanted else { return }
        paused = true
        // 放開手指就會叫到這裡：停引擎排到聲音執行緒上做，畫面才不會卡一下
        stopEngine(offMain: true)
        status = "對話中"
        print("[Wake] 讓給對話")
    }

    /// 對話結束（或被取消）：等一下確定沒有新的對話，再回去待命
    func talkDone() {
        guard wanted else { return }
        quietUntil = Date().addingTimeInterval(1.5)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Talk.shared.active, self.paused, self.wanted else { return }
            self.paused = false
            print("[Wake] 對話結束，回去待命")
            if !self.interrupted { self.startEngine(listen: self.nameOn) }
        }
    }

    // MARK: 叫她

    /// 按一下耳機。系統有時一次送兩個（toggle 加 play），或解鎖、換路線時自己送一個，
    /// 所以 1 秒內只算一次、回到前景 2 秒內的不算
    private func pressed(_ name: String) {
        let now = Date()
        guard now.timeIntervalSince(lastPress) > 1, now.timeIntervalSince(foregroundAt) > 2 else {
            print("[Wake] 耳機指令 \(name) 忽略（太接近上一次或剛回到前景）")
            return
        }
        // 她剛開口、或剛換聲音路線（耳機切到通話模式之類）時，系統常自己送一個暫停／播放過來，
        // 不是你按的：她正在講話時這種的不算，不然她會講到一半被停掉
        let t = Talk.shared
        if t.speaking, now.timeIntervalSince(t.lineStartedAt) < 1.5 || now.timeIntervalSince(t.lastRouteAt) < 2 {
            print("[Wake] 耳機指令 \(name) 忽略（她剛開口或剛換聲音路線，多半是系統自己送的）")
            SpeedLog.add("忽略耳機指令", start: now, "\(name)：她剛開口或剛換聲音路線")
            return
        }
        lastPress = now
        print("[Wake] 耳機指令 \(name)：\(t.active ? "結束對話" : "開始對話")")
        if t.active { t.stop(why: "耳機指令 \(name)（按了耳機，或耳機自己送的）") } else { t.begin() }
    }

    fileprivate func heardName() {
        guard nameOn, !paused, !Talk.shared.active, Date() > quietUntil else { return }
        print("[Wake] 聽到 Vesper")
        Talk.shared.begin()
    }

    // MARK: 聲音

    /// 只開「按耳機」：不用麥克風，用一般的播放模式（音樂音質正常）。
    /// 有開「喊名字」才要錄音模式
    private func category() -> AVAudioSession.Category { nameOn ? .playAndRecord : .playback }

    private func options() -> AVAudioSession.CategoryOptions {
        guard nameOn else { return [] }
        var o: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
        // 鎖定或在背景時用耳機的麥克風聽名字（藍牙耳機這時會切成通話音質）。
        // 開著 App 時用手機的麥克風，耳機維持正常音質，背景音樂才不會變悶
        if !front { o.insert(.allowBluetooth) }
        // 只有喊名字、沒開按耳機：不搶別的 App 的音樂
        if !pressOn { o.insert(.mixWithOthers) }
        return o
    }

    private func startEngine(listen: Bool) {
        stopEngine()
        // 對話還開著就不能動（麥克風是它的）
        guard !Talk.shared.active else { print("[Wake] 對話中，不開引擎"); return }
        do {
            try AudioSess.use(category(), options: options(), by: front ? "Wake（前景）" : "Wake（背景）")
        } catch {
            status = "聲音開不起來：\(error.localizedDescription)"
            print("[Wake] \(status)")
            return
        }
        let e = AVAudioEngine()
        let out = e.mainMixerNode.outputFormat(forBus: 0)
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: out.sampleRate > 0 ? out.sampleRate : 44100, channels: 1) else { return }
        let src = Self.silence(fmt)
        e.attach(src)
        e.connect(src, to: e.mainMixerNode, format: fmt)
        var listening = false
        if listen {
            let input = e.inputNode
            let f = input.outputFormat(forBus: 0)
            if f.sampleRate > 0, f.channelCount > 0, input.inputFormat(forBus: 0).sampleRate == f.sampleRate {
                let ear = WakeEar { Task { @MainActor in Wake.shared.heardName() } }
                self.ear = ear
                Self.tap(input, f, ear)
                tapped = true
                listening = true
            }
        }
        e.prepare()
        do { try e.start() } catch {
            if tapped { e.inputNode.removeTap(onBus: 0); tapped = false }
            ear = nil
            status = "引擎開不起來：\(error.localizedDescription)"
            print("[Wake] \(status)")
            return
        }
        engine = e
        print("[Wake] 引擎開了（\(listening ? "在聽名字" : "只放無聲")）\(AudioSess.describe())")
        nowPlaying()
        var parts: [String] = []
        if pressOn { parts.append("按耳機待命中") }
        if nameOn { parts.append(listening ? "在聽「Vesper」" : (paused ? "對話中" : "麥克風還沒準備好，等一下會再試")) }
        status = parts.joined(separator: "、")
    }

    private func stopEngine(offMain: Bool = false) {
        if let e = engine {
            let ref = AudioRef(e)
            let hadTap = tapped
            let work: @Sendable () -> Void = {
                if ref.value.isRunning { ref.value.stop() }
                if hadTap { ref.value.inputNode.removeTap(onBus: 0) }
            }
            if offMain { AudioQ.later(work) } else { work() }
            print("[Wake] 引擎停了")
        }
        tapped = false
        engine = nil
        ear?.stop()
        ear = nil
    }

    // 聲音執行緒會呼叫這些區塊，不能綁在主執行緒
    nonisolated private static func silence(_ fmt: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: fmt) { _, _, _, list -> OSStatus in
            for b in UnsafeMutableAudioBufferListPointer(list) {
                if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
            }
            return noErr
        }
    }

    nonisolated private static func tap(_ input: AVAudioInputNode, _ fmt: AVAudioFormat, _ ear: WakeEar) {
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { buf, _ in ear.feed(buf) }
    }

    /// 鎖定畫面上顯示「Vesper」，按耳機才會傳到這個 App
    private func nowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Vesper",
            MPMediaItemPropertyArtist: pressOn ? "按一下耳機叫她" : "喊 Vesper 叫她",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
    }

    private func setCommands(_ on: Bool) {
        let c = MPRemoteCommandCenter.shared()
        let cmds = [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand]
        if on && !commandsOn {
            for cmd in cmds {
                cmd.isEnabled = true
                let name = cmd === c.playCommand ? "play" : (cmd === c.pauseCommand ? "pause" : "toggle")
                _ = cmd.addTarget { _ in
                    Task { @MainActor in Wake.shared.pressed(name) }
                    return .success
                }
            }
            commandsOn = true
        } else if !on && commandsOn {
            for cmd in cmds { cmd.removeTarget(nil); cmd.isEnabled = false }
            commandsOn = false
        }
    }

    private func observe() {
        guard !observing else { return }
        observing = true
        // 來電、鬧鐘、別的 App 開始放音樂
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let opts = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            let began = type == .began, resume = opts.contains(.shouldResume)
            MainActor.assumeIsolated { Wake.shared.interruption(began: began, resume: resume) }
        }
    }

    private func interruption(began: Bool, resume: Bool) {
        guard wanted else { return }
        print("[Wake] 打斷\(began ? "開始" : "結束")")
        if began {
            // 先放手（對話中被打斷的話，對話自己會結束）
            interrupted = true
            stopEngine()
            status = "被別的聲音打斷，回到 App 會接回來"
        } else if resume || interrupted {
            // 電話講完之類：系統說可以接回來
            interrupted = false
            if !Talk.shared.active { paused = false; startEngine(listen: nameOn) }
        }
    }
}

// MARK: - 聽名字

/// 在聲音執行緒上跑：先算每一小段的音量（很便宜），有人在安靜之後開口說一小段話，
/// 才把那一段（最多 1.8 秒）交給 iPhone 內建的英文辨識，看有沒有「Vesper」
nonisolated final class WakeEar: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let onName: @Sendable () -> Void
    private let rec: SFSpeechRecognizer?
    private let queue = OperationQueue()

    private var floor: Float = 0.003        // 背景噪音的音量
    private var quiet: Double = 1           // 已經安靜多久（秒）
    private var quietBefore: Double = 0     // 這次開口前安靜了多久
    private var voiced: Double = 0          // 連續有聲音多久
    private var inSeg = false
    private var segLen: Double = 0
    private var silence: Double = 0
    private var preroll: [AVAudioPCMBuffer] = []
    private var prerollLen: Double = 0
    private var req: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var busy = false
    private var fired = false
    private var stopped = false

    init(onName: @escaping @Sendable () -> Void) {
        self.onName = onName
        let r = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        queue.maxConcurrentOperationCount = 1
        r?.queue = queue
        rec = r
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        task?.cancel(); task = nil
        req = nil
        preroll = []
    }

    func feed(_ buf: AVAudioPCMBuffer) {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0, buf.format.sampleRate > 0 else { return }
        let n = Int(buf.frameLength)
        var rms: Float = 0
        vDSP_rmsqv(ch, 1, &rms, vDSP_Length(n))
        let dt = Double(n) / buf.format.sampleRate

        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        // 背景噪音：變小很快跟上，變大慢慢跟（一直有人講話也不會被當成噪音）
        if rms < floor { floor += (rms - floor) * 0.3 } else { floor += (rms - floor) * Float(min(1, dt * 0.05)) }
        let loud = rms > max(floor * 3, 0.006)
        if loud {
            if voiced == 0 { quietBefore = quiet }
            voiced += dt
            quiet = 0
        } else {
            voiced = 0
            quiet += dt
        }

        if inSeg {
            if let c = Self.copy(buf) { req?.append(c) }
            segLen += dt
            silence = loud ? 0 : silence + dt
            if silence >= 0.45 || segLen >= 1.8 { endSegment() }
            return
        }

        // 還沒開口：留最近 0.35 秒，開口時把字頭一起送去辨識
        if let c = Self.copy(buf) {
            preroll.append(c)
            prerollLen += dt
            while prerollLen > 0.35, preroll.count > 1 {
                let f = preroll.removeFirst()
                prerollLen -= Double(f.frameLength) / f.format.sampleRate
            }
        }
        // 安靜半秒以上之後開口 0.08 秒：可能是在叫她（一直講話的中間不檢查，省電）
        if voiced >= 0.08, quietBefore >= 0.5, !busy, let rec, rec.isAvailable {
            startSegment(rec)
        }
    }

    private func startSegment(_ rec: SFSpeechRecognizer) {
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        r.contextualStrings = ["Vesper"]
        r.taskHint = .search
        if rec.supportsOnDeviceRecognition { r.requiresOnDeviceRecognition = true }
        for b in preroll { r.append(b) }
        segLen = prerollLen
        preroll = []
        prerollLen = 0
        silence = 0
        inSeg = true
        busy = true
        fired = false
        quietBefore = 0
        req = r
        task = rec.recognitionTask(with: r) { [weak self] result, error in
            guard let self else { return }
            let text = result?.bestTranscription.formattedString ?? ""
            let done = (result?.isFinal ?? false) || error != nil
            self.result(text, done: done)
        }
        // 最多等 4 秒，辨識沒回來就放棄這段
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in self?.timeout(r) }
    }

    private func endSegment() {
        inSeg = false
        req?.endAudio()
    }

    private func result(_ text: String, done: Bool) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        var call = false
        if !fired, Self.isName(text) {
            fired = true
            call = true
            task?.cancel()
            if inSeg { inSeg = false; req?.endAudio() }
        }
        if done || call {
            busy = false
            task = nil
            req = nil
        }
        lock.unlock()
        if call { onName() }
    }

    private func timeout(_ r: SFSpeechAudioBufferRecognitionRequest) {
        lock.lock(); defer { lock.unlock() }
        guard req === r else { return }
        task?.cancel(); task = nil
        if inSeg { inSeg = false; r.endAudio() }
        req = nil
        busy = false
    }

    /// 英文辨識把 Vesper 聽成什麼都算：vesper、vespa、wesper、besper…
    static func isName(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["vesp", "wesp", "besp", "fesp", "vesbe", "vasper", "vesber"].contains { t.contains($0) }
    }

    private static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: b.audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(c.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            if let s = src[i].mData, let d = dst[i].mData {
                memcpy(d, s, Int(min(src[i].mDataByteSize, dst[i].mDataByteSize)))
            }
        }
        return c
    }
}
