// 主畫面：窗邊的城市夜景。天空、星星、太陽、月亮、金星、雲、雨、霧都用程式畫，
// 房間、城市、樹各三張圖（白天、黃昏、晚上）照太陽高度慢慢換；時鐘顯示現在時間和台中氣溫。
// 按住窗外的天空，金星會從她真實的位置飛過來，在你手指旁慢慢轉圈；放開就開始聊天。
// 圖片放在 Assets.xcassets：VesperRoomDay/Dusk/Night、VesperCityDay/Dusk/Night、VesperTreesDay/Dusk/Night
import Combine
import SpriteKit
import SwiftUI

// MARK: - 圖片座標（原圖 853×1845）和螢幕座標的換算

struct SceneMap {
    static let imageSize = CGSize(width: 853, height: 1845)
    static let glass = CGRect(x: 238, y: 0, width: 615, height: 1574)   // 窗戶玻璃
    static let horizonY: CGFloat = 1180                                   // 地平線（仰角 0 度）
    static let topAlt: Double = 55                                        // 窗框上緣的仰角
    static let halfFOV: Double = 35                                       // 窗戶左右各看到幾度
    static let clock = CGRect(x: 94, y: 1534, width: 174, height: 64)     // 時鐘螢幕
    static let bulb = CGPoint(x: 82, y: 1185)                             // 檯燈燈泡

    let size: CGSize
    let scale: CGFloat
    let origin: CGPoint
    // 看得到天空的範圍；主畫面是窗戶，戶外場景是整片天空
    var skyRect = SceneMap.glass
    var horizon = SceneMap.horizonY
    var topAlt = SceneMap.topAlt
    var halfFOV = SceneMap.halfFOV
    var windowed = true

    init(size: CGSize) {
        self.size = size
        scale = max(size.width / Self.imageSize.width, size.height / Self.imageSize.height)
        origin = CGPoint(x: (size.width - Self.imageSize.width * scale) / 2, y: (size.height - Self.imageSize.height * scale) / 2)
    }

    /// 戶外場景用：天空一直到 skyBottom，地平線在 horizon
    init(size: CGSize, skyBottom: CGFloat, horizon: CGFloat, topAlt: Double, halfFOV: Double) {
        self.init(size: size)
        skyRect = CGRect(x: 0, y: 0, width: Self.imageSize.width, height: skyBottom)
        self.horizon = horizon
        self.topAlt = topAlt
        self.halfFOV = halfFOV
        windowed = false
    }

    func pt(_ p: CGPoint) -> CGPoint { CGPoint(x: origin.x + p.x * scale, y: origin.y + p.y * scale) }
    func rect(_ r: CGRect) -> CGRect { CGRect(x: origin.x + r.minX * scale, y: origin.y + r.minY * scale, width: r.width * scale, height: r.height * scale) }
    func image(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale) }

    var glassRect: CGRect { rect(skyRect) }

    /// 天上某個方向 → 圖片座標（可能在看得到的範圍外）
    func skyPoint(alt: Double, az: Double, facing: Double) -> CGPoint {
        var d = az - facing
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        let x = skyRect.midX + CGFloat(d / halfFOV) * skyRect.width / 2
        let y = horizon - CGFloat(alt / topAlt) * horizon
        return CGPoint(x: x, y: y)
    }

    /// 按的地方是不是窗外的天空（地平線以上）
    func isSky(_ screen: CGPoint) -> Bool {
        let p = image(screen)
        return skyRect.contains(p) && p.y < horizon + 20
    }
}

// MARK: - 金星被叫來的動作

@MainActor
final class VenusCall: ObservableObject {
    enum Phase { case home, flying, circling, resting, returning }
    var phase: Phase = .home
    var finger: CGPoint = .zero        // 螢幕座標
    var restCenter: CGPoint = .zero
    var from: CGPoint = .zero
    var start = Date()
    var angle0: Double = 0
    var current: CGPoint = .zero
    var released = false               // 還在飛就放開了：飛到放開的地方停下

    let flyTime = 3.2, returnTime = 4.0
    let radius: CGFloat = 26, lap = 7.5     // 一圈 7.5 秒

    func press(_ p: CGPoint, home: CGPoint) {
        finger = p
        if phase == .home || phase == .returning {
            from = phase == .home ? home : current
            start = Date()
            released = false
            phase = .flying
        } else if phase == .resting {
            phase = .circling
        }
    }

    func move(_ p: CGPoint) { finger = p }

    func release() {
        restCenter = finger
        if phase == .circling { phase = .resting }
        else if phase == .flying { released = true }
    }

    func goHome() {
        guard phase == .resting else { return }
        from = current
        start = Date()
        phase = .returning
    }

