// 寫實營地（晚上）：第一人稱、可以轉一整圈、抬頭看得到真正的星空。
// 圖是 Blender 算好的，手機上只負責貼圖、火焰、樹枝搖動、星星、雨和水滴，全部在 CampLook.metal 裡一次畫完。
// 資料檔（CampPano.ctex 等）不在 App 裡的時候，會自動用原本的像素場景。
import Combine
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit
import simd

// MARK: - 資料檔

nonisolated enum CampFiles {
    static let textures = ["CampPano", "CampFront", "CampInfo", "CampFire", "CampHand", "CampMallow"]

    static func url(_ name: String, _ ext: String) -> URL? { Bundle.main.url(forResource: name, withExtension: ext) }

    /// 檔案都在、手機也畫得動（iPhone X 以後）才用
    static let ready: Bool = {
        guard textures.allSatisfy({ url($0, "ctex") != nil }) else { return false }
        guard url("CampStars", "bin") != nil, url("CampTips", "bin") != nil, url("CampScene", "json") != nil else { return false }
        return MTLCreateSystemDefaultDevice()?.supportsFamily(.apple4) ?? false
    }()

    static func floats(_ name: String) -> [SIMD4<Float>] {
        guard let u = url(name, "bin"), let d = try? Data(contentsOf: u) else { return [] }
        return d.withUnsafeBytes { raw in (0..<raw.count / 16).map { raw.loadUnaligned(fromByteOffset: $0 * 16, as: SIMD4<Float>.self) } }
    }

    /// .ctex：32 位元組的表頭（CTEX、寬、高、張數、方塊大小、是不是 sRGB）＋ ASTC 資料
    static func texture(_ name: String, _ device: MTLDevice) -> MTLTexture? {
        guard let u = url(name, "ctex"), let d = try? Data(contentsOf: u, options: .mappedIfSafe), d.count > 32 else { return nil }
        func n(_ i: Int) -> Int { d.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)) } }
        let w = n(1), h = n(2), slices = n(3), block = n(4), srgb = n(5) == 1
        let formats: [Int: (MTLPixelFormat, MTLPixelFormat)] = [
            4: (.astc_4x4_ldr, .astc_4x4_srgb), 5: (.astc_5x5_ldr, .astc_5x5_srgb),
            6: (.astc_6x6_ldr, .astc_6x6_srgb), 8: (.astc_8x8_ldr, .astc_8x8_srgb),
        ]
        guard let f = formats[block] else { return nil }
        let row = (w + block - 1) / block * 16, size = row * ((h + block - 1) / block)
        guard w > 0, h > 0, slices > 0, d.count >= 32 + size * slices else { return nil }
        let t = MTLTextureDescriptor()
        t.textureType = name == "CampFire" || name == "CampMallow" ? .type2DArray : .type2D
        t.pixelFormat = srgb ? f.1 : f.0
        t.width = w; t.height = h; t.arrayLength = slices
        t.usage = .shaderRead; t.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: t) else { return nil }
        d.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<slices {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, slice: i, withBytes: base + 32 + size * i, bytesPerRow: row, bytesPerImage: size)
            }
        }
        return tex
    }
}

/// 圖層的位置（1284×2778 的座標）和火光每一張的強弱
nonisolated struct CampScene: Decodable {
    var fire: [Float]
    var hand: [Float]
    var mallow: [Float]
    var flicker: [Float]

    static func load() -> CampScene? {
        guard let u = CampFiles.url("CampScene", "json"), let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(CampScene.self, from: d)
    }
}

/// 跟 CampLook.metal 的 CampU 一模一樣的順序
nonisolated struct CampUniforms {
    var right = SIMD4<Float>(), up = SIMD4<Float>(), fwd = SIMD4<Float>()
    var fire = SIMD4<Float>(), air = SIMD4<Float>(), sky = SIMD4<Float>()
    var moon = SIMD4<Float>(), sun = SIMD4<Float>(), venus = SIMD4<Float>(), size = SIMD4<Float>()
    var star0 = SIMD4<Float>(), star1 = SIMD4<Float>(), star2 = SIMD4<Float>()
    var skyTop = SIMD4<Float>(), skyMid = SIMD4<Float>(), skyLow = SIMD4<Float>()
    var hand = SIMD4<Float>(), mallow = SIMD4<Float>(), fx = SIMD4<Float>()
}

