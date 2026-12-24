// 從桌上的小營火走進去的戶外場景：篝火。
// 天空、太陽、月亮、星星、雲、雨跟主畫面同一套（真實時間和台中天氣），只是整片天空都看得到。
// 金星也在場景裡；按住天空她一樣會飛過來，放開就聊天。
import Combine
import SwiftUI

// MARK: - 場景的位置（原圖 853×1845 的座標）

struct PlaceSpec {
    let skyBottom: CGFloat      // 天空最低看得到哪裡
    let horizon: CGFloat        // 地平線（仰角 0 度）
    let facing: Double          // 面向哪個方位（度）
    let venus: CGPoint          // 金星平常待的地方

    static func of(_ t: Toy) -> PlaceSpec {
        switch t {
        case .camp: return PlaceSpec(skyBottom: 1420, horizon: 1330, facing: 220, venus: CGPoint(x: 250, y: 1430))
        }
    }

    // 篝火：三張圖的火堆位置不太一樣（白天、黃昏、晚上）
    static let fireBase = [CGPoint(x: 487, y: 1672), CGPoint(x: 485, y: 1622), CGPoint(x: 487, y: 1678)]
}

// MARK: - 遊戲狀態

@MainActor
final class OutdoorGame: ObservableObject {
    let toy: Toy
    @Published var hint = "點火堆加柴；按住旁邊的地上烤棉花糖"

    var bubble = "", bubbleAt = Date.distantPast
    var last = Date()

    // 篝火
    var burstAt = Date.distantPast
    var touchAt: Date?, touchPoint = CGPoint.zero
    var roasting = false, toast = 0.0
    var campShown = -1, campPrev = 0, campFadeAt = Date.distantPast


    init(toy: Toy) {
        self.toy = toy
    }

    func say(_ s: String) { bubble = s; bubbleAt = Date() }

    // MARK: 觸控（原圖座標）

    func began(_ p: CGPoint, sky: SkyState) {
        touchAt = Date()
        touchPoint = p
    }

    func ended(_ p: CGPoint) {
        defer { touchAt = nil }
        if roasting {
            roasting = false
            ToyStore.shared.s.marshmallows += 1
            ToyStore.shared.save()
            switch toast {
            case ..<0.25: say("還沒烤好欸，軟軟的")
            case ..<0.6: say("金黃色，剛剛好")
            case ..<0.95: say("焦糖味，好香")
            default: say("烤焦了…但我還是吃掉了")
            }
            toast = 0
        } else if nearFire(p) {
            ToyStore.shared.addLog()
            burstAt = Date()
            say("火變大了")
        }
    }

    var fireBase: CGPoint {
        guard campShown >= 0 else { return PlaceSpec.fireBase[0] }
        let a = PlaceSpec.fireBase[campPrev], b = PlaceSpec.fireBase[campShown]
        let k = campFade
        return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
    }
    var campFade: CGFloat { CGFloat(min(1, Date().timeIntervalSince(campFadeAt) / 2.5)) }

    func nearFire(_ p: CGPoint) -> Bool {
        let b = fireBase
        return hypot(p.x - b.x, (p.y - (b.y - 40)) * 1.2) < 120
    }

    // MARK: 每一格

    func step(now: Date, sky: SkyState) {
        let dt = min(0.1, max(0, now.timeIntervalSince(last)))
        last = now
        let idx = sky.wNight > 0.5 ? 2 : (sky.wDay > 0.5 ? 0 : 1)
        if campShown < 0 { campShown = idx; campPrev = idx; campFadeAt = .distantPast }
        else if idx != campShown { campPrev = campShown; campShown = idx; campFadeAt = now }
        if let at = touchAt, !roasting, now.timeIntervalSince(at) > 0.35, !nearFire(touchPoint) { roasting = true; toast = 0 }
        if roasting { toast += dt * 0.11 * (0.6 + ToyStore.shared.fuel) }
    }
}

// MARK: - 畫面