    /// 這一刻金星在螢幕上的位置；home = 她真實位置（看不到時是窗邊）
    func position(now: Date, home: CGPoint) -> CGPoint {
        let t = now.timeIntervalSince(start)
        func orbit(_ c: CGPoint, _ extra: Double = 0) -> CGPoint {
            let a = angle0 + (now.timeIntervalSince1970 / lap) * 2 * .pi + extra
            return CGPoint(x: c.x + radius * cos(a), y: c.y + radius * 0.8 * sin(a))
        }
        var p: CGPoint
        switch phase {
        case .home:
            p = home
        case .flying:
            let k = smooth(0, 1, t / flyTime)
            let target = orbit(released ? restCenter : finger)
            // 微微的弧線
            let mid = CGPoint(x: (from.x + target.x) / 2 + (target.y - from.y) * 0.15, y: (from.y + target.y) / 2 - abs(target.x - from.x) * 0.15)
            let a = 1 - k
            p = CGPoint(x: a * a * from.x + 2 * a * k * mid.x + k * k * target.x, y: a * a * from.y + 2 * a * k * mid.y + k * k * target.y)
            if t >= flyTime { phase = released ? .resting : .circling }
        case .circling:
            p = orbit(finger)
        case .resting:
            p = orbit(restCenter)
        case .returning:
            let k = smooth(0, 1, t / returnTime)
            p = CGPoint(x: from.x + (home.x - from.x) * k, y: from.y + (home.y - from.y) * k)
            if t >= returnTime { phase = .home }
        }
        current = p
        return p
    }

    var away: Bool { phase != .home }
}

// MARK: - 主畫面

struct HomeView: View {
    @StateObject private var talk = Talk.shared
    @StateObject private var weatherStore = WeatherStore.shared
    @StateObject private var venus = VenusCall()
    @AppStorage("homeFacing") private var facing = 250.0
    @AppStorage("homePreview") private var preview = false
    @AppStorage("homePreviewHour") private var previewHour = 18.5
    @AppStorage("homePreviewWeather") private var previewWeather = "real"
    @State private var showSettings = false
    // 桌上的小模型：按到哪裡（0 還沒、1 金星、2 模型、3 桌面、4 其他）
    @State private var touch = 0
    @State private var touchStart = Date()
    @State private var heldToy: Toy?
    @State private var place: Toy?
    @State private var show3D = false
    @State private var openAnchor = UnitPoint.center
    /// 第一個畫面出來、聲音也開了之後才是 true（之前前後台切換先不管聲音）
    @State private var launched = false
    /// 晚上換成寫實的房間（HomeReal.swift）
    @State private var realRoom = HomeFiles.ready && HomeLook.isNight()
    @State private var realBroken = false        // 圖讀不進來：這次就用原本的畫面
    private let desk = DeskScene.shared
    @Environment(\.scenePhase) private var scenePhase
    private static let launch = Date()

    private func sceneDate(_ now: Date) -> Date {
        guard preview else { return now }
        let start = Calendar.current.startOfDay(for: now)
        return start.addingTimeInterval(previewHour * 3600)
    }

    private var away: Bool { place != nil || show3D }
    /// 看不到主畫面（去戶外、3D 桌子、App 不在前景）：天空停下來不畫
    private var frozen: Bool { away || scenePhase != .active }
    /// 她在換聲、金星停著、手沒在按：畫面放慢到每秒 8 張，把手機讓給換聲
    private var slow: Bool { talk.voicing && touch == 0 && (venus.phase == .resting || venus.phase == .home) }

