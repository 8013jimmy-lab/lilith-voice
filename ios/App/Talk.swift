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
    @Published var zh = ""           // 她那句的中文翻譯（設定開著、她講英文才有）
    /// 打字問的對話念完後，字幕再留一下（不然一念完就消失，來不及看）
    @Published var lingering = false
    @Published var level: Double = 0 // 她說話的音量 0～1，給光用
    @Published var note = ""         // 權限、錯誤之類的提示
    /// 正在把她的話換成她的聲音（手機最忙的那幾秒）：主畫面這時放慢、桌上模型先停，讓換聲快一點
    @Published var voicing = false
    /// 打字列開著。開著的時候在畫面上按，不會叫金星（不然按「送出」那一下也會被當成按住天空、放開就叫她）
    @Published var typingOpen = false

    /// 收起打字列和鍵盤
    func closeTyping() {
        typingOpen = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    /// 整段對話結束的時間（金星等一下就飛回去）
    @Published var endedAt: Date?

    /// 對話進行中（包含剛開始、還沒打招呼的那一下），耳機待命看這個決定能不能碰麥克風
    var active: Bool { phase != .idle || sessionID != nil }

    private var player: AVAudioPlayer?
    private var meter: Timer?
    private var playDone: CheckedContinuation<Void, Never>?
    private var session: Task<Void, Never>?
    private var sessionID: UUID?
    /// 整段對話共用的麥克風（只有對話在用，耳機待命那時候已經讓出來了）
    private var mic: AVAudioEngine?
    private let feed = MicFeed()
    private var recTask: SFSpeechRecognitionTask?
    private var lBest = "", lLast = Date(), lFinal = false
    private var interruptObs: NSObjectProtocol?
    /// 最近念過的句子（文字 → 什麼時候念的）。同一句 10 分鐘內不會再念第二次，
    /// 不管是什麼原因又走到念的地方（例如 App 從背景回來）
    private var spoken: [String: Date] = [:]
    /// 她這一句開始播的時間（剛開口那一下系統常會自己送耳機指令，Wake 用這個忽略）
    private(set) var lineStartedAt = Date.distantPast
    /// 她在講話（招呼或回答）
    var speaking: Bool { phase == .greeting || phase == .speaking }
    /// 播放器被系統暫停（換耳機路線之類）的時間：一陣子接不回來就算這句結束，不要卡住
    private var stalledAt: Date?
    private var routeObs: NSObjectProtocol?
    /// 最近一次聲音路線改變的原因（拔耳機時不要自己接著從喇叭念）
    private var lastRouteReason: AVAudioSession.RouteChangeReason?
    private(set) var lastRouteAt = Date.distantPast

    private let greetings = ["Mm, I'm here.", "I'm right here.", "You called me?", "Here I am."]

    /// 放開手指時呼叫
    func begin() {
        stop()
        endedAt = nil
        heard = ""; said = ""; zh = ""; note = ""; lingering = false
        let id = UUID()
        sessionID = id
        session = Task { await run(id) }
    }

    /// 字幕打字送出。正在聽你說話：當作你說的這句；沒在對話：問她一次、念出回答，不開麥克風。
    /// 她在想、在講的時候先不收（回傳 false）
    @discardableResult
    func send(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if phase == .listening, sessionID != nil {
            print("[Talk] 打字：\(t)")
            heard = t; lBest = t; lFinal = true
            return true
        }
        guard !active else { return false }
        stop()
        endedAt = nil
        heard = t; said = ""; zh = ""; note = ""; lingering = false
        let id = UUID()
        sessionID = id
        session = Task { await run(id, typed: t) }
        return true
    }

    /// Vesper 自己開口（Nudge.swift）：念完這段就結束，不打招呼、不開麥克風。
    /// 正在對話就不插嘴，回傳 false。等她念完才回來。
    /// voiced：已經換好聲的檔案（Nudge 在耳機待命還開著時先換好，App 在背景才不會在換聲那幾秒沒聲音被暫停）
    func announce(_ text: String, voiced: URL? = nil) async -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !active else { return false }
        endedAt = nil
        heard = ""; said = ""; zh = ""; note = ""; lingering = false
        let id = UUID()
        sessionID = id
        let task = Task { await run(id, announce: t, voiced: voiced) }
        session = task
        await task.value
        return true
    }

    /// why：為什麼停（她講到一半被停的話記到「速度紀錄」，方便查是誰停的）
    func stop(why: String = "主畫面（點了天空或桌面）") {
        if speaking, let p = player {
            let at = String(format: "%.1f／%.1f 秒", p.currentTime, p.duration)
            print("[Talk] 講到一半停下（\(at)）：\(why)")
            SpeedLog.add("她講到一半停下", start: Date(), "\(why)，播到 \(at)")
        }
        session?.cancel(); session = nil
        sessionID = nil
        stopListening()
        player?.stop(); player = nil
        finishPlay()
        if phase != .idle { phase = .idle; level = 0; endedAt = Date() }
        Wake.shared.talkDone()
        if !Wake.shared.wanted { Self.resumeKeepAlive() }
    }

    /// 對話結束、耳機待命關著、App 在背景（例如講到一半鎖了螢幕、或她自己開口提醒）：接回背景保持。
    /// 不然 iOS 會把 App 暫停，下次用捷徑要多等 5～8 秒才出聲，主動提醒也跟著停。
    /// 排在聲音執行緒最後面（關麥克風、改音訊模式那些做完）再回主執行緒啟動，背景保持的混音設定才不會被蓋掉
    private static func resumeKeepAlive() {
        AudioQ.later {
            Task { @MainActor in
                if KeepAlive.shared.wanted { KeepAlive.shared.start() }
            }
        }
    }

    private func run(_ id: UUID, typed: String? = nil, announce: String? = nil, voiced: URL? = nil) async {
        defer {
            if sessionID == id {
                phase = .idle
                level = 0
                endedAt = Date()
                session = nil
                sessionID = nil
                // 先把麥克風關乾淨，再交還給耳機待命（它會設好自己的音訊模式），不然回到只播放
                stopListening()
                player?.stop(); player = nil
                print("[Talk] 對話結束")
                if typed != nil || announce != nil, !said.isEmpty { linger() }
                if Wake.shared.wanted { Wake.shared.talkDone() }
                else {
                    AudioSess.useSoon(.playback, mode: .spokenAudio, options: [.duckOthers], by: "Talk 結束")
                    Self.resumeKeepAlive()
                }
            }
        }
        print("[Talk] 對話開始\(typed != nil ? "（打字）" : "")")
        // 一次只有一個在用麥克風：耳機待命先把引擎整個停掉，再由對話設音訊模式、開麥克風。
        // 這些都在聲音執行緒上照順序做，放開手指那一下畫面不會卡
        Wake.shared.pause()
        watchInterruptions()
        do { try await AudioSess.useOffMain(.playAndRecord, options: Self.talkOptions, by: "Talk 開始") }
        catch { note = "聲音開不起來：\(error.localizedDescription)" }
        if Task.isCancelled || sessionID != id { return }
        // 她自己開口（課快開始、作業快截止、訊息）：只念這段，不打招呼、不開麥克風
        if let announce {
            phase = .speaking
            said = announce
            Task { [announce] in
                let z = await ScreenWatch.translate(announce)
                if self.said == announce { self.zh = z }
            }
            if let voiced {
                do { try await play(voiced, id: id) } catch { note = "念不出來：\(error.localizedDescription)" }
            } else {
                await say(announce, cacheable: false, id: id)
            }
            return
        }
        // 打字問的：不打招呼、不開麥克風，問一次、念完就結束
        if let typed {
            _ = await answer(typed, id: id)
            return
        }
        // 鎖定螢幕時要靠開著的麥克風讓 App 不被暫停，所以一開始就開（打招呼的時候收到的聲音丟掉）
        if await askPermissions() { _ = await openMic() }
        Isla.shared.preloadSoon(background: false)
        let line = greetings.randomElement()!
        phase = .greeting
        said = line
        await say(line, cacheable: true, id: id)
        // 最多來回 6 次；你一陣子沒說話就結束
        for round in 0..<6 {
            if Task.isCancelled { return }
            phase = .listening
            heard = ""
            guard let text = await listen(firstWait: round == 0 ? 8 : 6), !text.isEmpty else { return }
            if Task.isCancelled { return }
            guard await answer(text, id: id) else { return }
        }
    }

    /// 問她、念出回答、做她要做的事。出錯回傳 false
    /// 邊收邊念：網站寫好一句就先換聲、先念，後面的邊念邊換；她要上網查時先講一句「我查一下」
    private func answer(_ text: String, id: UUID) async -> Bool {
        phase = .thinking
        zh = ""
        Isla.shared.preloadSoon(background: false)
        let q = SpeechQueue()
        // 收到整份回覆前，字幕跟著念到哪裡；收到之後字幕就是整段
        let speaker = Task { await self.speakQueue(q, id: id) { piece, filler in
            guard !q.gotReply else { return }
            if filler || q.fillerShown { self.said = piece; q.fillerShown = filler }
            else { self.said = self.said.isEmpty ? piece : SpeechQueue.join(self.said, piece) }
        } }
        do {
            let json = try await ScreenWatch.askStream(text) { ev in
                switch ev {
                case .say(let s): q.add(s)
                case .searching(let s): if q.isIdle { q.add(s, cacheable: true) }
                }
            }
            let full = (json["text"] as? String) ?? ""
            var rest = (json["rest"] as? String) ?? full
            var display = full
            // 鬧鐘、提醒、行事曆真的去做，做不成就改口，不能嘴上說好（已經念出去的收不回，就接著改口）
            if let r = await PhoneActions.run(json, reply: full) {
                note = r.note
                if let s = r.say {
                    q.dropWaiting()
                    rest = s
                    display = q.saidAny ? SpeechQueue.join(q.saidText, s) : s
                }
            }
            q.add(rest)
            q.finish()
            q.gotReply = true
            said = display
            zh = ""
            if !display.isEmpty {
                // 翻譯和念同時跑，不拖慢她開口
                Task { [display] in
                    let z = await ScreenWatch.translate(display)
                    if self.said == display { self.zh = z }
                }
            }
            await speaker.value
            await act(json)
            return true
        } catch {
            q.dropWaiting()
            q.finish()
            await speaker.value
            note = error.localizedDescription
            return false
        }
    }

    /// 一段一段念：一段換好聲就播，播的時候換下一段。onStart(那段話, 是不是「我查一下」)：開始念那段時呼叫
    private func speakQueue(_ q: SpeechQueue, id: UUID, onStart: @escaping (String, Bool) -> Void) async {
        let prep = Task {
            while let item = await q.next() {
                let (text, cacheable) = item
                guard !Task.isCancelled, self.sessionID == id else { break }
                if !(cacheable && q.saidAny) { self.phase = .speaking }
                self.voicing = true
                let url = try? await self.voice(text, cacheable: cacheable)
                self.voicing = false
                if let url { q.ready.append((text, url, cacheable)) }
                else if !cacheable { self.note = "念不出來：換聲失敗" }
            }
            q.prepDone = true
        }
        while true {
            if Task.isCancelled || sessionID != id { break }
            if !q.ready.isEmpty {
                let (text, url, filler) = q.ready.removeFirst()
                // 查完的話已經好了，「我查一下」還沒開口就不念了
                if filler && !q.ready.isEmpty { continue }
                q.markSaid(text, filler: filler)
                onStart(text, filler)
                print("[Talk] 念：「\(text.prefix(30))」")
                do { try await play(url, id: id) } catch { note = "念不出來：\(error.localizedDescription)" }
                continue
            }
            if q.prepDone { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        prep.cancel()
    }

    /// 字幕多留 12 秒；期間開始新的對話就不管它
    private func linger() {
        lingering = true
        let shown = said
        Task {
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if self.said == shown, !self.active { self.lingering = false }
        }
    }

    /// 來電、鬧鐘之類打斷：對話直接結束，不跟系統搶麥克風
    private func watchInterruptions() {
        if routeObs == nil {
            // 換耳機、耳機連上或斷線：記下原因，播放器被系統暫停時用來決定要不要接著念
            routeObs = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { n in
                let r = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                MainActor.assumeIsolated {
                    Talk.shared.lastRouteReason = r
                    Talk.shared.lastRouteAt = Date()
                }
            }
        }
        guard interruptObs == nil else { return }
        interruptObs = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let info = n.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            // App 之前被暫停過才補送的「打斷」（回到 App、解鎖時會收到），不是真的有人搶聲音：不理它
            let suspended = (info[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) == true
                || (info[AVAudioSessionInterruptionReasonKey] as? UInt) == AVAudioSession.InterruptionReason.appWasSuspended.rawValue
            MainActor.assumeIsolated {
                guard Talk.shared.active else { return }
                if suspended {
                    print("[Talk] 收到補送的打斷（App 之前被暫停過），不理")
                    return
                }
                print("[Talk] 被打斷（來電之類），結束對話")
                Talk.shared.stop(why: "被系統打斷（來電、鬧鐘、Siri 或別的 App 放聲音）")
            }
        }
    }

    // MARK: 她說話

    /// 念一句。只有還是同一段對話、沒被取消、而且最近沒念過，才會真的出聲
    private func say(_ text: String, cacheable: Bool, id: UUID) async {
        let greeting = phase == .greeting
        phase = greeting ? .greeting : .speaking
        if greeting { zh = "" }
        let now = Date()
        spoken = spoken.filter { now.timeIntervalSince($0.value) < 600 }
        if !greeting, spoken[text] != nil {
            print("[Talk] 不念：這句剛念過「\(text.prefix(30))」")
            return
        }
        do {
            voicing = true
            let url: URL
            do { url = try await voice(text, cacheable: cacheable); voicing = false }
            catch { voicing = false; throw error }
            // 換聲音要幾秒：這段時間對話被取消、或已經換成新的一段，就不要再念舊的
            guard !Task.isCancelled, sessionID == id else {
                print("[Talk] 不念：對話已經結束「\(text.prefix(30))」")
                return
            }
            if !greeting { spoken[text] = Date() }
            print("[Talk] 念：「\(text.prefix(30))」")
            try await play(url, id: id)
        } catch {
            note = "念不出來：\(error.localizedDescription)"
        }
    }

    /// 播一個聲音檔，播完（或被停）才回來
    private func play(_ url: URL, id: UUID) async throws {
        do {
            // 設模式、讀聲音檔都在聲音執行緒上做，主執行緒只負責按播放
            try await AudioSess.useOffMain(.playAndRecord, options: Self.talkOptions, by: "Talk 念話")
            let ref = try await AudioQ.run { () throws -> AudioRef<AVAudioPlayer> in
                let p = try AVAudioPlayer(contentsOf: url)
                p.isMeteringEnabled = true
                p.prepareToPlay()
                return AudioRef(p)
            }
            guard !Task.isCancelled, sessionID == id else { return }
            let p = ref.value
            p.delegate = self
            player = p
            guard p.play() else { throw NSError(domain: "Vesper", code: 1, userInfo: [NSLocalizedDescriptionKey: "播放器沒有開始"]) }
            lineStartedAt = Date()
            stalledAt = nil
            meter = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let p = self.player else { return }
                    self.keepPlaying(p)
                    p.updateMeters()
                    let db = Double(p.averagePower(forChannel: 0))   // -160～0
                    let v = max(0, min(1, (db + 42) / 36))
                    self.level = self.level * 0.6 + v * 0.4
                }
            }
            if !Task.isCancelled { await withCheckedContinuation { c in playDone = c } }
        } catch {
            meter?.invalidate(); meter = nil
            level = 0
            throw error
        }
        meter?.invalidate(); meter = nil
        level = 0
    }

    /// 打招呼的句子存起來，下次不用再換聲（換了聲音設定就重做）
    private func voice(_ text: String, cacheable: Bool) async throws -> URL {
        let s = Settings.shared
        let key = "v5|\(text)|\(s.pitch)|\(s.indexRate)|\(s.volume)|\(s.rate)"   // v5：短句換聲不再被剪掉，舊的招呼要重做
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

    /// 播放器沒播完卻停了（系統換聲音路線、切模式時會自己暫停它，而且不會通知播完）：
    /// 從停的地方接著念。拔掉耳機那種就不從喇叭接著念，直接算這句念完，對話不會卡住
    private func keepPlaying(_ p: AVAudioPlayer) {
        guard !p.isPlaying, playDone != nil else { stalledAt = nil; return }
        // 播完時 currentTime 會回到 0，那是正常結束（交給 audioPlayerDidFinishPlaying）
        guard p.currentTime > 0, p.currentTime < p.duration - 0.05 else { return }
        let at = String(format: "%.1f／%.1f 秒", p.currentTime, p.duration)
        let unplugged = lastRouteReason == .oldDeviceUnavailable && Date().timeIntervalSince(lastRouteAt) < 3
        if unplugged {
            print("[Talk] 耳機拔掉了，這句不從喇叭接著念（\(at)）")
            SpeedLog.add("她講到一半停下", start: Date(), "耳機拔掉或斷線，播到 \(at)")
            p.stop()
            finishPlay()
            return
        }
        if stalledAt == nil {
            stalledAt = Date()
            print("[Talk] 播放器被系統暫停（\(at)），接著念｜\(AudioSess.describe())")
            SpeedLog.add("她講到一半被系統暫停", start: Date(), "播到 \(at)，自動接著念")
        }
        // 一直接不回來（2 秒）：這句算了，不要整段對話卡在這裡
        if let s = stalledAt, Date().timeIntervalSince(s) > 2 {
            print("[Talk] 接不回來，這句先結束（\(at)）")
            SpeedLog.add("她講到一半停下", start: Date(), "播放器被系統停掉接不回來，播到 \(at)")
            p.stop()
            finishPlay()
            return
        }
        _ = p.play()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if !flag { SpeedLog.add("她講到一半停下", start: Date(), "聲音檔解碼失敗，沒播完") }
            self.finishPlay()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            SpeedLog.add("她講到一半停下", start: Date(), "聲音檔讀不了：\(error?.localizedDescription ?? "?")")
            self.finishPlay()
        }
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
        let speech = await Wake.speechAuthorized()
        let mic = await AVAudioApplication.requestRecordPermission()
        if !speech || !mic {
            note = "要在設定 → Vesper 打開麥克風和語音辨識，她才聽得到你"
            return false
        }
        return true
    }

    /// 開麥克風辨識（台灣中文）。講完停 1.3 秒就送出；一開始 firstWait 秒都沒聲音就回 nil
    /// 麥克風整段對話只開一次、一直開著（念話的時候收到的聲音直接丟掉），
    /// 不再每一輪關掉又重開：一直重開麥克風就是第三輪以後打不開的原因
    private func listen(firstWait: Double) async -> String? {
        guard await askPermissions(), let rec = SFSpeechRecognizer(locale: Locale(identifier: "zh-TW")), rec.isAvailable else { return nil }
        player = nil
        guard await openMic() else { return nil }
        // 剛念完的尾音不要收進去
        try? await Task.sleep(nanoseconds: 200_000_000)
        if Task.isCancelled { return nil }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        feed.set(req)
        print("[Talk] 開始聽（麥克風 \(mic?.isRunning == true ? "開著" : "沒開")）")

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
            // 換耳機、被打斷之類讓麥克風停了：重開一次，聽到的話接著用新的
            if mic?.isRunning != true {
                print("[Talk] 聽的時候麥克風停了，重開")
                feed.set(nil)
                guard await openMic() else { break }
                feed.set(req)
            }
        }
        let best = lBest
        feed.set(nil)
        recTask?.cancel(); recTask = nil
        req.endAudio()
        print("[Talk] 聽完：\(best.isEmpty ? "（沒聽到）" : best)")
        return best.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 開麥克風（已經開著就不動）。失敗最多再試兩次，每次都換新的引擎。
    /// 開引擎會讓執行緒停一下，所以真正開的那段在聲音執行緒上做，畫面不卡
    private func openMic() async -> Bool {
        if let e = mic, e.isRunning { return true }
        var last: Error?
        let feed = self.feed
        for attempt in 0..<3 {
            if Task.isCancelled { return false }
            closeMic()
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
                try? await AudioSess.useOffMain(.playAndRecord, options: Self.talkOptions, by: "Talk 重開麥克風")
            }
            do {
                guard let ref = try await AudioQ.run({ try Self.startMic(feed, attempt: attempt) }) else { continue }
                // 等的這段時間對話被結束了：這個麥克風不要了
                if Task.isCancelled {
                    AudioQ.later { Self.stopEngine(ref.value) }
                    return false
                }
                mic = ref.value
                return true
            } catch {
                last = error
            }
        }
        note = last.map { "麥克風打不開：\($0.localizedDescription)" } ?? "麥克風還沒準備好，再叫她一次試試"
        return false
    }

    /// 在聲音執行緒上開一次麥克風。格式還沒好回傳 nil，打不開就丟錯
    nonisolated private static func startMic(_ feed: MicFeed, attempt: Int) throws -> AudioRef<AVAudioEngine>? {
        let e = AVAudioEngine()
        let input = e.inputNode
        let fmt = input.outputFormat(forBus: 0)
        // 格式是 0 Hz（硬體還沒切好）時裝上去 App 會直接關掉，一定要先檢查
        guard usable(input, fmt) else {
            print("[Talk] 第 \(attempt + 1) 次：麥克風格式還沒好（\(fmt.sampleRate) Hz）")
            return nil
        }
        input.removeTap(onBus: 0)
        tap(input, fmt, feed)
        e.prepare()
        do {
            try e.start()
        } catch {
            input.removeTap(onBus: 0)
            print("[Talk] 第 \(attempt + 1) 次麥克風打不開：\((error as NSError).code) \(error.localizedDescription)｜\(AudioSess.describe())")
            throw error
        }
        print("[Talk] 麥克風開了（第 \(attempt + 1) 次，\(Int(fmt.sampleRate)) Hz）\(AudioSess.describe())")
        return AudioRef(e)
    }

    nonisolated private static func stopEngine(_ e: AVAudioEngine) {
        if e.isRunning { e.stop() }
        e.inputNode.removeTap(onBus: 0)
    }

    /// 關麥克風：停引擎排到聲音執行緒上做（停引擎也會卡一下畫面）
    private func closeMic() {
        feed.set(nil)
        if let e = mic {
            let ref = AudioRef(e)
            AudioQ.later { Self.stopEngine(ref.value) }
            print("[Talk] 麥克風關了")
        }
        mic = nil
    }

    nonisolated private static func usable(_ input: AVAudioInputNode, _ fmt: AVAudioFormat) -> Bool {
        let hw = input.inputFormat(forBus: 0)
        return fmt.sampleRate > 0 && fmt.channelCount > 0 && hw.sampleRate == fmt.sampleRate && hw.channelCount > 0
    }

    /// 對話用的音訊模式：整段對話只設這一次，中途不切換
    /// 耳機待命開著時用耳機的麥克風（藍牙耳機會切成通話音質）
    private static var talkOptions: AVAudioSession.CategoryOptions {
        var o: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .duckOthers, .allowBluetoothA2DP]
        if Wake.shared.wanted { o.insert(.allowBluetooth) }
        return o
    }

    // 這兩個回呼在聲音／辨識的執行緒上跑，不能綁在主執行緒
    nonisolated private static func tap(_ input: AVAudioInputNode, _ fmt: AVAudioFormat, _ feed: MicFeed) {
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in feed.append(buf) }
    }

    nonisolated private static func recognize(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ onText: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { result, error in
            onText(result?.bestTranscription.formattedString, result?.isFinal ?? (error != nil))
        }
    }

    private func stopListening() {
        recTask?.cancel(); recTask = nil
        closeMic()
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
            // 鎖定或在背景時 iOS 不讓 App 打開別的 App（YouTube Music 開不起來），改發一則通知，點一下就播
            let active = UIApplication.shared.applicationState == .active
            let ok = active ? await UIApplication.shared.open(url) : false
            if !ok {
                let first = (json["actions"] as? [[String: Any]])?.first
                let kind = first?["kind"] as? String ?? action
                let title = (json["title"] as? String) ?? (first?["title"] as? String) ?? ""
                OpenLater.post(url, title: title, music: kind == "music")
            }
        }
    }
}