struct OutdoorView: View {
    let toy: Toy
    var close: () -> Void

    @ObservedObject private var talk = Talk.shared
    @ObservedObject private var weatherStore = WeatherStore.shared
    @ObservedObject private var store = ToyStore.shared
    @StateObject private var venus = VenusCall()
    @StateObject private var game: OutdoorGame
    @AppStorage("homePreview") private var preview = false
    @AppStorage("homePreviewHour") private var previewHour = 18.5
    @AppStorage("homePreviewWeather") private var previewWeather = "real"
    @State private var mode = 0        // 0 還沒、1 金星、2 場景
    @Environment(\.scenePhase) private var scenePhase
    /// 晚上的篝火換成寫實的第一人稱（CampReal.swift）；資料檔不在的時候用原本的
    @State private var realCamp = false
    @State private var campBroken = false        // 圖讀不進來：這次就用原本的畫面
    private static let launch = Date()

    init(toy: Toy, close: @escaping () -> Void) {
        self.toy = toy
        self.close = close
        _game = StateObject(wrappedValue: OutdoorGame(toy: toy))
        _realCamp = State(initialValue: CampFiles.ready && CampLook.isNight())
    }

    private var spec: PlaceSpec { PlaceSpec.of(toy) }

    private func sceneDate(_ now: Date) -> Date {
        guard preview else { return now }
        return Calendar.current.startOfDay(for: now).addingTimeInterval(previewHour * 3600)
    }

    private func makeMap(_ size: CGSize) -> SceneMap {
        SceneMap(size: size, skyBottom: spec.skyBottom, horizon: spec.horizon, topAlt: 70, halfFOV: 45)
    }