// MARK: - 顯示卡那一邊

/// 貼圖和繪圖設定；離開場景就整個丟掉，不佔記憶體
nonisolated final class CampGPU: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let scene: CampScene
    let sky, stars, pano, smoke, flame, sparks, hand, mallow, lick, drips, rain, orb, finish: MTLRenderPipelineState
    let tPano, tFront, tInfo, tFire, tHand, tMallow: MTLTexture
    let bStars: MTLBuffer, bTips: MTLBuffer, bMore: MTLBuffer
    let starCount: Int, tipCount: Int

    static let light: MTLPixelFormat = .rgba16Float, screen: MTLPixelFormat = .bgra8Unorm

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary(), let sc = CampScene.load() else { return nil }
        device = dev; queue = q; scene = sc
        func make(_ v: String, _ f: String, last: Bool = false) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v)
            d.fragmentFunction = lib.makeFunction(name: f)
            guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
            d.colorAttachments[0].pixelFormat = CampGPU.light
            d.colorAttachments[1].pixelFormat = CampGPU.screen
            if last {
                d.colorAttachments[0].writeMask = []
            } else {
                // 顏色都已經乘過透明度；只發光的東西透明度是 0，等於直接加上去
                d.colorAttachments[1].writeMask = []
                let c = d.colorAttachments[0]!
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? dev.makeRenderPipelineState(descriptor: d)
        }
        guard let p1 = make("campFull", "campSky"), let p2 = make("campStarV", "campStarF"), let p3 = make("campFull", "campPano"),
              let p4 = make("campSmokeV", "campSmokeF"), let p5 = make("campFlameV", "campFlame"), let p6 = make("campSparkV", "campGlowF"),
              let p7 = make("campLayerV", "campHand"), let p8 = make("campLayerV", "campMallow"), let p9 = make("campLayerV", "campLick"),
              let p10 = make("campDripV", "campDripF"), let p11 = make("campRainV", "campGlowF"), let p12 = make("campOrbV", "campOrbF"),
              let p13 = make("campFull", "campFinish", last: true) else { return nil }
        sky = p1; stars = p2; pano = p3; smoke = p4; flame = p5; sparks = p6; hand = p7; mallow = p8; lick = p9; drips = p10; rain = p11; orb = p12; finish = p13

        guard let a = CampFiles.texture("CampPano", dev), let b = CampFiles.texture("CampFront", dev), let c = CampFiles.texture("CampInfo", dev),
              let f = CampFiles.texture("CampFire", dev), let h = CampFiles.texture("CampHand", dev), let m = CampFiles.texture("CampMallow", dev) else { return nil }
        tPano = a; tFront = b; tInfo = c; tFire = f; tHand = h; tMallow = m

        let st = CampFiles.floats("CampStars"), tp = CampFiles.floats("CampTips")
        starCount = st.count; tipCount = tp.count / 2
        let one = MemoryLayout<SIMD4<Float>>.stride
        guard starCount > 0, tipCount > 0,
              let s1 = dev.makeBuffer(bytes: st, length: st.count * one),
              let s2 = dev.makeBuffer(bytes: Array(tp[0..<tipCount]), length: tipCount * one),
              let s3 = dev.makeBuffer(bytes: Array(tp[tipCount..<(tipCount * 2)]), length: tipCount * one) else { return nil }
        bStars = s1; bTips = s2; bMore = s3
    }
}

// MARK: - 這個場景目前的樣子（轉到哪裡、手指在做什麼）

@MainActor
final class CampLook: ObservableObject {
    // 視角（度）：yaw 往右是正、pitch 往上是正
    static let home = SIMD2<Double>(0, -14)
    static let halfFOV = 19.5
    static let pitchRange = -20.0...86.0
    var yaw = CampLook.home.x, pitch = CampLook.home.y
    var speed = SIMD2<Double>(0, 0)        // 放開之後繼續滑的速度（度／秒）
    var turning = false

    let game: OutdoorGame
    let venus: VenusCall
    var size = CGSize(width: 402, height: 874)
    var paused = false

    // 手指
    enum Touch { case none, wait, turn, venus, roast, ignore }
    var touch: Touch = .none
    private var touchStart = Date(), startPoint = CGPoint.zero, lastPoint = CGPoint.zero, lastMove = Date()

