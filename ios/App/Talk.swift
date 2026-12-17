// 主畫面的對話：叫來金星、放開手指 → 她先說一句 → 開麥克風聽你講 → 問網站 → 用她的聲音回 → 再聽一下
// 需要：Info.plist 的 NSMicrophoneUsageDescription、NSSpeechRecognitionUsageDescription
// 鬧鐘、提醒、行事曆在 PhoneActions.swift，Info 另外要三個權限說明（見那個檔案最上面）
import Combine
import AVFoundation
import Speech
import SwiftUI

@MainActor
final class Talk: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = Talk()

    enum Phase: Equatable { case idle, greeting, listening, thinking, speaking }
    @Published var phase: Phase = .idle
    @Published var heard = ""        // 你說的話（邊聽邊出字）
    @Published var said = ""         // 她說的話
    @Published var level: Double = 0 // 她說話的音量 0～1，給光用
    @Published var note = ""         // 權限、錯誤之類的提示
    /// 整段對話結束的時間（金星等一下就飛回去）
    @Published var endedAt: Date?

    var active: Bool { phase != .idle }

    private var player: AVAudioPlayer?
    private var meter: Timer?
    private var playDone: CheckedContinuation<Void, Never>?
    private var session: Task<Void, Never>?
    private var sessionID: UUID?
    private var engine: AVAudioEngine?
    private var recTask: SFSpeechRecognitionTask?
    private var lBest = "", lLast = Date(), lFinal = false
    private var tapped = false

    private let greetings = ["Mm, I'm here.", "I'm right here.", "You called me?", "Hm? I'm here.", "Here I am."]

    /// 放開手指時呼叫
    func begin() {
        stop()
        endedAt = nil
        heard = ""; said = ""; note = ""
        let id = UUID()
        sessionID = id
        session = Task { await run(id) }
    }

    func stop() {
        session?.cancel(); session = nil
        sessionID = nil
        stopListening()
        player?.stop()
        finishPlay()
        if phase != .idle { phase = .idle; level = 0; endedAt = Date() }
        Wake.shared.talkDone()
    }

    private func run(_ id: UUID) async {
        defer {
            if sessionID == id {
                phase = .idle
                level = 0
                endedAt = Date()
                session = nil
                sessionID = nil
                // 耳機待命開著的話交還給它（它會設好自己的音訊模式），不然回到只播放
                if Wake.shared.wanted { Wake.shared.talkDone() }
                else { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers]) }
            }
        }
        // 耳機待命：先把麥克風讓出來
        Wake.shared.pause()
        Isla.shared.preloadSoon(background: false)
        let line = greetings.randomElement()!
        phase = .greeting
        said = line
        await say(line, cacheable: true)
        // 最多來回 6 次；你一陣子沒說話就結束
        for round in 0..<6 {
            if Task.isCancelled { return }
            phase = .listening
            heard = ""
            guard let text = await listen(firstWait: round == 0 ? 8 : 6), !text.isEmpty else { return }
            if Task.isCancelled { return }
            phase = .thinking
            Isla.shared.preloadSoon(background: false)
            do {
                let json = try await ScreenWatch.ask(text)
                var reply = (json["text"] as? String) ?? ""
                // 鬧鐘、提醒、行事曆先真的做，做不成就改口，不能嘴上說好
                if let r = await PhoneActions.run(json, reply: reply) {
                    note = r.note
                    if let s = r.say { reply = s }
                }
                said = reply
                if !reply.isEmpty { await say(reply, cacheable: false) }
                await act(json)
            } catch {
                note = error.localizedDescription
                return
            }
        }
    }

    // MARK: 她說話

    private func say(_ text: String, cacheable: Bool) async {
        phase = phase == .greeting ? .greeting : .speaking
        do {
            let url = try await voice(text, cacheable: cacheable)
            try Self.talkSession()
            let p = try AVAudioPlayer(contentsOf: url)
            p.isMeteringEnabled = true
            p.delegate = self
            player = p
            guard p.play() else { throw NSError(domain: "Vesper", code: 1, userInfo: [NSLocalizedDescriptionKey: "播放器沒有開始"]) }
            meter = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let p = self.player else { return }
                    p.updateMeters()
                    let db = Double(p.averagePower(forChannel: 0))   // -160～0
                    let v = max(0, min(1, (db + 42) / 36))
                    self.level = self.level * 0.6 + v * 0.4
                }
            }
            if !Task.isCancelled { await withCheckedContinuation { c in playDone = c } }
        } catch {
            note = "念不出來：\(error.localizedDescription)"
        }
        meter?.invalidate(); meter = nil
        level = 0
    }

    /// 打招呼的句子存起來，下次不用再換聲（換了聲音設定就重做）
    private func voice(_ text: String, cacheable: Bool) async throws -> URL {
        let s = Settings.shared
        let key = "\(text)|\(s.pitch)|\(s.indexRate)|\(s.volume)|\(s.rate)"
        var h: UInt64 = 0xcbf29ce484222325           // FNV-1a，每次開 App 都一樣
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let name = "greet-" + String(h, radix: 36) + ".wav"
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let file = dir.appendingPathComponent(name)
        if cacheable, FileManager.default.fileExists(atPath: file.path) { return file }
        let r = try await Isla.shared.speak(text)
        if cacheable { try? FileManager.default.removeItem(at: file); try? FileManager.default.copyItem(at: r.url, to: file) }
        return r.url
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finishPlay() }
    }

    private func finishPlay() {
        let c = playDone; playDone = nil
        c?.resume()
    }

    // MARK: 聽你說

    private func askPermissions() async -> Bool {
        // Info 少了說明文字時，iOS 會直接把 App 關掉；先檢查，少了就只提示
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSMicrophoneUsageDescription"] != nil, info["NSSpeechRecognitionUsageDescription"] != nil else {
            note = "Info 要加「Privacy - Microphone Usage Description」和「Privacy - Speech Recognition Usage Description」，她才聽得到你"
            return false
        }
        let speech = await Self.speechAuthorized()
        let mic = await AVAudioApplication.requestRecordPermission()
        if !speech || !mic {
            note = "要在設定 → Vesper 打開麥克風和語音辨識，她才聽得到你"
            return false
        }
        return true
    }

    // 系統在別的執行緒回呼，不能綁在主執行緒
    nonisolated private static func speechAuthorized() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in c.resume(returning: status == .authorized) }
        }
    }

    /// 開麥克風辨識（台灣中文）。講完停 1.3 秒就送出；一開始 firstWait 秒都沒聲音就回 nil
    private func listen(firstWait: Double) async -> String? {
        guard await askPermissions(), let rec = SFSpeechRecognizer(locale: Locale(identifier: "zh-TW")), rec.isAvailable else { return nil }
        do { try Self.talkSession() } catch { note = "麥克風打不開：\(error.localizedDescription)"; return nil }
        // 剛念完的聲音放掉，硬體切好再開麥克風
        player = nil
        try? await Task.sleep(nanoseconds: 250_000_000)
        if Task.isCancelled { return nil }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        // 每次都用新的 AVAudioEngine，才會拿到切換後的麥克風格式
        // 麥克風格式還是 0 Hz 的話（硬體還沒切好），重新啟動一次再試；裝上去前一定要檢查，不然 App 會直接關掉
        var engine = AVAudioEngine()
        var fmt = engine.inputNode.outputFormat(forBus: 0)
        if !Self.usable(engine.inputNode, fmt) {
            try? AVAudioSession.sharedInstance().setActive(false)
            try? Self.talkSession()
            try? await Task.sleep(nanoseconds: 300_000_000)
            engine = AVAudioEngine()
            fmt = engine.inputNode.outputFormat(forBus: 0)
        }
        guard Self.usable(engine.inputNode, fmt) else { note = "麥克風還沒準備好，再按一次天空試試"; return nil }
        // 開麥克風：失敗的話整個重來，最多試 3 次
        // （第 2 次換新引擎；第 3 次連音訊模式一起重設，耳機待命開著時由它重設）
        var started = false
        for attempt in 0..<3 {
            if Task.isCancelled { stopListening(); return nil }
            if attempt > 0 {
                stopListening()
                if attempt == 2 && Wake.shared.wanted { Wake.shared.resetForTalk() }
                try? Self.talkSession()
                try? await Task.sleep(nanoseconds: attempt == 1 ? 300_000_000 : 600_000_000)
                engine = AVAudioEngine()
                fmt = engine.inputNode.outputFormat(forBus: 0)
                guard Self.usable(engine.inputNode, fmt) else { continue }
            } else {
                stopListening()
            }
            self.engine = engine
            // 同一個麥克風只能裝一個 tap：先拿掉再裝
            engine.inputNode.removeTap(onBus: 0)
            Self.tap(engine.inputNode, fmt, req)
            tapped = true
            engine.prepare()
            do {
                try engine.start()
                started = true
                break
            } catch {
                print("[Talk] 麥克風第 \(attempt + 1) 次打不開：\((error as NSError).code) \(error.localizedDescription)")
                if attempt == 2 { note = "麥克風打不開：\(error.localizedDescription)" }
            }
        }
        guard started else {
            stopListening()
            if note.isEmpty { note = "麥克風還沒準備好，再按一次天空試試" }
            return nil
        }

        let start = Date()
        lBest = ""; lLast = Date(); lFinal = false
        recTask = Self.recognize(rec, req) { [weak self] t, isFinal in
            Task { @MainActor in
                guard let self else { return }
                if let t, t != self.lBest { self.lBest = t; self.lLast = Date(); self.heard = t }
                if isFinal { self.lFinal = true }
            }
        }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if lFinal { break }
            if lBest.isEmpty && Date().timeIntervalSince(start) > firstWait { break }
            if !lBest.isEmpty && Date().timeIntervalSince(lLast) > 1.3 { break }
            if Date().timeIntervalSince(start) > 30 { break }
        }
        let best = lBest
        stopListening()
        req.endAudio()
        return best.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func usable(_ input: AVAudioInputNode, _ fmt: AVAudioFormat) -> Bool {
        let hw = input.inputFormat(forBus: 0)
        return fmt.sampleRate > 0 && fmt.channelCount > 0 && hw.sampleRate == fmt.sampleRate && hw.channelCount > 0
    }

    /// 整段對話都用同一種音訊模式（能播也能錄），中途不切換，麥克風才不會出錯
    private static func talkSession() throws {
        let s = AVAudioSession.sharedInstance()
        if s.category != .playAndRecord {
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .duckOthers, .allowBluetoothA2DP])
        }
        try s.setActive(true)
    }

    // 這兩個回呼在聲音／辨識的執行緒上跑，不能綁在主執行緒
    nonisolated private static func tap(_ input: AVAudioInputNode, _ fmt: AVAudioFormat, _ req: SFSpeechAudioBufferRecognitionRequest) {
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in req.append(buf) }
    }

    nonisolated private static func recognize(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ onText: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { result, error in
            onText(result?.bestTranscription.formattedString, result?.isFinal ?? (error != nil))
        }
    }

    private func stopListening() {
        if let engine {
            if engine.isRunning { engine.stop() }
            if tapped { engine.inputNode.removeTap(onBus: 0) }
        }
        tapped = false
        engine = nil
        recTask?.cancel(); recTask = nil
    }

    // MARK: 她要做的事（放歌、開網頁、滑 Reels）：先念完再做

    private func act(_ json: [String: Any]) async {
        let action = json["action"] as? String ?? ""
        if action == "swipe", let cmd = json["command"] as? String, !cmd.isEmpty {
            try? await ReelMouse.shared.send(ReelSwipeIntent.normalize(cmd))
            return
        }
        let opens = ["music", "website", "open", "maps", "app", "audio"].contains(action)
        if opens, let u = json["url"] as? String, let url = URL(string: u) {
            await UIApplication.shared.open(url)
        }
    }
}