/// 麥克風的聲音送到哪一段辨識：在聲音執行緒上跑，所以用鎖保護；沒在聽的時候直接丟掉
nonisolated final class MicFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var req: SFSpeechAudioBufferRecognitionRequest?

    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); req = r; lock.unlock()
    }

    func append(_ buf: AVAudioPCMBuffer) {
        lock.lock(); let r = req; lock.unlock()
        r?.append(buf)
    }
}

/// 切音訊模式、開關聲音引擎都會讓主執行緒停一下（常常 0.1～0.5 秒，畫面就卡住）。
/// 這些事都排到這條專用的聲音執行緒上一個接一個做，主執行緒只等結果、畫面照常動
nonisolated enum AudioQ {
    static let queue = DispatchQueue(label: "vesper.audio", qos: .userInitiated)

    /// 在聲音執行緒上做完，把結果帶回來
    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            queue.async { c.resume(with: Result(catching: work)) }
        }
    }

    /// 排到聲音執行緒上做，不等
    static func later(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }
}

/// 把聲音引擎、播放器交給聲音執行緒用（同一時間只有一邊在碰它）
nonisolated final class AudioRef<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// 所有改音訊模式的地方都走這裡：一樣的設定就不重設（重設會讓正在跑的引擎停掉），每一步都印 [Session]
@MainActor
enum AudioSess {
    /// 在主執行緒上直接設（會卡一下畫面，只給不在意的地方用）
    static func use(_ cat: AVAudioSession.Category, mode: AVAudioSession.Mode = .default,
                    options: AVAudioSession.CategoryOptions, by who: String) throws {
        try apply(cat, mode: mode, options: options, by: who)
    }