    // 天氣和火
    private(set) var sky: SkyState
    private var skyAt = Date.distantPast
    private var rain = 0.0, wind = 0.1, cloud = 0.2, fog = 0.0, wet = 0.0, dripClock = 0.0, dripCycle = 8.0
    private var fuel = 0.7, reach = 0.0, bright = 1.0
    private var eatAt = Date.distantPast, eaten = 0.0, wasRoasting = false, lastToast = 0.0
    private(set) var clock = 0.0
    private var last = CACurrentMediaTime(), firstFrame = true
    private(set) var fade = 0.0
    private var frameTime = 1.0 / 60.0
    var broken: () -> Void = {}            // 圖讀不進來：換回原本的畫面

    /// 金星平常待的地方：正前方兩棵樹中間的天空
    static let venusSpot = CampLook.direction(yaw: 0.6, pitch: 15.5)

    init(game: OutdoorGame, venus: VenusCall) {
        self.game = game
        self.venus = venus
        sky = CampLook.skyNow()
        rain = sky.weather.rain; wet = min(1, rain * 1.5); cloud = sky.weather.cloud; wind = sky.weather.windiness; fog = sky.weather.fog
        fuel = ToyStore.shared.fuel
    }

    /// 現在的天空；設定裡開了「預覽」就用預覽的時間和天氣
    static func skyNow() -> SkyState {
        let d = UserDefaults.standard
        var date = Date()
        if d.bool(forKey: "homePreview") {
            date = Calendar.current.startOfDay(for: date).addingTimeInterval((d.object(forKey: "homePreviewHour") as? Double ?? 18.5) * 3600)
        }
        return SkyState(date: date, weather: WeatherNow.preview(d.string(forKey: "homePreviewWeather") ?? "real", real: WeatherStore.shared.now))
    }
    /// 夠黑了才用寫實的晚上（太陽在地平線下大約 9 度）
    static func isNight() -> Bool { skyNow().wNight > 0.8 }

    // MARK: 角度和螢幕互換

    static func direction(yaw: Double, pitch: Double) -> SIMD3<Double> {
        let y = yaw * .pi / 180, p = pitch * .pi / 180
        let k: Double = cos(p)
        return SIMD3<Double>(sin(y) * k, cos(y) * k, sin(p))
    }
    var forward: SIMD3<Double> { Self.direction(yaw: yaw, pitch: pitch) }
    var right: SIMD3<Double> { let y = yaw * .pi / 180; return SIMD3(cos(y), -sin(y), 0) }
    var up: SIMD3<Double> { simd_cross(right, forward) }
    var tanX: Double { tan(Self.halfFOV * .pi / 180) }
    var tanY: Double { tanX * Double(size.height) / max(1, Double(size.width)) }

    func ray(_ p: CGPoint) -> SIMD3<Double> {
        let nx: Double = Double(p.x) / Double(size.width) * 2 - 1, ny: Double = 1 - Double(p.y) / Double(size.height) * 2
        let r: SIMD3<Double> = right * (nx * tanX), v: SIMD3<Double> = up * (ny * tanY)
        let d: SIMD3<Double> = forward + r + v
        return simd_normalize(d)
    }
    func screen(_ d: SIMD3<Double>) -> CGPoint {
        let w = simd_dot(d, forward)
        let x = simd_dot(d, right) / tanX, y = simd_dot(d, up) / tanY
        guard w > 0.05 else {
            // 在背後：放到螢幕外那一側，讓她從那邊飛進來
            return CGPoint(x: x >= 0 ? size.width + 120 : -120, y: size.height * 0.3)
        }
        let px: Double = (x / w + 1) / 2 * Double(size.width), py: Double = (1 - y / w) / 2 * Double(size.height)
        return CGPoint(x: px, y: py)
    }
    var venusHome: CGPoint { screen(Self.venusSpot) }
    private func isSky(_ p: CGPoint) -> Bool { ray(p).z > 0.07 }
    private func atFire(_ p: CGPoint) -> Bool {
        let c = simd_normalize(SIMD3<Double>(0.02, 1.55, -0.80))
        return simd_dot(ray(p), c) > cos(10.5 * .pi / 180)
    }
    /// 火看得到的時候才能烤
    private var facingFire: Bool { simd_dot(forward, Self.direction(yaw: 0, pitch: -18)) > cos(34 * .pi / 180) }

