// 從桌上的小模型走進去的三個戶外場景：湖邊釣魚、篝火、頂樓菜園。
// 天空、太陽、月亮、星星、雲、雨跟主畫面同一套（真實時間和台中天氣），只是整片天空都看得到。
// 金星也在場景裡；按住天空她一樣會飛過來，放開就聊天。沒有輸的玩法：魚會跑掉，菜沒澆水只是長得慢。
import Combine
import SwiftUI

// MARK: - 每個場景的位置（原圖 853×1845 的座標）

struct PlaceSpec {
    let skyBottom: CGFloat      // 天空最低看得到哪裡
    let horizon: CGFloat        // 地平線（仰角 0 度）
    let facing: Double          // 面向哪個方位（度）
    let venus: CGPoint          // 金星平常待的地方

    static func of(_ t: Toy) -> PlaceSpec {
        switch t {
        case .fishing: return PlaceSpec(skyBottom: 1405, horizon: 1395, facing: 265, venus: CGPoint(x: 700, y: 1350))
        case .camp: return PlaceSpec(skyBottom: 1420, horizon: 1330, facing: 220, venus: CGPoint(x: 250, y: 1430))
        case .garden: return PlaceSpec(skyBottom: 1420, horizon: 1365, facing: 120, venus: CGPoint(x: 650, y: 1320))
        }
    }

    // 湖邊
    static let rodBase = CGPoint(x: 800, y: 1880), rodTip = CGPoint(x: 610, y: 1330)
    static let castArea = CGRect(x: 130, y: 1425, width: 600, height: 155)
    // 篝火：三張圖的火堆位置不太一樣（白天、黃昏、晚上）
    static let fireBase = [CGPoint(x: 487, y: 1672), CGPoint(x: 485, y: 1622), CGPoint(x: 487, y: 1678)]
    // 菜園 3×2：後排、前排；每格是 (植物底部中心, 植物大小)
    static let plots: [(CGPoint, CGFloat)] = [
        (CGPoint(x: 272, y: 1606), 92), (CGPoint(x: 428, y: 1606), 92), (CGPoint(x: 580, y: 1606), 92),
        (CGPoint(x: 228, y: 1676), 110), (CGPoint(x: 425, y: 1676), 110), (CGPoint(x: 625, y: 1676), 110),
    ]
}

// MARK: - 遊戲狀態

struct FishCatch: Identifiable {
    let id = UUID()
    let fish: Int, cm: Double, first: Bool, record: Bool
}

@MainActor
final class OutdoorGame: ObservableObject {
    let toy: Toy
    @Published var card: FishCatch?
    @Published var seedPlot: Int?
    @Published var showBook = false
    @Published var hint = ""

    var bubble = "", bubbleAt = Date.distantPast
    var last = Date()

    // 釣魚
    enum FishPhase { case idle, casting, waiting, bite, reeling, done }
    var fp: FishPhase = .idle
    var phaseAt = Date()
    var bobber = CGPoint(x: 430, y: 1500), castTo = CGPoint.zero
    var biteAt = Date(), nibbles: [Date] = []
    var fishIdx = 0, fishCm = 0.0, strength = 0.5
    var tension = 0.0, progress = 0.0, overSince: Date?
    var reelHeld = false
    var ripples: [(CGPoint, Date)] = []

    // 篝火
    var burstAt = Date.distantPast
    var touchAt: Date?, touchPoint = CGPoint.zero
    var roasting = false, toast = 0.0
    var campShown = -1, campPrev = 0, campFadeAt = Date.distantPast

    // 菜園
    var watering: [(Int, Date)] = []
    var popping: [(Int, Int, Date)] = []    // 格子、作物、時間

    init(toy: Toy) {
        self.toy = toy
        setHint()
    }

    func say(_ s: String) { bubble = s; bubbleAt = Date() }