    var body: some View {
        ZStack {
            if realCamp {
                CampNightView(game: game, venus: venus, broken: { campBroken = true; realCamp = false })
                    .overlay(alignment: .topLeading) { topBar }
                    .overlay(alignment: .bottom) { TalkSubtitles(talk: talk).padding(.bottom, 110) }
                    .background(Color.black)
                    .statusBarHidden()
                    .onDisappear { Ambience.shared.setPlace(fire: 0) }
                    .transition(.opacity)
            } else {
                classicBody.transition(.opacity)
            }
        }
        .task {
            // 天黑、天亮的時候換過去
            guard CampFiles.ready else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                let night = CampLook.isNight() && !campBroken
                if night != realCamp, venus.phase == .home {
                    withAnimation(.easeInOut(duration: 1.5)) { realCamp = night }
                    if !night { game.hint = "點火堆加柴；按住旁邊的地上烤棉花糖" }
                }
            }
        }
    }

    private var classicBody: some View {
        GeometryReader { geo in
            let map = makeMap(geo.size)
            // 她在換聲、金星停著、手沒在按：放慢到每秒 10 張，把手機讓給換聲
            let slow = talk.voicing && mode == 0 && (venus.phase == .resting || venus.phase == .home)
            TimelineView(.animation(minimumInterval: slow ? 1 / 10 : 1 / 30, paused: scenePhase != .active)) { tl in
                let now = tl.date
                let weather = WeatherNow.preview(previewWeather, real: weatherStore.now)
                let sky = SkyState(date: sceneDate(now), weather: weather)
                let t = now.timeIntervalSince(Self.launch)
                let _ = game.step(now: now, sky: sky)
                let home = map.pt(CGPoint(x: spec.venus.x, y: spec.venus.y + CGFloat(sin(t * 1.1)) * 6))
                let vp = venus.position(now: now, home: home)
                ZStack {
                    Canvas { ctx, _ in
                        ScenePaint.sky(ctx, map: map, sky: sky, facing: spec.facing, t: t)
                        ScenePaint.clouds(ctx, map: map, sky: sky, t: t)
                        ScenePaint.lightning(ctx, map: map, sky: sky, t: t, wholeScreen: false)
                    }
                    sceneLayers(sky)
                    Canvas { ctx, _ in
                        OutdoorPaint.camp(ctx, map: map, game: game, sky: sky, t: t)
                        ScenePaint.weatherFront(ctx, map: map, sky: sky, t: t)
                        ScenePaint.lightning(ctx, map: map, sky: sky, t: t, wholeScreen: true)
                        ScenePaint.venus(ctx, at: vp, warm: sky.venusWarm, level: talk.level, alpha: 1, t: t)
                        OutdoorPaint.bubble(ctx, game: game, at: vp, now: now)
                    }
                }
                .onChange(of: Int(now.timeIntervalSince1970)) { _, _ in
                    if venus.phase == .resting, !talk.active, let e = talk.endedAt, now.timeIntervalSince(e) > 8 { venus.goHome() }
                    Ambience.shared.update(weather: weather, night: sky.wNight, t: t, talk: talk.phase)
                    Ambience.shared.setPlace(fire: 0.4 + 0.6 * ToyStore.shared.fuel)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if mode == 0 {
                            if talk.typingOpen {
                                // 打字列開著：這一下不叫金星（按「送出」時常常同時算到這裡）
                                mode = 3
                            } else if (venus.phase == .flying && !venus.released) || venus.phase == .circling {
                                mode = 1
                            } else if map.isSky(g.startLocation) {
                                mode = 1
                                let h = map.pt(spec.venus)
                                venus.press(g.location, home: h)
                                if talk.active { talk.stop() }
                            } else {
                                mode = 2
                                let sky = SkyState(date: sceneDate(Date()), weather: weatherStore.now)
                                game.began(map.image(g.startLocation), sky: sky)
                            }
                        }
                        if mode == 1, (venus.phase == .flying && !venus.released) || venus.phase == .circling { venus.move(g.location) }
                        if mode == 2 { game.touchPoint = map.image(g.location) }
                    }
                    .onEnded { g in
                        defer { mode = 0 }
                        if mode == 1 {
                            guard (venus.phase == .flying && !venus.released) || venus.phase == .circling else { return }
                            venus.release()
                            talk.begin()
                        } else if mode == 2 {
                            game.ended(map.image(g.location))
                        }
                    }
            )
        }
        .ignoresSafeArea()
        .overlay(alignment: .topLeading) { topBar }
        .overlay(alignment: .bottom) { TalkSubtitles(talk: talk).padding(.bottom, 110) }
        .background(Color.black)
        .statusBarHidden()
        .onDisappear { Ambience.shared.setPlace(fire: 0) }
    }

    // MARK: 場景圖

    private func layerName(_ k: Int) -> String { toy.scene + ["Day", "Dusk", "Night"][k] }

    private func sceneLayers(_ sky: SkyState) -> some View {
        // 三張圖構圖不太一樣，不疊在一起，直接慢慢換
        let k = Double(game.campFade)
        return ZStack {
            ToyArt.swiftUI(layerName(game.campPrev)).resizable().scaledToFill()
            ToyArt.swiftUI(layerName(max(0, game.campShown))).resizable().scaledToFill().opacity(k)
        }
        .brightness(-0.08 * sky.weather.rain)
    }

    // MARK: 上面那一排

    private var topBar: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: close) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(12)
                    .background(.black.opacity(0.28), in: Circle())
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(game.hint).font(.footnote).foregroundStyle(.white.opacity(0.85))
                if let extra = statusLine { Text(extra).font(.caption2).foregroundStyle(.white.opacity(0.6)) }
            }
            .shadow(color: .black, radius: 3)
            .padding(.top, 6)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private var statusLine: String? {
        store.s.marshmallows > 0 ? "吃了 \(store.s.marshmallows) 顆棉花糖" : nil
    }
}

// MARK: - 場景裡的東西

@MainActor
enum OutdoorPaint {
    /// 對齊像素格子的小方塊
    static func px(_ p: CGPoint, _ s: CGFloat, map: SceneMap) -> CGRect {
        let q = map.pt(p)
        let w = s * map.scale
        return CGRect(x: q.x - w / 2, y: q.y - w / 2, width: w, height: w)
    }