    // MARK: 手指

    func began(_ p: CGPoint, talk: Talk) {
        touchStart = Date(); startPoint = p; lastPoint = p; lastMove = Date()
        speed = .zero
        if talk.typingOpen { touch = .ignore; return }
        if (venus.phase == .flying && !venus.released) || venus.phase == .circling { touch = .venus; return }
        // 直接按在金星身上：馬上叫她
        let v = venus.phase == .home ? venusHome : venus.current
        if hypot(p.x - v.x, p.y - v.y) < 40 { callVenus(p, talk); return }
        touch = .wait
    }

    private func callVenus(_ p: CGPoint, _ talk: Talk) {
        touch = .venus
        venus.press(p, home: venusHome)
        if talk.active { talk.stop() }
    }

    func moved(_ p: CGPoint) {
        switch touch {
        case .wait:
            if hypot(p.x - startPoint.x, p.y - startPoint.y) > 9 { touch = .turn; turning = true; lastPoint = p; lastMove = Date() }
        case .turn:
            let k = Self.halfFOV * 2 / Double(size.width) * 1.3
            let wide: Double = max(0.35, cos(pitch * .pi / 180))
            let dx: Double = -Double(p.x - lastPoint.x) * k / wide
            let dy: Double = Double(p.y - lastPoint.y) * k
            turn(dx, dy)
            let dt = max(0.004, Date().timeIntervalSince(lastMove))
            let v = SIMD2<Double>(dx / dt, dy / dt)
            speed = speed * 0.6 + v * 0.4
            lastPoint = p; lastMove = Date()
        case .venus:
            venus.move(p)
        default: break
        }
    }

    func ended(_ p: CGPoint, talk: Talk) {
        defer { touch = .none; turning = false }
        switch touch {
        case .wait:
            // 很快點一下：點到火堆就加柴
            if atFire(p) { let f = game.fireBase; game.ended(CGPoint(x: f.x, y: f.y - 40)) }
        case .turn:
            if Date().timeIntervalSince(lastMove) > 0.08 { speed = .zero }
            speed = simd_clamp(speed, SIMD2(-260, -200), SIMD2(260, 200))
        case .venus:
            guard (venus.phase == .flying && !venus.released) || venus.phase == .circling else { return }
            venus.move(p)
            venus.release()
            talk.begin()
        case .roast:
            game.ended(CGPoint(x: 0, y: 1840))
        default: break
        }
    }

    /// 手勢被系統拿走（來電、控制中心、通知）：放開手上的東西
    func cancelled() {
        if touch == .venus, (venus.phase == .flying && !venus.released) || venus.phase == .circling { venus.release(); venus.goHome() }
        if touch == .roast { game.ended(CGPoint(x: 0, y: 1840)) }
        touch = .none; turning = false; speed = .zero
    }

    private func turn(_ dx: Double, _ dy: Double) {
        yaw += dx
        if yaw > 180 { yaw -= 360 } else if yaw < -180 { yaw += 360 }
        pitch = min(Self.pitchRange.upperBound, max(Self.pitchRange.lowerBound, pitch + dy))
    }

    // MARK: 每一格

    var moving: Bool { turning || abs(speed.x) + abs(speed.y) > 0.5 }