    private func setHint() {
        let h: String
        switch toy {
        case .fishing:
            switch fp {
            case .idle, .done: h = "點水面拋竿"
            case .casting, .waiting: h = "等魚上鉤…點一下可以收回來"
            case .bite: h = "上鉤了！快點一下"
            case .reeling: h = "按住收線，線太緊就放開一下"
            }
        case .camp: h = "點火堆加柴；按住旁邊的地上烤棉花糖"
        case .garden: h = "點空地種菜、點菜澆水，長好了點一下收成"
        }
        if h != hint { hint = h }
    }

    private func setFish(_ p: FishPhase) {
        fp = p
        phaseAt = Date()
        Task { @MainActor in self.setHint() }
    }

    // MARK: 觸控（原圖座標）

    func began(_ p: CGPoint, sky: SkyState) {
        switch toy {
        case .fishing:
            switch fp {
            case .idle:
                guard p.y > 1380 else { return }
                castTo = CGPoint(x: min(PlaceSpec.castArea.maxX, max(PlaceSpec.castArea.minX, p.x)),
                                 y: min(PlaceSpec.castArea.maxY, max(PlaceSpec.castArea.minY, p.y)))
                setFish(.casting)
            case .waiting, .casting:
                say("還沒上鉤，先收回來")
                setFish(.idle)
            case .bite:
                let (i, cm) = Fishes.pick(sky: sky)
                fishIdx = i; fishCm = cm
                let f = Fishes.all[i]
                strength = 0.35 + 0.6 * (cm - f.minCm) / max(1, f.maxCm - f.minCm) * (f.maxCm > 40 ? 1 : 0.6)
                tension = 0.2; progress = 0; overSince = nil
                reelHeld = true
                setFish(.reeling)
            case .reeling:
                reelHeld = true
            case .done:
                break
            }
        case .camp:
            touchAt = Date()
            touchPoint = p
        case .garden:
            guard let i = plot(at: p) else {
                if p.x > 650, p.y > 1690 { say("點菜就會澆水喔") }
                return
            }
            let st = ToyStore.shared
            switch st.stage(i) {
            case -1:
                seedPlot = i
            case 3:
                if let c = st.harvest(i) {
                    popping.append((i, c, Date()))
                    say("收成：\(Veggies.all[c].name)！")
                }
            default:
                let wet = st.isWet(i)
                st.water(i)
                watering.append((i, Date()))
                say(wet ? "土還濕濕的，再補一點" : "澆好了")
            }
        }
    }

    func ended(_ p: CGPoint) {
        switch toy {
        case .fishing:
            reelHeld = false
        case .camp:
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
        case .garden:
            break
        }
    }

    func plot(at p: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for (i, (base, size)) in PlaceSpec.plots.enumerated() {
            let c = CGPoint(x: base.x, y: base.y - size * 0.35)
            let d = hypot(p.x - c.x, (p.y - c.y) * 1.3)
            if d < 105, best == nil || d < best!.1 { best = (i, d) }
        }
        return best?.0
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
        ripples.removeAll { now.timeIntervalSince($0.1) > 2.5 }
        watering.removeAll { now.timeIntervalSince($0.1) > 1.4 }
        popping.removeAll { now.timeIntervalSince($0.2) > 1 }

        switch toy {
        case .fishing: stepFishing(now: now, dt: dt, sky: sky)
        case .camp:
            let idx = sky.wNight > 0.5 ? 2 : (sky.wDay > 0.5 ? 0 : 1)
            if campShown < 0 { campShown = idx; campPrev = idx; campFadeAt = .distantPast }
            else if idx != campShown { campPrev = campShown; campShown = idx; campFadeAt = now }
            if let at = touchAt, !roasting, now.timeIntervalSince(at) > 0.35, !nearFire(touchPoint) { roasting = true; toast = 0 }
            if roasting { toast += dt * 0.11 * (0.6 + ToyStore.shared.fuel) }
        case .garden:
            break
        }
    }

