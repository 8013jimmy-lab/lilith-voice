// App 畫面：設定、試聽
import AVFoundation
import SwiftUI
import UserNotifications

@main
struct IslaApp: App {
    init() {
        // 一啟動就把音訊類別設成「播放」，背景被捷徑叫起來時才比較容易被允許出聲
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        // App 開著的時候，通知也只放聲音、不跳橫幅
        UNUserNotificationCenter.current().delegate = NotifyDelegate.shared
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // 手機一解鎖（App 在背景待命也收得到）：把念完的字幕通知收掉，不讓它們整串重跳
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                               object: nil, queue: .main) { _ in MainActor.assumeIsolated { NotifySound.clearOld("解鎖") } }
    }

    var body: some Scene {
        WindowGroup { HomeView() }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("homeFacing") private var homeFacing = 250.0
    @AppStorage("homePreview") private var homePreview = false
    @AppStorage("homePreviewHour") private var homePreviewHour = 18.5
    @AppStorage("homePreviewWeather") private var homePreviewWeather = "real"
    @ObservedObject private var ambience = Ambience.shared
    @ObservedObject private var wake = Wake.shared
    @AppStorage("wakePress") private var wakePress = false
    @AppStorage("wakeName") private var wakeName = false
    @AppStorage("subZh") private var subZh = true
    @AppStorage("ambOn") private var ambOn = true
    @AppStorage("ambVolume") private var ambVolume = 0.6
    @AppStorage("bgmOn") private var bgmOn = true
    @AppStorage("bgmVolume") private var bgmVolume = 0.35
    @State private var siteURL = Settings.shared.siteURL
    @State private var password = Settings.shared.password
    @State private var volume = Double(Settings.shared.volume)
    @State private var indexRate = Double(Settings.shared.indexRate)
    @State private var rate = Double(Settings.shared.rate)
    @State private var pitch = Settings.shared.pitch
    @State private var text = "Hi, it's me. I'm running right on your phone now."
    @State private var status = "還沒試聽"
    @State private var busy = false
    @State private var player: AVAudioPlayer?
    @State private var speedLines = SpeedLog.lines

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("窗戶朝向", selection: $homeFacing) {
                        ForEach([(0.0, "北"), (45, "東北"), (90, "東"), (135, "東南"), (180, "南"), (225, "西南"), (250, "西偏南"), (270, "西"), (315, "西北")], id: \.0) { v in
                            Text(v.1).tag(v.0)
                        }
                    }
                    Toggle("預覽別的時間", isOn: $homePreview)
                    if homePreview {
                        LabeledContent(String(format: "%02d:%02d", Int(homePreviewHour), Int((homePreviewHour - floor(homePreviewHour)) * 60))) {
                            Slider(value: $homePreviewHour, in: 0...24, step: 0.25)
                        }
                    }
                    Picker("預覽天氣", selection: $homePreviewWeather) {
                        Text("台中現在").tag("real")
                        Text("晴").tag("clear")
                        Text("多雲").tag("cloudy")
                        Text("下雨").tag("rain")
                        Text("雷雨").tag("storm")
                        Text("起霧").tag("fog")
                        Text("颳風").tag("wind")
                    }
                    Toggle("天氣的聲音", isOn: $ambOn)
                    if ambOn {
                        LabeledContent("音量") { Slider(value: $ambVolume, in: 0...1) }
                    }
                    Toggle("背景音樂", isOn: $bgmOn)
                    if bgmOn {
                        LabeledContent("音量") { Slider(value: $bgmVolume, in: 0...1) }
                        if Ambience.bgmURL == nil {
                            Text("還沒放音樂檔：把檔案改名 VesperBGM（m4a 或 mp3）拖進 Xcode，勾 Vesper App").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button("試聽雨聲 5 秒") { Ambience.shared.test() }
                    Text("背景音：" + ambience.status).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .onAppear { ambience.refreshStatus() }
                } header: { Text("主畫面") } footer: {
                    Text("窗戶朝向決定太陽、月亮、金星從窗戶哪邊出現。預覽只是讓你看不同時間和天氣的樣子，關掉就回到現在的台中。")
                }
                Section {
                    Toggle("按一下耳機叫她", isOn: $wakePress)
                        .onChange(of: wakePress) { _, _ in Wake.shared.apply() }
                    Toggle("喊「Vesper」叫她", isOn: $wakeName)
                        .onChange(of: wakeName) { _, on in
                            Task {
                                if on, !(await Wake.shared.askPermissions()) { wakeName = false }
                                Wake.shared.apply()
                            }
                        }
                    Text("狀態：" + wake.status).font(.caption).foregroundStyle(.secondary)
                } header: { Text("耳機叫她（鎖定螢幕也可以）") } footer: {
                    Text("按一下耳機：像暫停音樂那樣按一下，她就開始聽；對話中再按一下就結束。開著的時候 Vesper 會變成「正在播放」的 App，所以別的 App 的音樂會停，按耳機也不會再控制別的 App。\n喊名字：安靜一下之後喊「Vesper」。麥克風會一直開著（橘點），藍牙耳機的音質會變差一點，也比較耗電。\n被電話或別的 App 的音樂打斷後，打開 Vesper 一次就會接回來。")
                }
                NudgeSection()
                Section {
                    Toggle("她講英文時加中文翻譯", isOn: $subZh)
                } header: { Text("字幕") } footer: {
                    Text("App 裡的字幕、和「Vesper 通知念」「Vesper 看著回答」回傳給「顯示結果」的文字，都會在英文下面多一行中文。她的聲音還是講英文。主畫面右下角的鍵盤可以打字跟她說話。")
                }
                Section("試聽") {
                    TextField("要她說的話", text: $text, axis: .vertical)
                    Button(busy ? "處理中…" : "▶︎ 用 Vesper 的聲音念") { Task { await speak() } }
                        .disabled(busy || text.isEmpty)
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if speedLines.isEmpty {
                        Text("還沒有紀錄：從捷徑叫她一次再回來看").font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(Array(speedLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospacedDigit())
                    }
                    HStack {
                        Button("重新整理") { speedLines = SpeedLog.lines }
                        Spacer()
                        Button("清掉", role: .destructive) { SpeedLog.clear(); speedLines = [] }
                    }.buttonStyle(.borderless)
                } header: { Text("速度紀錄") } footer: {
                    Text("最新的在最上面。每行最前面是那段開始的時間，和上一段結束差多少，就是捷徑本身花的時間。")
                }
                ScreenWatchSection()
                ReelMouseSection()
                Section("聲音") {
                    LabeledContent("音量 \(String(format: "%.2f", volume))") {
                        Slider(value: $volume, in: 0.2...1.5) { _ in Settings.shared.volume = Float(volume) }
                    }
                    LabeledContent("像她的程度 \(String(format: "%.2f", indexRate))") {
                        Slider(value: $indexRate, in: 0...1) { _ in Settings.shared.indexRate = Float(indexRate) }
                    }
                    LabeledContent("音高 \(pitch > 0 ? "+" : "")\(Int(pitch))") {
                        Slider(value: $pitch, in: -6...12, step: 1) { _ in Settings.shared.pitch = pitch }
                    }
                    LabeledContent("語速 \(Int(rate))%") {
                        Slider(value: $rate, in: -30...30, step: 5) { _ in Settings.shared.rate = Int(rate) }
                    }
                }
                Section {
                    TextField("網站網址", text: $siteURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { Settings.shared.siteURL = siteURL }
                    SecureField("網站密碼", text: $password)
                        .onSubmit { Settings.shared.password = password }
                    Button("儲存") {
                        Settings.shared.siteURL = siteURL
                        Settings.shared.password = password
                        status = "已儲存"
                    }
                } header: { Text("Aria 底聲（從你的網站取得）") } footer: {
                    Text("沒填或網站連不上時，會改用 iPhone 內建的英文語音當底聲。")
                }
            }
            .navigationTitle("設定")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                speedLines = SpeedLog.lines
            }
            .task {
                status = "載入模型中…"
                do { try await Isla.shared.warmUp(); status = "模型已載入，可以試聽" }
                catch { status = "載入失敗：\(error.localizedDescription)" }
            }
        }
    }

    private func speak() async {
        busy = true
        defer { busy = false }
        status = "處理中…"
        do {
            let r = try await Isla.shared.speak(text)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player = try AVAudioPlayer(contentsOf: r.url)
            player?.play()
            status = String(format: "%.1f 秒的聲音（%@）", r.seconds, r.timing)
        } catch {
            status = "失敗：\(error.localizedDescription)"
        }
    }
}