    var body: some View {
        ZStack {
            home
            if show3D {
                Desk3DScreen(open: { t in openPlace(t, anchor: .center) }, close: { withAnimation(.easeInOut(duration: 0.45)) { show3D = false } },
                             paused: place != nil)
                    .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .bottom)))
                    .zIndex(1)
            }
            if let t = place {
                OutdoorView(toy: t, close: { withAnimation(.easeInOut(duration: 0.5)) { place = nil } })
                    .transition(.opacity.combined(with: .scale(scale: 0.08, anchor: openAnchor)))
                    .zIndex(2)
            }
        }
    }

    private func openPlace(_ t: Toy, anchor: UnitPoint) {
        openAnchor = anchor
        if talk.active { talk.stop() }
        withAnimation(.easeInOut(duration: 0.6)) { place = t }
    }

    private var home: some View {
        ZStack {
            if realRoom {
                HomeNightView(venus: venus, away: away, openCamp: { openPlace(.camp, anchor: $0) },
                              openDesk: { withAnimation(.easeInOut(duration: 0.5)) { show3D = true } },
                              broken: { realBroken = true; realRoom = false })
                    .background(Color.black)
                    .transition(.opacity)
            } else {
                classicHome.transition(.opacity)
            }
        }
        .task {
            // 天黑、天亮的時候換過去（資料檔不在就一直用原本的）
            guard HomeFiles.ready else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let night = HomeLook.isNight() && !realBroken
                if night != realRoom, venus.phase == .home, touch == 0 {
                    withAnimation(.easeInOut(duration: 1.5)) { realRoom = night }
                }
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(14)
                    .contentShape(Rectangle())
            }
            .padding(.trailing, 6)
            // 3D 桌子上這個位置是「重置」，齒輪先藏起來
            .opacity(show3D ? 0 : 1)
            .allowsHitTesting(!show3D)
        }
        .overlay(alignment: .bottom) { TalkSubtitles(talk: talk).padding(.bottom, 110) }
        .statusBarHidden()
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onChange(of: talk.phase) { _, p in Ambience.shared.talkChanged(p) }
        .onChange(of: scenePhase) { _, p in
            guard launched else { return }
            // 先讓耳機待命把音訊模式設好，再開背景音樂：音樂開始後才換模式，會被打斷重開、啪一聲
            if p == .active { KeepAlive.shared.stop(); Wake.shared.foreground(); Ambience.shared.start(); NotifySound.clearOld() }
            else if p == .background { Ambience.shared.stop(); Isla.shared.scheduleIdleUnload(); KeepAlive.shared.start() }
            else { Ambience.shared.stop(); Isla.shared.scheduleIdleUnload() }
        }
        .onDisappear { Ambience.shared.stop() }
        .onAppear { weatherStore.start() }
        .task {
            // 先讓畫面出來，再開聲音、載聲音模型。
            // 剛從 Xcode 裝好第一次開時，音訊系統和 Core ML 都比較慢，一開就做會卡住、畫面變黑
            print("[Vesper] 主畫面出來了")
            try? await Task.sleep(nanoseconds: 700_000_000)
            launched = true
            // 她自己開口（課前、作業截止）：每 5 秒看一下，耳機待命開不開都一樣
            Nudge.shared.startTicking()
            // 耳機叫她（按一下、喊名字）：設定有開才會動。
            // 要比背景音樂先：它會換音訊模式，音樂開始後才換會被打斷重開、啪一聲
            Wake.shared.apply()
            if scenePhase == .active { Ambience.shared.start() }
            print("[Vesper] 背景聲音啟動：\(Ambience.shared.status.replacingOccurrences(of: "\n", with: "｜"))")
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            Isla.shared.preloadSoon(background: false, priority: .utility)
        }
    }

    /// 原本的像素主畫面（白天、黃昏，或寫實的資料檔不在的時候）
    private var classicHome: some View {
        GeometryReader { geo in
            let map = SceneMap(size: geo.size)
            TimelineView(.animation(minimumInterval: slow ? 1 / 8 : 1 / 30, paused: frozen)) { tl in
                let now = tl.date
                let weather = WeatherNow.preview(previewWeather, real: weatherStore.now)
                let sky = SkyState(date: sceneDate(now), weather: weather)
                let t = now.timeIntervalSince(Self.launch)
                let home = venusHome(sky, map)
                let vp = venus.position(now: now, home: home.point)
                ZStack {
                    Canvas { ctx, _ in
                        ScenePaint.sky(ctx, map: map, sky: sky, facing: facing, t: t)
                        if !venus.away && home.visible {
                            ScenePaint.venus(ctx, at: vp, warm: sky.venusWarm, level: 0, alpha: home.alpha, t: t)
                        }
                        ScenePaint.clouds(ctx, map: map, sky: sky, t: t)
                        ScenePaint.lightning(ctx, map: map, sky: sky, t: t, wholeScreen: false)
                    }
                    layer("VesperCity", sky)
                    layer("VesperTrees", sky)
                        .distortionEffect(ShaderLibrary.vesperSway(.float(t), .float(0.4 + weather.windiness * 2.4)), maxSampleOffset: CGSize(width: 4, height: 1))
                    Canvas { ctx, _ in ScenePaint.weatherFront(ctx, map: map, sky: sky, t: t) }
                    roomLayer(sky)
                    Canvas { ctx, _ in
                        ScenePaint.lamp(ctx, map: map, sky: sky, level: talk.level)
                        ScenePaint.clock(ctx, map: map, date: now, temp: weatherStore.now.temp, t: t)
                    }
                    // 桌上的小模型（SpriteKit 物理）；手勢在下面統一處理
                    SpriteView(scene: desk, isPaused: away || slow, options: [.allowsTransparency])
                        .allowsHitTesting(false)
                        .opacity(show3D ? 0 : 1)
                    Canvas { ctx, _ in
                        ScenePaint.lightning(ctx, map: map, sky: sky, t: t, wholeScreen: true)
                        if venus.away {
                            ScenePaint.venus(ctx, at: vp, warm: sky.venusWarm, level: talk.level, alpha: 1, t: t)
                        }
                    }
                }
                .onChange(of: Int(now.timeIntervalSince1970)) { _, _ in
                    // 聊完安靜 8 秒，她慢慢飛回去
                    if venus.phase == .resting, !talk.active, let e = talk.endedAt, now.timeIntervalSince(e) > 8 { venus.goHome() }
                    Ambience.shared.update(weather: weather, night: sky.wNight, t: t, talk: talk.phase)
                    desk.setLight(night: sky.wNight, dusk: sky.wDusk)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if touch == 0 {
                            touchStart = Date()
                            if talk.typingOpen {
                                // 打字列開著：這一下不叫金星、不拿模型（按「送出」時常常同時算到這裡）
                                touch = 5
                            } else if (venus.phase == .flying && !venus.released) || venus.phase == .circling {
                                touch = 1
                            } else if let toy = desk.hit(g.startLocation) {
                                touch = 2
                                heldToy = toy
                                desk.grab(toy, at: g.startLocation)
                            } else if map.isSky(g.startLocation) {
                                touch = 1
                                let sky = SkyState(date: sceneDate(Date()), weather: weatherStore.now)
                                venus.press(g.location, home: venusHome(sky, map).point)
                                if talk.active { talk.stop() }
                            } else if map.image(g.startLocation).y > 1600 {
                                touch = 3
                            } else {
                                touch = 4
                            }
                        }
                        switch touch {
                        case 1:
                            if (venus.phase == .flying && !venus.released) || venus.phase == .circling { venus.move(g.location) }
                        case 2:
                            desk.move(to: g.location)
                        default:
                            break
                        }
                    }
                    .onEnded { g in
                        let kind = touch
                        touch = 0
                        let tap = hypot(g.translation.width, g.translation.height) < 10 && Date().timeIntervalSince(touchStart) < 0.35
                        switch kind {
                        case 1:
                            guard (venus.phase == .flying && !venus.released) || venus.phase == .circling else { return }
                            venus.release()
                            talk.begin()
                        case 2:
                            if tap && !desk.lifted, let toy = heldToy {
                                desk.cancel()
                                let p = desk.screenPosition(toy) ?? g.location
                                openPlace(toy, anchor: UnitPoint(x: p.x / max(1, geo.size.width), y: p.y / max(1, geo.size.height)))
                            } else {
                                desk.release(velocity: g.velocity)
                            }
                            heldToy = nil
                        case 3:
                            if tap {
                                if talk.active { talk.stop() }
                                withAnimation(.easeInOut(duration: 0.5)) { show3D = true }
                            }
                        case 5:
                            // 點一下上面的天空＝收起打字列；之後再按天空才叫她。
                            // 下半部（打字列、送出鈕附近）點了什麼都不做
                            if tap, g.startLocation.y < geo.size.height * 0.35 { talk.closeTyping() }
                        default:
                            break
                        }
                    }
            )
        }
    }

    /// 她真實的位置（螢幕座標）；看不到的時候放在窗邊靠她那一側
    private func venusHome(_ sky: SkyState, _ map: SceneMap) -> (point: CGPoint, visible: Bool, alpha: Double) {
        let p = map.skyPoint(alt: sky.venus.alt, az: sky.venus.az, facing: facing)
        let g = map.skyRect
        let inside = g.insetBy(dx: 10, dy: 10).contains(p) && p.y < map.horizon
        let clamped = CGPoint(x: min(g.maxX - 6, max(g.minX + 6, p.x)), y: min(map.horizon, max(g.minY + 6, p.y)))
        // 白天她其實看不到，淡淡地留在那裡
        let alpha = 0.25 + 0.75 * (1 - smooth(-6, 2, sky.sun.alt))
        return (map.pt(inside ? p : clamped), inside, alpha * (1 - 0.8 * min(1, sky.weather.cloud * 0.9 + sky.weather.rain)))
    }

    private static var artCache: [String: Image] = [:]
    private func art(_ name: String) -> Image {
        if let i = Self.artCache[name] { return i }
        let i = Image(uiImage: UIImage(named: name) ?? UIImage())
        Self.artCache[name] = i
        return i
    }

    @ViewBuilder private func layer(_ base: String, _ sky: SkyState) -> some View {
        // 冬天樹和城市淡一點，夏天飽和一點
        ZStack {
            art(base + "Day").resizable().scaledToFill().opacity(1)
            art(base + "Dusk").resizable().scaledToFill().opacity(sky.wDusk + sky.wNight)
            art(base + "Night").resizable().scaledToFill().opacity(sky.wNight)
        }
        .saturation(1 + 0.08 * sky.season)
        .brightness(-0.1 * sky.weather.rain - 0.05 * max(0, sky.weather.cloud - 0.6))
    }

    @ViewBuilder private func roomLayer(_ sky: SkyState) -> some View {
        ZStack {
            art("VesperRoomDay").resizable().scaledToFill()
            art("VesperRoomDusk").resizable().scaledToFill().opacity(sky.wDusk + sky.wNight)
            art("VesperRoomNight").resizable().scaledToFill().opacity(sky.wNight)
        }
        .brightness(-0.08 * sky.weather.rain * sky.wDay)
    }
}