    @discardableResult
    func step(talk: Talk) -> Double {
        let nowT = CACurrentMediaTime()
        let dt = firstFrame ? 1.0 / 60.0 : min(0.1, max(0, nowT - last))
        last = nowT; firstFrame = false
        frameTime = dt
        clock += dt
        fade = min(1, fade + dt / 0.7)
        let now = Date()
        if now.timeIntervalSince(skyAt) > 1 { sky = Self.skyNow(); skyAt = now }

        // 按住不動：天空叫金星，地上烤棉花糖
        if touch == .wait, now.timeIntervalSince(touchStart) > 0.35 {
            if isSky(startPoint) { callVenus(startPoint, talk) }
            else if facingFire { touch = .roast; game.began(CGPoint(x: 0, y: 1840), sky: sky); game.touchAt = touchStart }
            else { touch = .ignore }
        }
        if !turning {
            turn(speed.x * dt, speed.y * dt)
            speed *= exp(-dt * 3.4)
            if abs(speed.x) + abs(speed.y) < 0.5 { speed = .zero }
        }
        game.step(now: now, sky: sky)

        // 天氣慢慢變；雨停了樹枝還會滴一陣子
        let w = sky.weather, ease = 1 - exp(-dt / 3)
        rain += (w.rain - rain) * ease; wind += (w.windiness - wind) * ease
        cloud += (w.cloud - cloud) * ease; fog += (w.fog - fog) * ease
        if rain > 0.05 {
            let full: Double = min(1, rain * 1.5)
            wet += (full - wet) * (1 - exp(-dt / 20))
        } else {
            wet = max(0, wet - dt / 150)
        }
        let dry: Double = 1 - min(1, rain * 1.3)
        dripCycle = 3.2 + 9 * dry * (1.4 - 0.6 * wet)
        dripClock += dt / dripCycle
        fuel += (ToyStore.shared.fuel - fuel) * (1 - exp(-dt / 0.8))

        // 手：烤的時候伸過去，平常縮回來一點；吃完放下去再拿一顆新的
        if wasRoasting, !game.roasting { eatAt = now; eaten = lastToast }
        wasRoasting = game.roasting
        if game.roasting { lastToast = game.toast }
        reach += ((game.roasting ? 1 : 0) - reach) * (1 - exp(-dt / 0.28))
        return dt
    }