/// App 在前景時收到自己的通知：只播聲音
final class NotifyDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotifyDelegate()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // 她念的字幕通知：晚到超過 5 秒的（例如專注模式擋著、解鎖或回到 App 才送到）不要再出聲，免得把講過的話再念一次
        let voice = notification.request.content.threadIdentifier == "isla-voice"
        if voice, NotifySound.isLate(notification) {
            print("[Notify] 舊的字幕通知不出聲：\(notification.request.content.body.prefix(30))")
            completionHandler([])
            return
        }
        completionHandler([.sound])
    }

    /// 點了通知：是「點一下就播」那種就打開它帶的網址（YouTube Music 等）
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let s = response.notification.request.content.userInfo[OpenLater.key] as? String, let url = URL(string: s) {
            print("[Notify] 點了通知，打開 \(s)")
            // App 剛被叫醒時馬上開別的 App 有時會被擋，等一下再開
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                await UIApplication.shared.open(url)
            }
        }
        completionHandler()
    }
}

/// 鎖定／背景時要開的網址：發一則通知，點一下就打開（舊的同類通知會被新的蓋掉）
nonisolated enum OpenLater {
    static let key = "openURL"

    static func post(_ url: URL, title: String, music: Bool) {
        let c = UNMutableNotificationContent()
        c.title = "Vesper"
        let name = title.isEmpty ? "" : (music ? "《\(title)》" : title)
        c.body = music ? "點一下就播\(name)" : "點一下打開\(name)"
        c.userInfo = [key: url.absoluteString]
        c.threadIdentifier = "isla-open"
        let req = UNNotificationRequest(identifier: "isla-open", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req) { e in
            print("[Notify] 背景開不了，改發通知：\(url.absoluteString) \(e.map { "失敗 \($0)" } ?? "")")
        }
    }
}