    /// 在聲音執行緒上設，等它設好（主執行緒不卡）
    static func useOffMain(_ cat: AVAudioSession.Category, mode: AVAudioSession.Mode = .default,
                           options: AVAudioSession.CategoryOptions, by who: String) async throws {
        try await AudioQ.run { try apply(cat, mode: mode, options: options, by: who) }
    }

    /// 排到聲音執行緒上設，不等
    static func useSoon(_ cat: AVAudioSession.Category, mode: AVAudioSession.Mode = .default,
                        options: AVAudioSession.CategoryOptions, by who: String) {
        AudioQ.later { try? apply(cat, mode: mode, options: options, by: who) }
    }

    nonisolated static func apply(_ cat: AVAudioSession.Category, mode: AVAudioSession.Mode,
                                  options: AVAudioSession.CategoryOptions, by who: String) throws {
        let s = AVAudioSession.sharedInstance()
        // 只差在「跟別的聲音混著放／壓低別的聲音」時不重設：重設會讓聲音硬體重開，
        // 背景音樂（包括 App 自己的）會整個斷 0.5 秒（錄影看到她每次打招呼前都斷一下）
        let loose: AVAudioSession.CategoryOptions = [.mixWithOthers, .duckOthers]
        // 只有對話這樣放寬；耳機待命要照它自己的設定（不然待命時會一直壓低你的音樂）
        let sameEnough = s.category == cat && s.mode == mode
            && (s.categoryOptions == options
                || (who.hasPrefix("Talk") && s.categoryOptions.subtracting(loose) == options.subtracting(loose)))
        if !sameEnough {
            do {
                try s.setCategory(cat, mode: mode, options: options)
                print("[Session] \(who)：設成 \(name(cat)) 選項 \(options.rawValue)")
            } catch {
                print("[Session] \(who)：設 \(name(cat)) 失敗 \((error as NSError).code) \(error.localizedDescription)")
                throw error
            }
        }
        do { try s.setActive(true) } catch {
            print("[Session] \(who)：啟用失敗 \((error as NSError).code) \(error.localizedDescription)")
            throw error
        }
    }