    func uniforms(drawable: CGSize, scene: CampScene, talk: Talk) -> CampUniforms {
        var u = CampUniforms()
        let t = clock
        func v(_ a: SIMD3<Double>, _ w: Double) -> SIMD4<Float> { SIMD4(Float(a.x), Float(a.y), Float(a.z), Float(w)) }
        func f(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> SIMD4<Float> { SIMD4(Float(a), Float(b), Float(c), Float(d)) }
        u.right = v(right, tanX); u.up = v(up, tanY); u.fwd = v(forward, t.truncatingRemainder(dividingBy: 14400))     // 開一整晚數字也不會大到抖動

        // 火：柴多就大、下雨縮小、剛加柴會竄高
        let burstAge = Date().timeIntervalSince(game.burstAt)
        let burst = max(0, 1 - burstAge / 1.6)
        let size: Double = (0.65 + 0.5 * fuel) * (1 - 0.3 * rain) / 0.95
        let n = max(1, scene.flicker.count), frame = Int(t * 30) % n
        let flick = scene.flicker.isEmpty ? 1 : Double(scene.flicker[frame])
        // 眼睛適應：轉到暗的那一邊會慢慢亮一點
        let toFire = simd_dot(forward, Self.direction(yaw: 0, pitch: -14))
        let facing: Double = min(1, max(0, (toFire - 0.05) / 0.75))
        let want: Double = pow(2.0, 1.35 * (1 - facing))
        bright += (want - bright) * (1 - exp(-frameTime * 3))
        let hot: Double = min(1.6, size * flick * (1 + 0.5 * burst)), tall: Double = size * (1 + 0.35 * burst), wide: Double = 0.6 + 0.42 * size
        u.fire = f(hot, tall, wide, bright * fade)
        u.air = f(min(1, 0.10 + wind), rain, fog, wet)
        let bolt = sky.weather.thunder ? Self.lightning(t) : 0
        u.sky = f(sky.starAlpha, cloud, bolt, Double(drawable.width) / 1284)

        let moon = Self.sphere(sky.moon.pos)
        u.moon = v(moon, sky.moon.pos.alt > -1 ? sky.moon.lit : -1)
        u.sun = v(Self.sphere(sky.sun), (t * 7.3).truncatingRemainder(dividingBy: 1))
        let dw = Double(drawable.width), dh = Double(drawable.height)
        u.size = f(dw, dh, 1 / dw, 1 / dh)

        // 赤道座標的三個軸現在指向哪裡（三列）
        let ax = Self.sphere(Astro.horizon(ra: 0, dec: 0, lst: sky.lst)), ay = Self.sphere(Astro.horizon(ra: 90, dec: 0, lst: sky.lst)), az = Self.sphere(Astro.horizon(ra: 0, dec: 90, lst: sky.lst))
        u.star0 = f(ax.x, ay.x, az.x, dripCycle); u.star1 = f(ax.y, ay.y, az.y, 0); u.star2 = f(ax.z, ay.z, az.z, 0)
        u.skyTop = Self.linear(sky.skyTop); u.skyMid = Self.linear(sky.skyMid); u.skyLow = Self.linear(sky.skyHorizon)

        let ate = Date().timeIntervalSince(eatAt)
        let down = ate < 0.55 ? smooth(0, 0.55, ate) : 1 - smooth(0.9, 1.7, ate)
        let idle = 1 - reach
        let s1: Double = sin(t * 0.9), s2: Double = sin(t * 1.3), s3: Double = sin(t * 0.7)
        let hx: Double = 70 * idle + 2.5 * s1 + 60 * down
        let hy: Double = 95 * idle + 4 * s2 + 1500 * down
        let hr: Double = 0.045 * idle + 0.004 * s3
        u.hand = f(hx, hy, hr, down > 0.98 ? 0 : 1)
        // 五個階段：生的、微黃、金黃、焦糖、烤焦
        let k = game.roasting ? game.toast : (ate < 0.6 ? eaten : 0)
        let marks: [Double] = [0, 0.28, 0.5, 0.8, 1.0]
        var s = 0
        while s < 3, k > marks[s + 1] { s += 1 }
        let m = min(1, max(0, (k - marks[s]) / (marks[s + 1] - marks[s])))
        u.mallow = f(Double(s), Double(s + 1), m, Double(frame))
        let smoke: Double = 0.5 * (1 - rain) + 0.4 * burst, falling: Double = min(1, rain * 1.6)
        u.fx = f(min(99, burstAge), smoke, falling, dripClock.truncatingRemainder(dividingBy: 4096))

        // 金星（她是角色，不照真的位置）
        let p = venus.position(now: Date(), home: venusHome)
        let vx: Double = Double(p.x) / Double(self.size.width) * 2 - 1, vy: Double = 1 - Double(p.y) / Double(self.size.height) * 2
        u.venus = f(vx, vy, talk.level, sky.venusWarm)
        return u
    }

    /// 棉花糖著火了
    var burning: Bool { game.roasting && game.toast > 1.05 }

    /// 方位、仰角 → 場景裡的方向（場景正前方朝西南 220 度，跟原本一樣）
    static func sphere(_ p: Astro.HorizonPos) -> SIMD3<Double> { direction(yaw: p.az - 220, pitch: p.alt) }
    static func linear(_ c: RGB) -> SIMD4<Float> {
        func l(_ x: Double) -> Float {
            let y: Double = x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            return Float(y * 1.3)
        }
        return SIMD4<Float>(l(c.r), l(c.g), l(c.b), 0)
    }
    /// 跟原本場景、雷聲（Ambience）同一組時間，閃完 1～4 秒才聽到雷
    static func lightning(_ t: Double) -> Double {
        let k = Int(t / 9)
        guard hash01(k, 51) > 0.35 else { return 0 }
        let x = t - Double(k) * 9 - hash01(k, 52) * 6
        guard x > 0, x < 0.7 else { return 0 }
        let z: Double = (x - 0.18) * 16
        return exp(-x * 9) + 0.7 * exp(-z * z)
    }
}

// MARK: - 畫面

final class CampUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private var gpu: CampGPU?
    private var link: CADisplayLink?
    private var light: MTLTexture?
    private let look: CampLook
    private let inFlight = DispatchSemaphore(value: 2)
    private var rate: Float = 0