    private func stepFishing(now: Date, dt: Double, sky: SkyState) {
        let t = now.timeIntervalSince(phaseAt)
        switch fp {
        case .idle, .done:
            break
        case .casting:
            if t >= 0.9 {
                bobber = castTo
                ripples.append((castTo, now))
                var wait = Double.random(in: 5...15)
                if sky.weather.rain > 0.1 { wait *= 0.7 }
                if sky.wDusk > 0.3 { wait *= 0.7 }
                biteAt = now.addingTimeInterval(wait)
                nibbles = (0..<Int.random(in: 0...2)).map { _ in now.addingTimeInterval(wait - Double.random(in: 1.2...3.5)) }.filter { $0 > now }
                setFish(.waiting)
            }
        case .waiting:
            if let n = nibbles.first, now >= n { nibbles.removeFirst(); ripples.append((bobber, now)) }
            if now >= biteAt { ripples.append((bobber, now)); setFish(.bite) }
        case .bite:
            if t > 1.4 {
                say("被牠吃掉餌跑了，再來一次")
                setFish(.idle)
            }
        case .reeling:
            let pull = strength * (0.55 + 0.45 * sin(t * (2.2 + strength * 2)) * sin(t * 0.9 + 1))
            if reelHeld {
                tension += (0.3 + pull * 0.75) * dt
                progress += (0.15 - 0.05 * strength) * dt
            } else {
                tension -= 0.6 * dt
                progress -= 0.03 * pull * dt
            }
            tension = min(1, max(0, tension))
            progress = max(0, progress)
            if tension > 0.9 {
                if overSince == nil { overSince = now }
                if now.timeIntervalSince(overSince!) > 1.2 {
                    say("線太緊，牠掙脫了")
                    setFish(.idle)
                    return
                }
            } else { overSince = nil }
            // 浮標跟著被拉近，左右晃
            let dock = CGPoint(x: 430, y: 1590)
            let k = CGFloat(min(1, progress))
            bobber = CGPoint(x: castTo.x + (dock.x - castTo.x) * k + CGFloat(sin(t * 5) * 14 * pull),
                             y: castTo.y + (dock.y - castTo.y) * k)
            if Int(t * 3) != Int((t - dt) * 3) { ripples.append((bobber, now)) }
            if progress >= 1 {
                setFish(.done)
                let i = fishIdx, cm = fishCm
                // 存檔會更新畫面，不能在畫面計算的時候做
                Task { @MainActor in
                    let r = ToyStore.shared.caught(i, cm: cm)
                    self.say(r.first ? "第一次釣到\(Fishes.all[i].name)！" : "是\(Fishes.all[i].name)")
                    self.card = FishCatch(fish: i, cm: cm, first: r.first, record: r.record)
                }
            }
        }
    }

    func closeCard() {
        card = nil
        setFish(.idle)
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
    private static let launch = Date()

    init(toy: Toy, close: @escaping () -> Void) {
        self.toy = toy
        self.close = close
        _game = StateObject(wrappedValue: OutdoorGame(toy: toy))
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
                        switch toy {
                        case .fishing: OutdoorPaint.lake(ctx, map: map, game: game, sky: sky, t: t, now: now)
                        case .camp: OutdoorPaint.camp(ctx, map: map, game: game, sky: sky, t: t)
                        case .garden: OutdoorPaint.garden(ctx, map: map, game: game, sky: sky, t: t, now: now)
                        }
                        ScenePaint.weatherFront(ctx, map: map, sky: sky, t: t)
                        ScenePaint.lightning(ctx, map: map, sky: sky, t: t, wholeScreen: true)
                        ScenePaint.venus(ctx, at: vp, warm: sky.venusWarm, level: talk.level, alpha: 1, t: t)
                        OutdoorPaint.bubble(ctx, game: game, at: vp, now: now)
                        if toy == .fishing, game.fp == .reeling { OutdoorPaint.reelBars(ctx, size: map.size, game: game) }
                    }
                }
                .onChange(of: Int(now.timeIntervalSince1970)) { _, _ in
                    if venus.phase == .resting, !talk.active, let e = talk.endedAt, now.timeIntervalSince(e) > 8 { venus.goHome() }
                    Ambience.shared.update(weather: weather, night: sky.wNight, t: t, talk: talk.phase)
                    Ambience.shared.setPlace(fire: toy == .camp ? 0.4 + 0.6 * ToyStore.shared.fuel : 0, water: toy == .fishing ? 1 : 0)
                    if toy == .garden { ToyStore.shared.growGarden(raining: weather.rain > 0.1) }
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
                        if mode == 2, toy == .camp { game.touchPoint = map.image(g.location) }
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
        .overlay { if let c = game.card { catchCard(c) } }
        .overlay { if let i = game.seedPlot { seedPicker(i) } }
        .overlay { if game.showBook { fishBook } }
        .background(Color.black)
        .statusBarHidden()
        .onAppear {
            if toy == .garden { ToyStore.shared.growGarden(raining: weatherStore.now.rain > 0.1) }
        }
        .onDisappear { Ambience.shared.setPlace(fire: 0, water: 0) }
    }