    /// 目前的模式和聲音走哪裡（印 log 用）
    nonisolated static func describe() -> String {
        let s = AVAudioSession.sharedInstance()
        let ins = s.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let outs = s.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return "［\(name(s.category)) 選項 \(s.categoryOptions.rawValue)、輸入 \(ins.isEmpty ? "無" : ins)、輸出 \(outs)、\(Int(s.sampleRate)) Hz］"
    }

    nonisolated private static func name(_ c: AVAudioSession.Category) -> String {
        c.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
    }
}

/// 邊收邊念的排隊：網站送來的句子 → 換好聲的聲音檔 → 依序播
@MainActor
final class SpeechQueue {
    private var waiting: [(String, Bool)] = []   // 還沒換聲的（文字, 能不能存起來）
    private var closed = false
    var ready: [(String, URL, Bool)] = []        // 換好聲、等著播的（文字, 檔案, 是不是「我查一下」）
    var prepDone = false
    private(set) var saidText = ""               // 已經開口念的（不含「我查一下」）
    var saidAny: Bool { !saidText.isEmpty }
    var fillerShown = false                      // 字幕現在是「我查一下」
    var gotReply = false                         // 整份回覆收到了

    /// 還沒開始念、也沒有在等的句子：這時候才需要先講「我查一下」
    var isIdle: Bool { waiting.isEmpty && ready.isEmpty && !saidAny }

    func add(_ text: String, cacheable: Bool = false) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { waiting.append((t, cacheable)) }
    }
    func finish() { closed = true }
    /// 還沒換聲的都不要了（例如鬧鐘沒設成，要改口）
    func dropWaiting() { waiting.removeAll() }

    func markSaid(_ text: String, filler: Bool) {
        if !filler { saidText = saidText.isEmpty ? text : Self.join(saidText, text) }
    }

    /// 下一段要換聲的話：一般的句子有幾句就一起拿（少換幾次聲），「我查一下」單獨一段。都念完了回 nil
    func next() async -> (String, Bool)? {
        while waiting.isEmpty {
            if closed || Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let first = waiting.removeFirst()
        if first.1 { return first }
        var text = first.0
        while let n = waiting.first, !n.1 {
            text = Self.join(text, n.0)
            waiting.removeFirst()
        }
        return (text, false)
    }

    /// 英文句子中間空一格，中文直接接
    static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let head = b.first else { return a + b }
        return (last.isASCII && head.isASCII) ? a + " " + b : a + b
    }
}