    init(look: CampLook) {
        self.look = look
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = .black
        isUserInteractionEnabled = false          // 手勢由 SwiftUI 那一層處理
        metal.pixelFormat = CampGPU.screen
        metal.framebufferOnly = true
        metal.isOpaque = true
        metal.maximumDrawableCount = 2            // 少一張全螢幕的暫存
        metal.allowsNextDrawableTimeout = true
        // 貼圖在背景讀，讀好再淡入
        Task { [weak self] in
            let g = await Task.detached(priority: .userInitiated) { CampGPU() }.value
            self?.start(g)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 沒有用到") }

    private func start(_ g: CampGPU?) {
        guard !stopped else { return }
        guard let g else { look.broken(); return }
        gpu = g
        metal.device = g.device
        resize()
        let l = CADisplayLink(target: CampTick(self), selector: #selector(CampTick.tick))
        l.add(to: .main, forMode: .common)
        link = l
        setRate()
    }

    private var stopped = false, hot = false
    func stop() {
        stopped = true
        link?.invalidate(); link = nil
        gpu = nil; light = nil
    }

    override func layoutSubviews() { super.layoutSubviews(); resize() }

    /// 用 2.6 倍畫（螢幕是 3 倍）：看不出差別，少三成的像素；手機燙的時候再少一點
    private func resize() {
        guard bounds.width > 0 else { return }
        look.size = bounds.size
        let k = min(traitCollection.displayScale, 3) * (hot ? 0.67 : 0.867)
        let s = CGSize(width: (bounds.width * k).rounded(), height: (bounds.height * k).rounded())
        if metal.drawableSize != s { metal.drawableSize = s; light = nil }
    }

    /// 轉的時候越順越好；停著看火每秒 30 張就夠，省電也不燙
    private func setRate() {
        let warm = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if warm != hot { hot = warm; resize() }        // 變燙、降溫的時候都要重算大小
        let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        let talk = Talk.shared
        var r: Float = 30
        if look.moving { r = hot || saving ? 60 : 120 }
        else if talk.voicing, look.touch == .none { r = 15 }        // 她在換聲：把手機讓給她
        else if look.venus.phase == .flying || look.venus.phase == .returning { r = 60 }
        if r != rate, let link {
            rate = r
            link.preferredFrameRateRange = r > 60 ? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120) : CAFrameRateRange(minimum: min(r, 15), maximum: r, preferred: r)
        }
    }

    fileprivate func draw() {
        guard let gpu, !look.paused, bounds.width > 0 else { return }
        setRate()
        guard inFlight.wait(timeout: .now()) == .success else { return }
        look.step(talk: Talk.shared)
        guard let drawable = metal.nextDrawable(), let cmd = gpu.queue.makeCommandBuffer() else { inFlight.signal(); return }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        if light == nil || light?.width != drawable.texture.width || light?.height != drawable.texture.height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CampGPU.light, width: drawable.texture.width, height: drawable.texture.height, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .memoryless             // 只存在顯示卡的暫存裡，不佔記憶體
            light = gpu.device.makeTexture(descriptor: d)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = light
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .dontCare
        pass.colorAttachments[1].texture = drawable.texture
        pass.colorAttachments[1].loadAction = .dontCare
        pass.colorAttachments[1].storeAction = .store
        guard light != nil, let e = cmd.makeRenderCommandEncoder(descriptor: pass) else { inFlight.signal(); return }

        var u = look.uniforms(drawable: size, scene: gpu.scene, talk: Talk.shared)
        e.setVertexBytes(&u, length: MemoryLayout<CampUniforms>.stride, index: 0)
        e.setFragmentBytes(&u, length: MemoryLayout<CampUniforms>.stride, index: 0)
        func rect(_ r: [Float]) -> SIMD4<Float> { r.count == 4 ? SIMD4(r[0], r[1], r[2], r[3]) : SIMD4() }
        func quads(_ p: MTLRenderPipelineState, _ n: Int = 1) {
            e.setRenderPipelineState(p)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: n)
        }
        func full(_ p: MTLRenderPipelineState) {
            e.setRenderPipelineState(p)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        full(gpu.sky)
        if u.sky.x > 0.01 {
            e.setRenderPipelineState(gpu.stars)
            e.setVertexBuffer(gpu.bStars, offset: 0, index: 1)
            e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: gpu.starCount)
        }
        e.setFragmentTexture(gpu.tPano, index: 0); e.setFragmentTexture(gpu.tFront, index: 1); e.setFragmentTexture(gpu.tInfo, index: 2)
        full(gpu.pano)

        // 火和手只有朝前面的時候才畫
        if u.fwd.y > 0.15 {
            quads(gpu.smoke, 10)
            var r = rect(gpu.scene.fire)
            e.setVertexBytes(&r, length: 16, index: 1); e.setFragmentBytes(&r, length: 16, index: 1)
            e.setFragmentTexture(gpu.tFire, index: 0)
            quads(gpu.flame)
            quads(gpu.sparks, u.fx.x < 3 ? 150 : 40)
            var move = u.hand
            e.setVertexBytes(&move, length: 16, index: 2)
            r = rect(gpu.scene.hand)
            e.setVertexBytes(&r, length: 16, index: 1)
            e.setFragmentTexture(gpu.tHand, index: 0)
            quads(gpu.hand)
            r = rect(gpu.scene.mallow)
            e.setVertexBytes(&r, length: 16, index: 1)
            e.setFragmentTexture(gpu.tMallow, index: 0)
            quads(gpu.mallow)
            if look.burning {
                r = SIMD4(r.x + r.z * 0.1, r.y - r.w * 0.75, r.z * 0.8, r.w * 1.25)
                e.setVertexBytes(&r, length: 16, index: 1)
                e.setFragmentTexture(gpu.tFire, index: 0)
                quads(gpu.lick)
            }
        }
        if u.air.w > 0.01 {
            e.setVertexBuffer(gpu.bTips, offset: 0, index: 1); e.setVertexBuffer(gpu.bMore, offset: 0, index: 2)
            quads(gpu.drips, gpu.tipCount * 2)
        }
        if u.air.y > 0.02 { quads(gpu.rain, 2600) }
        quads(gpu.orb)
        full(gpu.finish)
        e.endEncoding()
        cmd.present(drawable)
        let sem = inFlight
        cmd.addCompletedHandler { @Sendable _ in sem.signal() }
        cmd.commit()
    }
}

/// CADisplayLink 會抓著目標不放，中間隔一層才能正常釋放
@MainActor
private final class CampTick: NSObject {
    weak var view: CampUIView?
    init(_ v: CampUIView) { view = v }
    @objc func tick() { view?.draw() }
}

private struct CampMetalView: UIViewRepresentable {
    let look: CampLook
    func makeUIView(context: Context) -> CampUIView { CampUIView(look: look) }
    func updateUIView(_ v: CampUIView, context: Context) {}
    static func dismantleUIView(_ v: CampUIView, coordinator: ()) { v.stop() }
}

// MARK: - 放進 OutdoorView 的那一層

struct CampNightView: View {
    @ObservedObject private var talk = Talk.shared
    @StateObject private var look: CampLook
    @Environment(\.scenePhase) private var scenePhase
    @State private var down = false
    @GestureState private var pressing = false
    private let broken: () -> Void