    // MARK: 場景圖

    private func layerName(_ k: Int) -> String { toy.scene + ["Day", "Dusk", "Night"][k] }

    @ViewBuilder private func sceneLayers(_ sky: SkyState) -> some View {
        if toy == .camp {
            // 篝火的三張圖構圖不太一樣，不疊在一起，直接慢慢換
            let k = Double(game.campFade)
            ZStack {
                ToyArt.swiftUI(layerName(game.campPrev)).resizable().scaledToFill()
                ToyArt.swiftUI(layerName(max(0, game.campShown))).resizable().scaledToFill().opacity(k)
            }
            .brightness(-0.08 * sky.weather.rain)
        } else {
            ZStack {
                ToyArt.swiftUI(layerName(0)).resizable().scaledToFill()
                ToyArt.swiftUI(layerName(1)).resizable().scaledToFill().opacity(sky.wDusk + sky.wNight)
                ToyArt.swiftUI(layerName(2)).resizable().scaledToFill().opacity(sky.wNight)
            }
            .saturation(1 + 0.08 * sky.season)
            .brightness(-0.1 * sky.weather.rain - 0.05 * max(0, sky.weather.cloud - 0.6))
        }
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
            if toy == .fishing {
                Button { game.showBook = true } label: {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(12)
                        .background(.black.opacity(0.28), in: Circle())
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private var statusLine: String? {
        let s = store.s
        switch toy {
        case .fishing:
            let got = s.fishCount.filter { $0 > 0 }.count
            return "圖鑑 \(got)/\(Fishes.all.count)"
        case .camp:
            return s.marshmallows > 0 ? "吃了 \(s.marshmallows) 顆棉花糖" : nil
        case .garden:
            let parts = s.harvest.enumerated().filter { $0.element > 0 }.map { "\(Veggies.all[$0.offset].name) \($0.element)" }
            return parts.isEmpty ? nil : "收成：" + parts.joined(separator: "、")
        }
    }

    // MARK: 釣到魚的卡片

    private func catchCard(_ c: FishCatch) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { game.closeCard() }
            VStack(spacing: 10) {
                if c.first { badge("第一次釣到！") } else if c.record { badge("新紀錄！") }
                ToyArt.swiftUI(ToyArt.fish(c.fish), key: "fish\(c.fish)")
                    .resizable().interpolation(.none).scaledToFit().frame(width: 220, height: 146)
                Text(Fishes.all[c.fish].name).font(.title3.bold()).foregroundStyle(.white)
                Text(String(format: "%.1f 公分", c.cm)).font(.callout).foregroundStyle(.white.opacity(0.8))
                Button("好") { game.closeCard() }
                    .font(.headline)
                    .padding(.horizontal, 36).padding(.vertical, 10)
                    .background(.white.opacity(0.18), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.top, 4)
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 22).fill(Color(red: 0.08, green: 0.12, blue: 0.2).opacity(0.92)))
            .padding(30)
        }
    }