/// 對話字幕（主畫面和戶外場景共用）。右下角的鍵盤可以打字給她，不用開口
struct TalkSubtitles: View {
    @ObservedObject var talk: Talk
    private var typing: Bool { talk.typingOpen }
    @State private var draft = ""
    @FocusState private var focused: Bool

    /// 她在想、在講的時候先不能送（正在聽你說話時可以，打的字會當作你說的那句）
    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!talk.active || talk.phase == .listening)
    }

    var body: some View {
        VStack(spacing: 8) {
            if talk.active || talk.lingering || !talk.note.isEmpty {
                if !talk.heard.isEmpty {
                    Text(talk.heard).font(.callout).foregroundStyle(.white.opacity(0.7))
                }
                if talk.phase == .listening && talk.heard.isEmpty {
                    Text(typing ? "我在聽…（也可以打字）" : "我在聽…").font(.callout).foregroundStyle(.white.opacity(0.55))
                }
                if talk.phase == .thinking {
                    Text("嗯…").font(.callout).foregroundStyle(.white.opacity(0.55))
                }
                if !talk.said.isEmpty && (talk.phase == .speaking || talk.phase == .greeting || talk.phase == .listening || talk.lingering) {
                    Text(talk.said).font(.body).foregroundStyle(.white)
                    if !talk.zh.isEmpty {
                        Text(talk.zh).font(.callout).foregroundStyle(.white.opacity(0.8))
                    }
                }
                if !talk.note.isEmpty {
                    Text(talk.note).font(.footnote).foregroundStyle(.orange)
                }
            }
            if typing {
                HStack(spacing: 8) {
                    TextField("跟她說…", text: $draft)
                        .focused($focused)
                        .submitLabel(.send)
                        .onSubmit(send)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
                        .foregroundStyle(.white)
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(!canSend)
                    .foregroundStyle(.white.opacity(canSend ? 0.95 : 0.35))
                    Button { focused = false; talk.closeTyping() } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.system(size: 18))
                    }
                    .foregroundStyle(.white.opacity(0.6))
                }
                .shadow(radius: 0)
            } else {
                HStack {
                    Spacer()
                    Button { talk.typingOpen = true; focused = true } label: {
                        Image(systemName: "keyboard").font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.5))
                            .padding(10).contentShape(Rectangle())
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
        .shadow(color: .black.opacity(0.8), radius: 4)
        .padding(.horizontal, 28)
        .animation(.easeInOut(duration: 0.3), value: talk.phase)
    }

    /// 送出後收鍵盤（打字列留著，可以接著打）
    private func send() {
        guard canSend, talk.send(draft) else { return }
        draft = ""
        focused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// MARK: - 畫圖

enum ScenePaint {
    static func sky(_ ctx: GraphicsContext, map: SceneMap, sky: SkyState, facing: Double, t: Double) {
        let full = CGRect(origin: .zero, size: map.size)
        let g = map.glassRect
        let hor = map.pt(CGPoint(x: 0, y: map.horizon)).y
        let grad = Gradient(stops: [
            .init(color: sky.skyTop.color, location: 0),
            .init(color: sky.skyMid.color, location: 0.6),
            .init(color: sky.skyHorizon.color, location: 1),
        ])
        ctx.fill(Path(full), with: .linearGradient(grad, startPoint: CGPoint(x: 0, y: g.minY), endPoint: CGPoint(x: 0, y: hor)))

        // 星星（跟著真實的天空慢慢轉）
        if sky.starAlpha > 0.01 {
            let rad = Astro.rad, p = Astro.lat * rad
            // 1400 顆星一顆一顆畫很吃力：照大小和亮度分成幾組，每組一次畫完
            let levels = 8
            var groups = [Path](repeating: Path(), count: 3 * levels)
            for s in Astro.stars {
                let h = (sky.lst - s.ra) * rad
                let sinAlt = sin(p) * s.sinDec + cos(p) * s.cosDec * cos(h)
                guard sinAlt > 0.02 else { continue }
                let alt = asin(sinAlt) / rad
                let az = Astro.norm(atan2(-s.cosDec * sin(h), s.sinDec * cos(p) - s.cosDec * cos(h) * sin(p)) / rad)
                let ip = map.skyPoint(alt: alt, az: az, facing: facing)
                guard map.skyRect.contains(ip) else { continue }
                let sp = map.pt(ip)
                let tw = 0.65 + 0.35 * sin(t * (1.2 + hash01(s.seed, 7) * 2) + Double(s.seed))
                let a = (0.25 + 0.75 * s.mag) * tw
                let k = s.mag > 0.85 ? 2 : (s.mag > 0.4 ? 1 : 0)
                let size: CGFloat = [1.1, 1.6, 2.2][k]
                let lv = min(levels - 1, max(0, Int(a * Double(levels))))
                groups[k * levels + lv].addRect(CGRect(x: sp.x - size / 2, y: sp.y - size / 2, width: size, height: size))
            }
            for (i, path) in groups.enumerated() where !path.isEmpty {
                let a = (Double(i % levels) + 0.5) / Double(levels)
                ctx.fill(path, with: .color(.white.opacity(sky.starAlpha * a)))
            }
        }

        // 太陽
        let sunP = map.pt(map.skyPoint(alt: sky.sun.alt, az: sky.sun.az, facing: facing))
        if sky.sun.alt > -3 {
            let low = 1 - smooth(0, 18, sky.sun.alt)
            let core = RGB(hex: 0xfffbe8).mix(RGB(hex: 0xffb060), low)
            let haze = 1 - 0.85 * min(1, max(0, sky.weather.cloud - 0.4) * 1.6 + sky.weather.rain)
            let r: CGFloat = 11
            ctx.fill(Path(ellipseIn: CGRect(x: sunP.x - 70, y: sunP.y - 70, width: 140, height: 140)),
                     with: .radialGradient(Gradient(colors: [core.color.opacity(0.55 * haze), core.color.opacity(0)]), center: sunP, startRadius: r, endRadius: 70))
            ctx.fill(pixelDisc(center: sunP, radius: r, cell: 2), with: .color(core.color.opacity(haze)))
        }

        // 月亮（真實的月相）
        let m = sky.moon
        if m.pos.alt > -2 {
            let mp = map.pt(map.skyPoint(alt: m.pos.alt, az: m.pos.az, facing: facing))
            let haze = 1 - 0.8 * min(1, max(0, sky.weather.cloud - 0.5) * 1.8 + sky.weather.rain)
            let dayFade = 0.45 + 0.55 * (1 - smooth(-4, 10, sky.sun.alt))
            let a = haze * dayFade
            // 亮的那側朝向太陽
            var ux = Double(sunP.x - mp.x), uy = Double(sunP.y - mp.y)
            let len = max(0.001, sqrt(ux * ux + uy * uy)); ux /= len; uy /= len
            let i = m.phaseAngle * Astro.rad
            let sx = sin(i) * ux, sy = sin(i) * uy, sz = cos(i)
            let R = 9.0, cell = 1.8
            ctx.fill(Path(ellipseIn: CGRect(x: mp.x - 40, y: mp.y - 40, width: 80, height: 80)),
                     with: .radialGradient(Gradient(colors: [Color.white.opacity(0.18 * a * m.lit), .clear]), center: mp, startRadius: 6, endRadius: 40))
            var lit = Path(), dark = Path()
            var y = -R
            while y < R {
                var x = -R
                while x < R {
                    let nx = (x + cell / 2) / R, ny = (y + cell / 2) / R
                    let d2 = nx * nx + ny * ny
                    if d2 <= 1 {
                        let nz = sqrt(1 - d2)
                        let rect = CGRect(x: mp.x + x, y: mp.y + y, width: cell + 0.2, height: cell + 0.2)
                        if nx * sx + ny * sy + nz * sz > 0 { lit.addRect(rect) } else { dark.addRect(rect) }
                    }
                    x += cell
                }
                y += cell
            }
            ctx.fill(dark, with: .color(Color(red: 0.2, green: 0.24, blue: 0.36).opacity(0.35 * a)))
            ctx.fill(lit, with: .color(Color(red: 0.98, green: 0.96, blue: 0.86).opacity(a)))
        }
    }

    static func pixelDisc(center c: CGPoint, radius r: CGFloat, cell: CGFloat) -> Path {
        var p = Path()
        var y = -r
        while y < r {
            var x = -r
            while x < r {
                let nx = x + cell / 2, ny = y + cell / 2
                if nx * nx + ny * ny <= r * r { p.addRect(CGRect(x: c.x + x, y: c.y + y, width: cell + 0.2, height: cell + 0.2)) }
                x += cell
            }
            y += cell
        }
        return p
    }

    /// 金星：一顆小亮點加柔光，晚上橘、白天白；她說話時亮一點
    static func venus(_ ctx: GraphicsContext, at p: CGPoint, warm: Double, level: Double, alpha: Double, t: Double) {
        let c = RGB(hex: 0xffffff).mix(RGB(hex: 0xffa654), warm)
        let pulse = 0.85 + 0.15 * sin(t * 1.7)
        let glowR = CGFloat(16 + 14 * level) * CGFloat(pulse)
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - glowR * 2, y: p.y - glowR * 2, width: glowR * 4, height: glowR * 4)),
                 with: .radialGradient(Gradient(colors: [c.color.opacity((0.45 + 0.35 * level) * alpha), c.color.opacity(0)]), center: p, startRadius: 1, endRadius: glowR * 2))
        // 十字的小光芒
        let arm = CGFloat(5 + 4 * level)
        var cross = Path()
        cross.addRect(CGRect(x: p.x - arm, y: p.y - 0.6, width: arm * 2, height: 1.2))
        cross.addRect(CGRect(x: p.x - 0.6, y: p.y - arm, width: 1.2, height: arm * 2))
        ctx.fill(cross, with: .color(c.color.opacity(0.55 * alpha)))
        ctx.fill(Path(CGRect(x: p.x - 1.8, y: p.y - 1.8, width: 3.6, height: 3.6)), with: .color(RGB(hex: 0xffffff).mix(c, 0.35).color.opacity(alpha)))
    }

    // MARK: 雲

    struct Cloud { let paths: [Path]; let width: CGFloat }
    /// 一開始就生好 14 朵像素雲（亮、中、暗三層）
    static let cloudShapes: [Cloud] = (0..<14).map { i in
        let w = 12 + Int(hash01(i, 11) * 18), h = 4 + Int(hash01(i, 12) * 5)
        var cells = Set<Int>()
        let blobs = 3 + Int(hash01(i, 13) * 3)
        for b in 0..<blobs {
            let cx = Double(w) * (0.15 + 0.7 * hash01(i * 10 + b, 14))
            let rx = Double(w) * (0.18 + 0.2 * hash01(i * 10 + b, 15))
            let ry = Double(h) * (0.5 + 0.5 * hash01(i * 10 + b, 16))
            for y in 0..<h { for x in 0..<w {
                let dx = (Double(x) + 0.5 - cx) / rx, dy = (Double(h - y) - 0.5) / ry
                if dx * dx + dy * dy <= 1 { cells.insert(y * 100 + x) }
            } }
        }
        var top = Path(), mid = Path(), low = Path()
        for c in cells {
            let x = c % 100, y = c / 100
            let r = CGRect(x: x, y: y, width: 1, height: 1)
            let above = cells.contains((y - 1) * 100 + x)
            if !above || y < h / 3 { top.addRect(r) } else if y >= h - 1 || Double(y) > Double(h) * 0.72 { low.addRect(r) } else { mid.addRect(r) }
        }
        return Cloud(paths: [top, mid, low], width: CGFloat(w))
    }

    static func clouds(_ ctx: GraphicsContext, map: SceneMap, sky: SkyState, t: Double) {
        let w = sky.weather
        let count = 2 + Int(w.cloud * 11)
        let cellImg: CGFloat = 6 * CGFloat(1 + w.cloud * 0.5)
        // 雲的顏色：白天白、黃昏粉橘、清晨淡粉、晚上暗藍灰
        let eveTop = sky.morning ? RGB(hex: 0xfde3e0) : RGB(hex: 0xffcfa4)
        let eveMid = sky.morning ? RGB(hex: 0xd6c2d8) : RGB(hex: 0xe2948c)
        let eveLow = sky.morning ? RGB(hex: 0x8e8eb0) : RGB(hex: 0x76598c)
        func pick(_ day: RGB, _ eve: RGB, _ night: RGB) -> RGB {
            let lit = sky.wDay + sky.wDusk
            let base = lit > 0.001 ? day.mix(eve, sky.wDusk / lit) : night
            let gloomy = base.mix(base.gray.scaled(0.75), min(1, w.rain + max(0, w.cloud - 0.7)))
            return gloomy.mix(night, sky.wNight)
        }
        let cols = [pick(RGB(hex: 0xffffff), eveTop, RGB(hex: 0x39416a)),
                    pick(RGB(hex: 0xe8edf7), eveMid, RGB(hex: 0x2a3154)),
                    pick(RGB(hex: 0xc3cde2), eveLow, RGB(hex: 0x1b2140))]
        let alpha = 0.92 - 0.25 * sky.wNight
        let g = map.skyRect
        let speedK = 1 + w.windiness * 5
        var c = ctx
        c.clip(to: Path(map.glassRect))
        for i in 0..<count {
            let cl = cloudShapes[i % cloudShapes.count]
            let span = g.width + cl.width * cellImg + 160
            let speed = (2.2 + hash01(i, 21) * 3) * speedK          // 圖片像素／秒
            let x = g.minX - cl.width * cellImg - 80 + CGFloat((hash01(i, 22) * Double(span) + t * speed).truncatingRemainder(dividingBy: Double(span)))
            let y = 60 + CGFloat(hash01(i, 23)) * (map.horizon - 260) * CGFloat(0.4 + 0.6 * w.cloud)
            let o = map.pt(CGPoint(x: x, y: y))
            var cc = c
            cc.translateBy(x: o.x, y: o.y)
            cc.scaleBy(x: cellImg * map.scale, y: cellImg * map.scale)
            for (k, p) in cl.paths.enumerated() { cc.fill(p, with: .color(cols[k].color.opacity(alpha))) }
        }
    }

    // MARK: 雨、霧、玻璃上的水珠（畫在城市前面、房間後面）

    static func weatherFront(_ ctx: GraphicsContext, map: SceneMap, sky: SkyState, t: Double) {
        let w = sky.weather
        var c = ctx
        let gr = map.windowed ? map.glassRect : CGRect(origin: .zero, size: map.size)
        c.clip(to: Path(gr))
        // 陰天、下雨的灰
        let gloom = min(0.35, 0.1 * max(0, w.cloud - 0.5) + 0.22 * w.rain)
        if gloom > 0.01 { c.fill(Path(gr), with: .color(Color(red: 0.35, green: 0.4, blue: 0.5).opacity(gloom * (0.4 + 0.6 * sky.wDay)))) }
        // 霧：遠處淡掉
        if w.fog > 0 {
            let fc = RGB(hex: 0xdfe3ea).mix(RGB(hex: 0x9a8a9a), sky.wDusk).mix(RGB(hex: 0x2c3350), sky.wNight)
            let top = map.pt(CGPoint(x: 0, y: map.horizon - 220)).y
            c.fill(Path(gr), with: .linearGradient(Gradient(colors: [fc.color.opacity(0.25 * w.fog), fc.color.opacity(0.75 * w.fog), fc.color.opacity(0.45 * w.fog)]),
                                                    startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: gr.maxY)))
        }
        // 雨絲
        if w.rain > 0 {
            let n = Int(60 + w.rain * 260)
            let slant = CGFloat(0.12 + w.windiness * 0.5)
            var p = Path()
            for i in 0..<n {
                let len = CGFloat(14 + hash01(i, 31) * 18) * map.scale
                let speed = (1100 + hash01(i, 32) * 600) * Double(map.scale)
                let span = Double(gr.height + len * 2)
                let y = gr.minY - len + CGFloat((hash01(i, 33) * span + t * speed).truncatingRemainder(dividingBy: span))
                let x = gr.minX + CGFloat(hash01(i, 34)) * (gr.width + 80) - 40 - (y - gr.minY) * slant
                p.move(to: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x - len * slant, y: y + len))
            }
            c.stroke(p, with: .color(.white.opacity(0.28 - 0.1 * sky.wNight)), lineWidth: 0.8)
            // 玻璃上的水珠，慢慢往下滑（戶外沒有玻璃）
            let m = map.windowed ? Int(w.rain * 45) : 0
            for i in 0..<m {
                let r = CGFloat(1.2 + hash01(i, 41) * 2.2)
                let slide = hash01(i, 42) < 0.35 ? (6 + hash01(i, 43) * 22) : 0.6
                let span = Double(gr.height)
                let y = gr.minY + CGFloat((hash01(i, 44) * span + t * slide).truncatingRemainder(dividingBy: span))
                let x = gr.minX + CGFloat(hash01(i, 45)) * gr.width
                c.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r * 1.2, width: r * 2, height: r * 2.4)), with: .color(.white.opacity(0.16)))
                c.fill(Path(CGRect(x: x - r * 0.4, y: y - r * 0.7, width: max(0.8, r * 0.5), height: max(0.8, r * 0.5))), with: .color(.white.opacity(0.35)))
            }
        }
    }

    /// 打雷：偶爾閃一下
    static func lightning(_ ctx: GraphicsContext, map: SceneMap, sky: SkyState, t: Double, wholeScreen: Bool) {
        guard sky.weather.thunder else { return }
        let k = Int(t / 9)
        guard hash01(k, 51) > 0.35 else { return }
        let s = Double(k) * 9 + hash01(k, 52) * 6
        let dt = t - s
        guard dt > 0, dt < 0.45 else { return }
        let a = (dt < 0.08 ? 1 : (dt > 0.16 && dt < 0.22 ? 0.8 : max(0, 1 - dt / 0.45))) * (wholeScreen ? 0.12 : 0.55)
        ctx.fill(Path(wholeScreen ? CGRect(origin: .zero, size: map.size) : map.glassRect), with: .color(Color(red: 0.9, green: 0.92, blue: 1).opacity(a)))
    }

    /// 檯燈的光：晚上亮著；她說話時跟著聲音輕輕變亮
    static func lamp(_ ctx: GraphicsContext, map: SceneMap, sky: SkyState, level: Double) {
        let base = 0.18 * sky.wNight
        let a = base + level * 0.35 * max(0.4, sky.wNight)
        guard a > 0.01 else { return }
        let c = map.pt(CGPoint(x: SceneMap.bulb.x, y: SceneMap.bulb.y + 60))
        let r = 260 * map.scale
        var g = ctx
        g.blendMode = .screen
        g.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
               with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.78, blue: 0.45).opacity(a), .clear]), center: c, startRadius: 4, endRadius: r))
    }

    // MARK: 時鐘（像素數字，下面有一點倒影）

    static let glyphs: [Character: [String]] = [
        "0": ["111", "101", "101", "101", "111"], "1": ["010", "110", "010", "010", "111"],
        "2": ["111", "001", "111", "100", "111"], "3": ["111", "001", "111", "001", "111"],
        "4": ["101", "101", "111", "001", "001"], "5": ["111", "100", "111", "001", "111"],
        "6": ["111", "100", "111", "101", "111"], "7": ["111", "001", "010", "010", "010"],
        "8": ["111", "101", "111", "101", "111"], "9": ["111", "101", "111", "001", "111"],
        ":": ["0", "1", "0", "1", "0"], "-": ["000", "000", "111", "000", "000"],
        "°": ["11", "11", "00", "00", "00"], "C": ["111", "100", "100", "100", "111"], " ": ["0", "0", "0", "0", "0"],
    ]

    static func textPath(_ s: String, at o: CGPoint, cell: CGFloat, flipped: Bool = false) -> (Path, CGFloat) {
        var p = Path()
        var x = o.x
        for ch in s {
            guard let g = glyphs[ch] else { continue }
            for (row, line) in g.enumerated() {
                for (col, v) in line.enumerated() where v == "1" {
                    let ry = flipped ? CGFloat(4 - row) : CGFloat(row)
                    p.addRect(CGRect(x: x + CGFloat(col) * cell, y: o.y + ry * cell, width: cell * 0.86, height: cell * 0.86))
                }
            }
            x += CGFloat(g[0].count + 1) * cell
        }
        return (p, x - o.x)
    }

    static let clockFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    static func clock(_ ctx: GraphicsContext, map: SceneMap, date: Date, temp: Double?, t: Double) {
        var time = clockFormat.string(from: date)
        if Int(t * 2) % 2 == 1 { time = time.replacingOccurrences(of: ":", with: " ") }   // 冒號一秒閃一次
        let tempS = temp.map { "\(Int($0.rounded()))°C" } ?? "--°C"
        let scr = SceneMap.clock
        let big = 7.4 * map.scale, small = 2.6 * map.scale
        let color = Color(red: 0.74, green: 0.6, blue: 1)
        let o = map.pt(CGPoint(x: scr.minX + 9, y: scr.minY + 13))
        let (tp, tw) = textPath(time, at: o, cell: big)
        let so = CGPoint(x: o.x + tw + 3 * map.scale, y: o.y + 5 * big - 5 * small)
        let (sp, _) = textPath(tempS, at: so, cell: small)
        var glow = ctx
        glow.addFilter(.blur(radius: 3))
        glow.fill(tp, with: .color(color.opacity(0.6)))
        ctx.fill(tp, with: .color(color))
        ctx.fill(sp, with: .color(color.opacity(0.9)))
        // 桌面倒影
        let ry = map.pt(CGPoint(x: 0, y: scr.maxY + 16)).y
        let (rp, _) = textPath(time, at: CGPoint(x: o.x, y: ry), cell: big, flipped: true)
        var refl = ctx
        refl.addFilter(.blur(radius: 1.5))
        refl.fill(rp, with: .color(color.opacity(0.16)))
    }
}