    init(game: OutdoorGame, venus: VenusCall, broken: @escaping () -> Void = {}) {
        self.broken = broken
        _look = StateObject(wrappedValue: CampLook(game: game, venus: venus))
    }

    var body: some View {
        CampMetalView(look: look)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, s, _ in s = true }
                    .onChanged { g in
                        if !down { down = true; look.began(g.startLocation, talk: talk) }
                        look.moved(g.location)
                    }
                    .onEnded { g in
                        down = false
                        look.ended(g.location, talk: talk)
                    }
            )
            .onChange(of: pressing) { _, p in
                // 沒有放開就不見了＝被系統拿走
                if !p, down { down = false; look.cancelled() }
            }
            .overlay(alignment: .topLeading) { bubble }
            .ignoresSafeArea()
            .onChange(of: scenePhase, initial: true) { _, p in look.paused = p != .active }
            .onAppear {
                look.broken = broken
                look.game.hint = "拖著畫面轉頭看；點火堆加柴；按住地上烤棉花糖"
            }
            .task {
                while !Task.isCancelled {
                    tick()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
    }

    /// 每秒一次：環境聲、聊完之後送金星回家
    private func tick() {
        guard scenePhase == .active else { return }
        let now = Date()
        if look.venus.phase == .resting, !talk.active, let e = talk.endedAt, now.timeIntervalSince(e) > 8 { look.venus.goHome() }
        Ambience.shared.update(weather: look.sky.weather, night: look.sky.wNight, t: look.clock, talk: talk.phase)
        Ambience.shared.setPlace(fire: 0.4 + 0.6 * ToyStore.shared.fuel, water: 0)
    }

    /// 金星旁邊的一句話；沒話的時候什麼都不畫
    private var bubble: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { tl in
            let age = tl.date.timeIntervalSince(look.game.bubbleAt)
            if !look.game.bubble.isEmpty, age >= 0, age < 3.5 {
                let p = look.venus.current
                let x = min(look.size.width - 90, max(90, p.x)), y = min(look.size.height - 200, max(130, p.y - 44))
                Text(look.game.bubble)
                    .font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                    .fixedSize()
                    .opacity(min(1, age * 5) * min(1, (3.5 - age) * 2))
                    .position(x: x, y: y)
            }
        }
        .allowsHitTesting(false)
    }
}