    // MARK: 篝火

    static func camp(_ ctx: GraphicsContext, map: SceneMap, game: OutdoorGame, sky: SkyState, t: Double) {
        let base = game.fireBase
        let fuel = ToyStore.shared.fuel
        let rain = sky.weather.rain
        let size = CGFloat(0.65 + 0.5 * fuel) * CGFloat(1 - 0.3 * rain)
        let burst = max(0, 1 - Date().timeIntervalSince(game.burstAt) / 1.6)
        let flicker = 0.85 + 0.1 * sin(t * 9.1) * sin(t * 5.3) + 0.05 * sin(t * 23)

        // 暖光：晚上很明顯
        var glow = ctx
        glow.blendMode = .screen
        let gc = map.pt(CGPoint(x: base.x, y: base.y - 50))
        let gr = 420 * map.scale * size * CGFloat(flicker)
        let ga = (0.12 + 0.5 * sky.wNight + 0.2 * sky.wDusk) * flicker * (1 + 0.3 * burst)
        glow.fill(Path(ellipseIn: CGRect(x: gc.x - gr, y: gc.y - gr, width: gr * 2, height: gr * 2)),
                  with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.6, blue: 0.25).opacity(ga), .clear]), center: gc, startRadius: 6, endRadius: gr))

        // 白天的煙
        if sky.wDay + rain > 0.05 {
            for i in 0..<9 {
                let life = 4.5 + hash01(i, 81) * 2
                let age = ((t + hash01(i, 82) * life * 5).truncatingRemainder(dividingBy: life)) / life
                let x = base.x + CGFloat(sin(t * 0.4 + Double(i)) * 18 + age * 60)
                let y = base.y - 150 - CGFloat(age) * 380
                let r = CGFloat(10 + age * 34)
                let a = 0.22 * (1 - age) * min(1, sky.wDay + rain * 1.5)
                ctx.fill(Path(ellipseIn: map.rect(CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))), with: .color(Color(white: 0.75).opacity(a)))
            }
        }

        // 火焰：一顆顆像素往上飄，黃→橘→紅
        let yellow = RGB(hex: 0xfff2a0), orange = RGB(hex: 0xffa030), red = RGB(hex: 0xe0401a), dark = RGB(hex: 0x7a1a10)
        var flame = ctx
        flame.blendMode = .normal
        let cell: CGFloat = 6
        for i in 0..<52 {
            let life = 0.6 + hash01(i, 61) * 0.6
            let age = ((t + hash01(i, 62) * life * 9).truncatingRemainder(dividingBy: life)) / life
            let spread = CGFloat(hash01(i, 63) - 0.5) * 90 * size
            let x = base.x + spread * CGFloat(1 - age * 0.85) + CGFloat(sin(t * 6 + Double(i)) * 5 * age)
            let y = base.y - 18 - CGFloat(age) * 150 * size * CGFloat(1 + 0.4 * burst) * CGFloat(0.7 + 0.6 * hash01(i, 64))
            let s = (18 - 12 * CGFloat(age)) * size
            let c: RGB = age < 0.3 ? yellow.mix(orange, age / 0.3) : (age < 0.65 ? orange.mix(red, (age - 0.3) / 0.35) : red.mix(dark, (age - 0.65) / 0.35))
            let snapped = CGPoint(x: (x / cell).rounded() * cell, y: (y / cell).rounded() * cell)
            flame.fill(Path(px(snapped, s, map: map)), with: .color(c.color.opacity(1 - age * age)))
        }
        // 中心最亮的一團
        let core = map.pt(CGPoint(x: base.x, y: base.y - 30 * size))
        let cr = 26 * map.scale * size
        flame.fill(Path(ellipseIn: CGRect(x: core.x - cr, y: core.y - cr, width: cr * 2, height: cr * 2)),
                   with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.95, blue: 0.7).opacity(0.85 * flicker), .clear]), center: core, startRadius: 1, endRadius: cr))

        // 火星：往上飄，加柴的時候噴一堆
        let sparks = 14 + Int(36 * burst)
        for i in 0..<sparks {
            let life = 1.4 + hash01(i, 65) * 1.2
            let age = ((t + hash01(i, 66) * life * 7).truncatingRemainder(dividingBy: life)) / life
            let x = base.x + CGFloat(hash01(i, 67) - 0.5) * 60 + CGFloat(sin(t * 2 + Double(i) * 1.3) * 30 * age)
            let y = base.y - 60 - CGFloat(age) * (220 + 160 * CGFloat(hash01(i, 68))) * size
            let a = (1 - age) * (0.6 + 0.4 * sin(t * 14 + Double(i)))
            ctx.fill(Path(px(CGPoint(x: x, y: y), 3.5, map: map)), with: .color(Color(red: 1, green: 0.75, blue: 0.3).opacity(max(0, a))))
        }

        // 下雨時嘶嘶的水氣
        if rain > 0.1 {
            for i in 0..<6 {
                let age = ((t * 0.7 + hash01(i, 85) * 3).truncatingRemainder(dividingBy: 1))
                let x = base.x + CGFloat(hash01(i, 86) - 0.5) * 120
                let y = base.y - 20 - CGFloat(age) * 90
                let r = CGFloat(6 + age * 14)
                ctx.fill(Path(ellipseIn: map.rect(CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))), with: .color(.white.opacity(0.18 * (1 - age) * rain)))
            }
        }

        // 棉花糖
        if game.roasting {
            let tipP = CGPoint(x: base.x + 80, y: base.y - 110)
            var stick = Path()
            stick.move(to: map.pt(CGPoint(x: 880, y: 1900)))
            stick.addLine(to: map.pt(tipP))
            ctx.stroke(stick, with: .color(Color(red: 0.42, green: 0.27, blue: 0.13)), lineWidth: 4 * map.scale)
            let k = game.toast
            let c = k < 0.4 ? RGB(hex: 0xf6f1e8).mix(RGB(hex: 0xe8b45a), k / 0.4)
                : (k < 0.8 ? RGB(hex: 0xe8b45a).mix(RGB(hex: 0x8a4a1e), (k - 0.4) / 0.4) : RGB(hex: 0x8a4a1e).mix(RGB(hex: 0x2a1a12), min(1, (k - 0.8) / 0.4)))
            let m = map.rect(CGRect(x: tipP.x - 14, y: tipP.y - 11, width: 28, height: 22))
            ctx.fill(Path(m), with: .color(c.color))
            ctx.stroke(Path(m), with: .color(.black.opacity(0.4)), lineWidth: 1)
            if k > 1.05 {
                ctx.fill(Path(px(CGPoint(x: tipP.x, y: tipP.y - 18 - CGFloat(sin(t * 20)) * 2), 8, map: map)), with: .color(Color(red: 1, green: 0.55, blue: 0.15)))
            }
        }
    }

    // MARK: 金星旁邊的一句話

    static func bubble(_ ctx: GraphicsContext, game: OutdoorGame, at p: CGPoint, now: Date) {
        let age = now.timeIntervalSince(game.bubbleAt)
        guard !game.bubble.isEmpty, age < 3.5 else { return }
        let a = min(1, age * 5) * min(1, (3.5 - age) * 2)
        let text = ctx.resolve(Text(game.bubble).font(.footnote).foregroundStyle(.white))
        let s = text.measure(in: CGSize(width: 220, height: 80))
        let box = CGRect(x: p.x - s.width / 2 - 10, y: p.y - 34 - s.height, width: s.width + 20, height: s.height + 10)
        var c = ctx
        c.opacity = a
        c.fill(Path(roundedRect: box, cornerRadius: 10), with: .color(.black.opacity(0.45)))
        c.draw(text, in: box.insetBy(dx: 10, dy: 5))
    }
}