/// 設定頁：她自己開口（Nudge.swift）
struct NudgeSection: View {
    @ObservedObject private var nudge = Nudge.shared
    @AppStorage("nudgeOn") private var on = true
    @AppStorage("nudgeLead") private var lead = 10
    @AppStorage("nudgeSpeaker") private var speaker = false
    @AppStorage("nudgeQuietFrom") private var quietFrom = 23 * 60 + 30
    @AppStorage("nudgeQuietTo") private var quietTo = 7 * 60 + 30
    @AppStorage("wakePress") private var wakePress = false
    @AppStorage("wakeName") private var wakeName = false
    @State private var upcoming: [String] = []

    var body: some View {
        Section {
            Toggle("課、作業、訊息她自己開口", isOn: $on)
            if on {
                Stepper("上課、行程前 \(lead) 分鐘", value: $lead, in: 5...30, step: 5)
                Toggle("沒戴耳機也念出來", isOn: $speaker)
                DatePicker("安靜時段從", selection: minutes($quietFrom), displayedComponents: .hourAndMinute)
                DatePicker("到", selection: minutes($quietTo), displayedComponents: .hourAndMinute)
                if !(wakePress || wakeName) {
                    Text("要先打開上面的「按一下耳機叫她」或「喊名字」，App 在背景才醒著、她才會自己開口。")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Text("最近：" + nudge.status).font(.caption).foregroundStyle(.secondary)
                Button("看看接下來會講什麼") {
                    Task {
                        // 第一次會問讀行事曆、提醒事項的權限（按允許，背景才讀得到）
                        await MorningBrief.askAccess()
                        let l = await nudge.preview()
                        upcoming = l.isEmpty ? ["接下來 30 小時沒有要講的"] : l
                    }
                }
                ForEach(Array(upcoming.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospacedDigit())
                }
            }
        } header: { Text("她自己開口") } footer: {
            Text("耳機待命開著時，她每分鐘看一下：課開始前、行事曆行程開始前、作業截止前一天晚上 8 點和截止前 3 小時，會自己用聲音說。作業看的是手機行事曆和提醒事項裡標題有「截止、作業、繳交」的。上課中、安靜時段、正在跟她聊天時不講。沒戴耳機時預設只傳一則文字通知。\n訊息：在捷徑的「自動化」選「訊息」或「郵件」，動作加「Vesper 轉告訊息」，她覺得重要才講。LINE、IG 的訊息 iOS 不讓 App 讀。")
        }
    }

    /// 一天的第幾分鐘 ⇄ DatePicker 的時間
    private func minutes(_ m: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { Nudge.cal.date(bySettingHour: m.wrappedValue / 60, minute: m.wrappedValue % 60, second: 0, of: Date()) ?? Date() },
            set: { d in
                let c = Nudge.cal.dateComponents([.hour, .minute], from: d)
                m.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }
}