    private func badge(_ s: String) -> some View {
        Text(s).font(.caption.bold()).foregroundStyle(.black)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color.orange, in: Capsule())
    }

    // MARK: 魚的圖鑑

    private var fishBook: some View {
        let s = store.s
        return ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { game.showBook = false }
            VStack(spacing: 12) {
                Text("魚的圖鑑").font(.headline).foregroundStyle(.white)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
                    ForEach(0..<Fishes.all.count, id: \.self) { i in
                        let got = s.fishCount[i] > 0
                        VStack(spacing: 2) {
                            ToyArt.swiftUI(ToyArt.fish(i), key: "fish\(i)")
                                .resizable().interpolation(.none).scaledToFit().frame(height: 46)
                                .colorMultiply(got ? .white : .black)
                                .opacity(got ? 1 : 0.5)
                            Text(got ? Fishes.all[i].name : "？？？").font(.caption2).foregroundStyle(.white)
                            if got { Text(String(format: "%ld 條・最大 %.0f 公分", s.fishCount[i], s.fishBest[i])).font(.system(size: 9)).foregroundStyle(.white.opacity(0.6)) }
                        }
                    }
                }
                Button("關閉") { game.showBook = false }.foregroundStyle(.white.opacity(0.8)).padding(.top, 4)
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 22).fill(Color(red: 0.08, green: 0.12, blue: 0.2).opacity(0.94)))
            .padding(18)
        }
    }

    // MARK: 選種子

    private func seedPicker(_ plot: Int) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { game.seedPlot = nil }
            VStack(spacing: 12) {
                Text("要種什麼？").font(.headline).foregroundStyle(.white)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
                    ForEach(0..<Veggies.all.count, id: \.self) { c in
                        Button {
                            ToyStore.shared.plant(plot, crop: c)
                            game.say("種好了，\(Veggies.all[c].name)")
                            game.seedPlot = nil
                        } label: {
                            VStack(spacing: 2) {
                                ToyArt.swiftUI(ToyArt.veggie(c, stage: 3), key: "veg\(c)-3")
                                    .resizable().interpolation(.none).scaledToFit().frame(height: 58)
                                Text(Veggies.all[c].name).font(.caption).foregroundStyle(.white)
                                Text("約 \(Int(Veggies.all[c].hours)) 小時").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.08)))
                        }
                    }
                }
                Text("一直有水會照這個時間長好；沒水長得慢一點，不會枯掉。下雨也算澆水。")
                    .font(.caption2).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center)
                Button("取消") { game.seedPlot = nil }.foregroundStyle(.white.opacity(0.8))
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 22).fill(Color(red: 0.12, green: 0.1, blue: 0.08).opacity(0.94)))
            .padding(18)
        }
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

    // MARK: 湖邊

    static func lake(_ ctx: GraphicsContext, map: SceneMap, game: OutdoorGame, sky: SkyState, t: Double, now: Date) {
        // 水面上的反光，白天亮、晚上淡
        var glints = Path()
        for i in 0..<38 {
            let x = 20 + hash01(i, 71) * 813
            let y = 1415 + pow(hash01(i, 72), 1.5) * 180
            let on = sin(t * (0.8 + hash01(i, 73) * 1.6) + Double(i) * 1.7)
            guard on > 0.55 else { continue }
            let len = 6 + hash01(i, 74) * 14
            glints.addRect(map.rect(CGRect(x: x, y: y, width: len, height: 2.5)))
        }
        let ga = 0.35 * (sky.wDay + 0.6 * sky.wDusk) + 0.12 * sky.wNight
        ctx.fill(glints, with: .color(.white.opacity(ga * (1 - 0.6 * sky.weather.rain))))

        // 漣漪
        for (p, at) in game.ripples {
            let k = now.timeIntervalSince(at) / 2.5
            let r = CGFloat(6 + k * 46)
            let rect = CGRect(x: p.x - r, y: p.y - r * 0.32, width: r * 2, height: r * 0.64)
            ctx.stroke(Path(ellipseIn: map.rect(rect)), with: .color(.white.opacity(0.5 * (1 - k))), lineWidth: 1.4 * map.scale)
        }

        // 釣竿和線
        let base = map.pt(PlaceSpec.rodBase), tip = map.pt(PlaceSpec.rodTip)
        var rod = Path()
        rod.move(to: base); rod.addLine(to: tip)
        ctx.stroke(rod, with: .color(Color(red: 0.25, green: 0.15, blue: 0.08)), lineWidth: 6 * map.scale)
        ctx.stroke(rod, with: .color(Color(red: 0.55, green: 0.36, blue: 0.18)), lineWidth: 3 * map.scale)
        let reel = map.pt(CGPoint(x: 770, y: 1800))
        ctx.fill(Path(ellipseIn: CGRect(x: reel.x - 9 * map.scale, y: reel.y - 9 * map.scale, width: 18 * map.scale, height: 18 * map.scale)), with: .color(Color(white: 0.75)))

        let lineColor = Color.white.opacity(0.55)
        var bob: CGPoint?
        switch game.fp {
        case .idle, .done:
            var l = Path()
            l.move(to: tip)
            l.addLine(to: map.pt(CGPoint(x: PlaceSpec.rodTip.x, y: PlaceSpec.rodTip.y + 90 + CGFloat(sin(t * 1.3)) * 4)))
            ctx.stroke(l, with: .color(lineColor), lineWidth: 0.8)
        case .casting:
            let k = min(1, now.timeIntervalSince(game.phaseAt) / 0.9)
            let from = CGPoint(x: PlaceSpec.rodTip.x, y: PlaceSpec.rodTip.y + 60)
            let to = game.castTo
            let x = from.x + (to.x - from.x) * CGFloat(k)
            let y = from.y + (to.y - from.y) * CGFloat(k) - CGFloat(sin(k * .pi)) * 260
            bob = CGPoint(x: x, y: y)
        case .waiting, .bite, .reeling:
            var dip: CGFloat = CGFloat(sin(t * 2.1)) * 1.5
            if game.fp == .waiting, game.ripples.contains(where: { now.timeIntervalSince($0.1) < 0.4 }) { dip += 4 }
            if game.fp == .bite { dip += 9 + CGFloat(sin(t * 30)) * 2 }
            if game.fp == .reeling { dip += 5 }
            bob = CGPoint(x: game.bobber.x, y: game.bobber.y + dip)
        }
        if let b = bob {
            let bp = map.pt(b)
            var l = Path()
            l.move(to: tip)
            let sag: CGFloat = game.fp == .reeling ? CGFloat(1 - game.tension) * 50 : 70
            l.addQuadCurve(to: bp, control: CGPoint(x: (tip.x + bp.x) / 2, y: max(tip.y, bp.y) + sag * map.scale))
            ctx.stroke(l, with: .color(lineColor), lineWidth: 0.8)
            // 浮標：上紅下白，咬鉤的時候沉下去一半
            let s = 5 * map.scale
            ctx.fill(Path(CGRect(x: bp.x - s, y: bp.y - s * 2, width: s * 2, height: s * 2)), with: .color(Color(red: 0.92, green: 0.2, blue: 0.16)))
            if game.fp != .bite { ctx.fill(Path(CGRect(x: bp.x - s, y: bp.y, width: s * 2, height: s * 1.4)), with: .color(.white)) }
            if game.fp == .bite {
                let mark = Text("！").font(.system(size: 22, weight: .heavy)).foregroundStyle(Color.yellow)
                ctx.draw(mark, at: CGPoint(x: bp.x, y: bp.y - 30 * map.scale - 10))
            }
        }
    }

    /// 收線時右邊的兩條：線的張力（綠→紅）和拉近多少（藍）
    static func reelBars(_ ctx: GraphicsContext, size: CGSize, game: OutdoorGame) {
        let h: CGFloat = 170, w: CGFloat = 10
        let x = size.width - 34, y = size.height * 0.42
        for (i, (v, c)) in [(game.tension, Color(hue: 0.33 * (1 - game.tension), saturation: 0.85, brightness: 0.95)),
                             (min(1, game.progress), Color(red: 0.4, green: 0.7, blue: 1))].enumerated() {
            let bx = x + CGFloat(i) * 16
            let bg = Path(roundedRect: CGRect(x: bx, y: y, width: w, height: h), cornerRadius: 5)
            ctx.fill(bg, with: .color(.black.opacity(0.35)))
            let fh = h * CGFloat(v)
            ctx.fill(Path(roundedRect: CGRect(x: bx, y: y + h - fh, width: w, height: fh), cornerRadius: 5), with: .color(c))
        }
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

    // MARK: 菜園

    static func garden(_ ctx: GraphicsContext, map: SceneMap, game: OutdoorGame, sky: SkyState, t: Double, now: Date) {
        let st = ToyStore.shared
        for (i, (base, size)) in PlaceSpec.plots.enumerated() {
            // 濕的土顏色深一點
            if st.isWet(i, now: now) {
                let r = CGRect(x: base.x - size * 0.5, y: base.y - size * 0.2, width: size, height: size * 0.24)
                ctx.fill(Path(ellipseIn: map.rect(r)), with: .color(Color(red: 0.16, green: 0.09, blue: 0.05).opacity(0.38)))
            }
            let stage = st.stage(i)
            if stage >= 0 {
                let crop = st.s.plots[i].crop
                let sway = stage >= 1 ? CGFloat(sin(t * 1.3 + Double(i)) * 0.8 + sky.weather.windiness * sin(t * 3 + Double(i)) * 2) : 0
                let r = CGRect(x: base.x - size / 2 + sway, y: base.y - size, width: size, height: size)
                let img = ToyArt.swiftUI(ToyArt.veggie(crop, stage: stage), key: "veg\(crop)-\(stage)")
                var c = ctx
                if sky.wNight > 0.01 { c.opacity = 1 - 0.35 * sky.wNight }
                c.draw(img, in: map.rect(r))
                if stage == 3 {
                    // 可以收了：上面閃一閃
                    for k in 0..<3 {
                        let a = max(0, sin(t * 3 + Double(k) * 2.1 + Double(i)))
                        let p = CGPoint(x: base.x - size * 0.3 + CGFloat(k) * size * 0.3, y: base.y - size - 8 - CGFloat(k % 2) * 10)
                        ctx.fill(Path(px(p, 5, map: map)), with: .color(.white.opacity(a)))
                    }
                }
            }
        }
        // 澆水：水滴落下
        for (i, at) in game.watering {
            let (base, size) = PlaceSpec.plots[i]
            let k = now.timeIntervalSince(at) / 1.4
            for d in 0..<14 {
                let phase = (k * 2.2 + hash01(d, 91)).truncatingRemainder(dividingBy: 1)
                let x = base.x + CGFloat(hash01(d, 92) - 0.5) * size * 0.8
                let y = base.y - size - 40 + CGFloat(phase) * (size + 30)
                ctx.fill(Path(map.rect(CGRect(x: x, y: y, width: 3, height: 7))), with: .color(Color(red: 0.55, green: 0.78, blue: 1).opacity(0.85 * (1 - k))))
            }
        }
        // 收成：菜跳起來淡掉
        for (i, crop, at) in game.popping {
            let (base, size) = PlaceSpec.plots[i]
            let k = now.timeIntervalSince(at)
            let up = CGFloat(k * 90 - k * k * 30)
            var c = ctx
            c.opacity = max(0, 1 - k)
            let r = CGRect(x: base.x - size / 2, y: base.y - size - up, width: size, height: size)
            c.draw(ToyArt.swiftUI(ToyArt.veggie(crop, stage: 3), key: "veg\(crop)-3"), in: map.rect(r))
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
