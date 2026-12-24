// 寫實的主畫面（晚上）：第一人稱坐在書桌前，可以轉一整圈看整間房間，窗外是真正的星空和城市。
// 圖是 Blender 算好的，手機上只負責貼圖、檯燈和火光的變化、樹和藤蔓、星星、雨、時鐘，全部在 HomeLook.metal 裡一次畫完。
// 資料檔（HomePano.ctex 等）不在 App 裡的時候，會自動用原本的像素主畫面。
import Combine
import Foundation
import Metal
import QuartzCore
import SwiftUI
import UIKit
import simd

// MARK: - 資料檔

nonisolated enum HomeFiles {
    static let textures = ["HomePano", "HomeFront", "HomeInfo", "HomeFrontInfo", "HomeCity", "HomePlant", "HomeShade", "HomeToys", "HomeToyInfo", "HomeFlame"]

    static func url(_ name: String, _ ext: String) -> URL? { Bundle.main.url(forResource: name, withExtension: ext) }

    /// 檔案都在、手機也畫得動（iPhone X 以後）才用
    static let ready: Bool = {
        guard textures.allSatisfy({ url($0, "ctex") != nil }) else { return false }
        guard url("HomeStars", "bin") != nil, HomeScene.load() != nil else { return false }
        return MTLCreateSystemDefaultDevice()?.supportsFamily(.apple4) ?? false
    }()

    static func stars() -> [SIMD4<Float>] {
        guard let u = url("HomeStars", "bin"), let d = try? Data(contentsOf: u) else { return [] }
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
        guard let f = formats[block], w > 0, h > 0, slices > 0 else { return nil }
        let row = (w + block - 1) / block * 16, size = row * ((h + block - 1) / block)
        guard d.count >= 32 + size * slices else { return nil }
        let t = MTLTextureDescriptor()
        t.textureType = name == "HomeFlame" ? .type2DArray : .type2D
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

/// 小營火在正面那張（1284×2778）裡的範圍和碰撞用的外形
nonisolated struct HomeScene: Decodable {
    var toy: [Float]             // x、y、寬、高
    var hull: [[Double]]         // 外形的點，從範圍的中心算起
    var rest: Double             // 放在桌上時最底下那條線的 y

    static func load() -> HomeScene? {
        guard let u = HomeFiles.url("HomeScene", "json"), let d = try? Data(contentsOf: u), let s = try? JSONDecoder().decode(HomeScene.self, from: d),
              s.toy.count == 4, s.hull.count >= 3, s.hull.allSatisfy({ $0.count == 2 }) else { return nil }
        return s
    }
}

/// 跟 HomeLook.metal 的 HomeU 一模一樣的順序
nonisolated struct HomeUniforms {
    var right = SIMD4<Float>(), up = SIMD4<Float>(), fwd = SIMD4<Float>()
    var light = SIMD4<Float>(), air = SIMD4<Float>(), sky = SIMD4<Float>()
    var moon = SIMD4<Float>(), sun = SIMD4<Float>(), venus = SIMD4<Float>(), size = SIMD4<Float>()
    var star0 = SIMD4<Float>(), star1 = SIMD4<Float>(), star2 = SIMD4<Float>()
    var dusk0 = SIMD4<Float>(), dusk1 = SIMD4<Float>(), dusk2 = SIMD4<Float>()
    var toy = SIMD4<Float>()
    var clock = SIMD4<Float>(), temp = SIMD4<Float>(), flame = SIMD4<Float>()
}

// MARK: - 顯示卡那一邊

/// 貼圖和繪圖設定；離開主畫面就整個丟掉，不佔記憶體
nonisolated final class HomeGPU: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let scene: HomeScene
    let sky, stars, city, rain, room, clock, toy, flame, plant, orb, finish: MTLRenderPipelineState
    let tPano, tFront, tInfo, tFrontInfo, tCity, tPlant, tShade, tToys, tToyInfo, tFlame: MTLTexture
    let bStars: MTLBuffer
    let starCount: Int

    static let light: MTLPixelFormat = .rgba16Float, screen: MTLPixelFormat = .bgra8Unorm

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let lib = dev.makeDefaultLibrary(), let sc = HomeScene.load() else { return nil }
        device = dev; queue = q; scene = sc
        func make(_ v: String, _ f: String, last: Bool = false) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v)
            d.fragmentFunction = lib.makeFunction(name: f)
            guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
            d.colorAttachments[0].pixelFormat = HomeGPU.light
            d.colorAttachments[1].pixelFormat = HomeGPU.screen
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
        guard let p1 = make("homeFull", "homeSky"), let p2 = make("homeStarV", "homeStarF"), let p3 = make("homeFull", "homeCity"),
              let p4 = make("homeRainV", "homeRainF"), let p5 = make("homeFull", "homeRoom"), let p6 = make("homeClockV", "homeClockF"),
              let p7 = make("homeToyV", "homeToyF"), let p8 = make("homeFlameV", "homeFlameF"), let p10 = make("homeFull", "homePlant"), let p11 = make("homeOrbV", "homeOrbF"), let p12 = make("homeFull", "homeFinish", last: true) else { return nil }
        sky = p1; stars = p2; city = p3; rain = p4; room = p5; clock = p6; toy = p7; flame = p8; plant = p10; orb = p11; finish = p12

        var t: [MTLTexture] = []
        for n in HomeFiles.textures {
            guard let x = HomeFiles.texture(n, dev) else { return nil }
            t.append(x)
        }
        tPano = t[0]; tFront = t[1]; tInfo = t[2]; tFrontInfo = t[3]; tCity = t[4]; tPlant = t[5]; tShade = t[6]; tToys = t[7]; tToyInfo = t[8]; tFlame = t[9]

        let st = HomeFiles.stars()
        starCount = st.count
        guard starCount > 0, let b = dev.makeBuffer(bytes: st, length: st.count * MemoryLayout<SIMD4<Float>>.stride) else { return nil }
        bStars = b
    }
}

// MARK: - 桌上的小營火：拿起來會晃、放開掉回桌上、甩出去會飛

/// 座標是「正面那張 ÷ unit」，y 往下，0＝桌面
@MainActor
private final class HomeToyBody: NSObject, UIDynamicItem {
    var center: CGPoint
    let bounds: CGRect
    var transform: CGAffineTransform = .identity
    private let hull: UIBezierPath

    init(center: CGPoint, size: CGSize, hull points: [CGPoint]) {
        self.center = center
        bounds = CGRect(origin: .zero, size: size)
        let p = UIBezierPath()
        for (i, q) in points.enumerated() { if i == 0 { p.move(to: q) } else { p.addLine(to: q) } }
        p.close()
        hull = p
        super.init()
    }
    var collisionBoundsType: UIDynamicItemCollisionBoundsType { .path }
    var collisionBoundingPath: UIBezierPath { hull }
    var angle: CGFloat { atan2(transform.b, transform.a) }
}

@MainActor
final class HomeToy {
    static let unit: CGFloat = 3.2            // 正面那張幾個像素算一點（跟螢幕上的點差不多大）
    private let scene: HomeScene
    private let body: HomeToyBody
    private let home: CGPoint                  // 原本擺的位置
    private let animator = UIDynamicAnimator()
    private let motion: UIDynamicItemBehavior
    private let behaviors: [UIDynamicBehavior]
    private var holder: UIAttachmentBehavior?
    private var finger = CGPoint.zero, start = CGPoint.zero, grabbedAt = Date()
    private var held = false, running = false, saved = true, righting = false
    private(set) var lifted = false
    private var stillSince: Date?

    init(scene sc: HomeScene) {
        scene = sc
        let u = Self.unit, r = sc.toy.map { CGFloat($0) }
        let c = CGPoint(x: (r[0] + r[2] / 2) / u, y: (r[1] + r[3] / 2 - CGFloat(sc.rest)) / u)
        let b = HomeToyBody(center: c, size: CGSize(width: r[2] / u, height: r[3] / u), hull: sc.hull.map { CGPoint(x: CGFloat($0[0]) / u, y: CGFloat($0[1]) / u) })
        // 上次放在哪裡；怪怪的數字就不用
        if let k = UserDefaults.standard.object(forKey: "homeRealCampX") as? Double, k.isFinite {
            let half: CGFloat = b.bounds.width / 2, x: CGFloat = c.x + CGFloat(k)
            b.center = CGPoint(x: min(395 - half, max(6 + half, x)), y: c.y)
        }
        let g = UIGravityBehavior(items: [b])
        g.magnitude = 2.1
        let hit = UICollisionBehavior(items: [b])
        hit.addBoundary(withIdentifier: "desk" as NSString, from: CGPoint(x: -200, y: 0), to: CGPoint(x: 600, y: 0))
        hit.addBoundary(withIdentifier: "left" as NSString, from: CGPoint(x: 6, y: 0), to: CGPoint(x: 6, y: -3000))
        hit.addBoundary(withIdentifier: "right" as NSString, from: CGPoint(x: 395, y: 0), to: CGPoint(x: 395, y: -3000))
        let m = UIDynamicItemBehavior(items: [b])
        m.elasticity = 0.25; m.friction = 0.6; m.resistance = 0.15; m.angularResistance = 0.6
        body = b; home = c; motion = m; behaviors = [g, hit, m]
    }
    var moving: Bool { running || righting }

    /// 平常不跑物理；拿起來的時候才開始，停下來就關掉
    private func wake() {
        stillSince = nil; saved = false; righting = false
        guard !running else { return }
        running = true
        for b in behaviors { animator.addBehavior(b) }
        animator.updateItem(usingCurrentState: body)       // 從現在的位置和角度開始
    }

    /// 正面那張的座標 → 物理的座標
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / Self.unit, y: (p.y - CGFloat(scene.rest)) / Self.unit) }

    /// 有沒有按到（有一點寬容）
    func hit(_ p: CGPoint) -> Bool {
        let q = local(p), d = CGPoint(x: q.x - body.center.x, y: q.y - body.center.y), a = body.angle
        let c: CGFloat = cos(a), s: CGFloat = sin(a)
        let x: CGFloat = abs(d.x * c + d.y * s), y: CGFloat = abs(d.y * c - d.x * s)
        return x < body.bounds.width / 2 + 8 && y < body.bounds.height / 2 + 8
    }

    func grab(at p: CGPoint) {
        drop()
        held = true; finger = local(p); start = finger; grabbedAt = Date()
    }

    func move(to p: CGPoint) {
        guard held else { return }
        finger = local(p)
        if !lifted, hypot(finger.x - start.x, finger.y - start.y) > 6 { lift() }
    }

    private func lift() {
        guard held, holder == nil else { return }
        lifted = true
        grabbedAt = Date()
        wake()
        // 從按到的那一點吊起來，所以會自然地晃
        let w = body.bounds.width / 2, h = body.bounds.height / 2
        let ox: CGFloat = min(w, max(-w, start.x - body.center.x)), oy: CGFloat = min(h, max(-h, start.y - body.center.y))
        let off = UIOffset(horizontal: ox, vertical: oy)
        let a = UIAttachmentBehavior(item: body, offsetFromCenter: off, attachedToAnchor: start)
        a.length = 0; a.frequency = 5; a.damping = 0.7
        animator.addBehavior(a)
        holder = a
    }

    /// 放開；velocity 是手指的速度（正面那張的像素／秒）
    func release(velocity v: CGVector) {
        if lifted {
            let x = v.dx / Self.unit, y = v.dy / Self.unit, speed = hypot(x, y)
            if speed > 250 {
                let k = min(1, 1800 / speed) * 0.85, now = motion.linearVelocity(for: body)
                motion.addLinearVelocity(CGPoint(x: x * k - now.x, y: y * k - now.y), for: body)
                motion.addAngularVelocity(CGFloat.random(in: -4...4), for: body)
            }
        }
        drop()
    }

    /// 只是點一下：放掉，不動它
    func drop() {
        if let h = holder { animator.removeBehavior(h); holder = nil }
        held = false; lifted = false
    }

    /// 每一格：現在的樣子（移動 x、y、旋轉、離桌面多高），單位是正面那張的像素
    func step(_ dt: Double) -> SIMD4<Float> {
        let now = Date()
        // 按著不動超過 0.25 秒也會拿起來
        if held, !lifted, now.timeIntervalSince(grabbedAt) > 0.25 { lift() }
        if let h = holder { h.anchorPoint = CGPoint(x: finger.x, y: finger.y - 14 * CGFloat(min(1, now.timeIntervalSince(grabbedAt) / 0.2))) }
        if running {
            let c = body.center
            // 跑出畫面的拉回原位
            if !(c.x.isFinite && c.y.isFinite) || c.x < -60 || c.x > 460 || c.y > 60 {
                drop()
                stop()
                body.center = home; body.transform = .identity
                animator.updateItem(usingCurrentState: body)
                save()
            } else {
                let v = motion.linearVelocity(for: body)
                let still = !held && hypot(v.x, v.y) < 4 && abs(motion.angularVelocity(for: body)) < 0.06
                if !still { stillSince = nil } else if stillSince == nil { stillSince = now }
                // 停下來了：把物理關掉；歪著或翻過去就自己慢慢坐正，再記住位置
                if let s = stillSince, now.timeIntervalSince(s) > 0.5 { stop(); righting = true }
            }
        } else if righting, !held {
            let k = CGFloat(exp(-dt * 9)), a = body.angle * k, y = home.y + (body.center.y - home.y) * k
            let done = abs(a) < 0.004 && abs(y - home.y) < 0.1
            body.transform = CGAffineTransform(rotationAngle: done ? 0 : a)
            body.center.y = done ? home.y : y
            if done { righting = false; save() }
        }
        let u = Self.unit, s: CGFloat = sin(body.angle), c: CGFloat = cos(body.angle)
        var low: CGFloat = -.greatestFiniteMagnitude       // 最低的一點離桌面多遠
        for h in scene.hull {
            let y: CGFloat = CGFloat(h[0]) * s + CGFloat(h[1]) * c
            low = max(low, body.center.y + y / u)
        }
        let x: CGFloat = (body.center.x - home.x) * u, y: CGFloat = (body.center.y - home.y) * u, up: CGFloat = max(0, -low) * u
        return SIMD4<Float>(Float(x), Float(y), Float(body.angle), Float(up))
    }

    private func stop() {
        running = false; stillSince = nil
        animator.removeAllBehaviors()
    }

    private func save() {
        guard !saved else { return }
        saved = true
        UserDefaults.standard.set(Double(body.center.x - home.x), forKey: "homeRealCampX")
    }

    /// 它的中間在正面那張的哪裡
    var middle: CGPoint { CGPoint(x: body.center.x * Self.unit, y: body.center.y * Self.unit + CGFloat(scene.rest)) }
}

// MARK: - 這個畫面目前的樣子（轉到哪裡、手指在做什麼）

@MainActor
final class HomeLook: ObservableObject {
    // 視角（度）：yaw 往右是正、pitch 往上是正
    static let home = SIMD2<Double>(0, -4)
    static let halfFOV = 19.5
    static let pitchRange = -21.0...50.0
    static let focal = 1813.0
    var yaw = HomeLook.home.x, pitch = HomeLook.home.y
    var speed = SIMD2<Double>(0, 0)        // 放開之後繼續滑的速度（度／秒）
    var turning = false

    let venus: VenusCall
    let toy: HomeToy?
    var openCamp: (UnitPoint) -> Void = { _ in }
    var openDesk: () -> Void = {}
    var broken: () -> Void = {}            // 圖讀不進來：換回原本的畫面
    var size = CGSize(width: 402, height: 874)
    var paused = false

    // 手指
    enum Touch { case none, wait, turn, venus, toy, typing, ignore }
    var touch: Touch = .none
    private var touchStart = Date(), startPoint = CGPoint.zero, lastPoint = CGPoint.zero, lastMove = Date()

    // 天氣和光
    private(set) var sky: SkyState
    private var skyAt = Date.distantPast, facing = 250.0
    private var rain = 0.0, wind = 0.1, cloud = 0.2, fog = 0.0, wet = 0.0
    private var level = 0.0, bright = 1.0, lean = 0.0, lastFlame = 0.0, frame = 1.0 / 60.0
    private var letGo = false              // 還沒說話就被系統打斷：讓她自己飛回去
    private(set) var clock = 0.0
    private var last = CACurrentMediaTime(), firstFrame = true
    private(set) var fade = 0.0

    init(venus: VenusCall) {
        self.venus = venus
        toy = HomeScene.load().map { HomeToy(scene: $0) }
        sky = HomeLook.skyNow()
        let w = sky.weather
        rain = w.rain; wet = min(1, rain * 1.5); cloud = w.cloud; wind = w.windiness; fog = w.fog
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
    private static let c4 = cos(4 * Double.pi / 180), s4 = sin(4 * Double.pi / 180)
    /// 方向 → 正面那張（1284×2778）的像素；背對著就沒有
    private func front(_ d: SIMD3<Double>) -> CGPoint? {
        let w = d.y * Self.c4 - d.z * Self.s4, v = d.y * Self.s4 + d.z * Self.c4
        guard w > 0.2 else { return nil }
        return CGPoint(x: 642 + Self.focal * d.x / w, y: 1389 - Self.focal * v / w)
    }
    private func fromFront(_ p: CGPoint) -> SIMD3<Double> {
        let x = (Double(p.x) - 642) / Self.focal, y = (1389 - Double(p.y)) / Self.focal
        return SIMD3(x, Self.c4 + y * Self.s4, -Self.s4 + y * Self.c4)
    }

    /// 窗戶的玻璃（公尺，從眼睛算起）：在 y＝1.045 的平面上
    private func isSky(_ p: CGPoint) -> Bool {
        let d = ray(p)
        guard d.y > 0.15 else { return false }
        let x = d.x / d.y * 1.045, z = d.z / d.y * 1.045
        return x > -0.176 && x < 1.35 && z < 1.18 && d.z > 0.03
    }
    /// 桌面
    private func isDesk(_ p: CGPoint) -> Bool {
        let d = ray(p)
        guard d.z < -0.1 else { return false }
        let k = 0.44 / -d.z
        return d.y * k > 0.18 && d.y * k < 0.92 && abs(d.x * k) < 0.75
    }

    // MARK: 金星

    /// 她真正的位置；不在窗戶看得到的範圍就放在窗邊靠她那一側
    private var venusSpot: (dir: SIMD3<Double>, visible: Bool) {
        var y = sky.venus.az - facing
        while y > 180 { y -= 360 }
        while y < -180 { y += 360 }
        let a = sky.venus.alt, inside = y > -8 && y < 48 && a > 8 && a < 40
        if inside { return (Self.direction(yaw: y, pitch: a), true) }
        let yy: Double = min(17, max(-5, y)), aa: Double = min(26, max(9, a))
        return (Self.direction(yaw: yy, pitch: aa), false)
    }
    var venusHome: CGPoint { screen(venusSpot.dir) }

    // MARK: 手指

    func began(_ p: CGPoint, talk: Talk) {
        touchStart = Date(); startPoint = p; lastPoint = p; lastMove = Date()
        speed = .zero
        // 打字列開著：這一下不叫金星、不拿模型（按「送出」時常常同時算到這裡）
        if talk.typingOpen { touch = .typing; return }
        if (venus.phase == .flying && !venus.released) || venus.phase == .circling { touch = .venus; return }
        if let f = front(ray(p)), let toy, toy.hit(f) {
            touch = .toy
            toy.grab(at: f)
            return
        }
        // 直接按在金星身上：馬上叫她
        if venus.phase != .home || venusSpot.visible {
            let v = venus.phase == .home ? venusHome : venus.current
            if hypot(p.x - v.x, p.y - v.y) < 40 { callVenus(p, talk); return }
        }
        touch = .wait
    }

    private func callVenus(_ p: CGPoint, _ talk: Talk) {
        touch = .venus; letGo = false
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
            if (venus.phase == .flying && !venus.released) || venus.phase == .circling { venus.move(p) }
        case .toy:
            if let f = front(ray(p)) { toy?.move(to: f) }
        default: break
        }
    }

    func ended(_ p: CGPoint, velocity: CGSize, talk: Talk) {
        defer { touch = .none; turning = false }
        let tap = hypot(p.x - startPoint.x, p.y - startPoint.y) < 10 && Date().timeIntervalSince(touchStart) < 0.35
        switch touch {
        case .wait:
            // 點一下桌面：看 3D 的桌子
            if tap, isDesk(p) {
                if talk.active { talk.stop() }
                openDesk()
            }
        case .turn:
            if Date().timeIntervalSince(lastMove) > 0.08 { speed = .zero }
            speed = simd_clamp(speed, SIMD2(-260, -200), SIMD2(260, 200))
        case .venus:
            guard (venus.phase == .flying && !venus.released) || venus.phase == .circling else { return }
            venus.move(p)
            venus.release()
            talk.begin()
        case .toy:
            guard let toy else { return }
            if tap, !toy.lifted {
                toy.drop()
                let c = screen(fromFront(toy.middle))
                openCamp(UnitPoint(x: c.x / max(1, size.width), y: c.y / max(1, size.height)))
            } else {
                // 螢幕上的一點＝正面那張的幾個像素
                let k = 1284 / max(1, size.width)
                toy.release(velocity: CGVector(dx: velocity.width * k, dy: velocity.height * k))
            }
        case .typing:
            // 點一下上面＝收起打字列；下半部（打字列、送出鈕附近）點了什麼都不做
            if tap, startPoint.y < size.height * 0.35 { talk.closeTyping() }
        default: break
        }
    }

    /// 手勢被系統拿走（來電、控制中心、通知）：放開手上的東西
    func cancelled() {
        if touch == .toy { toy?.release(velocity: .zero) }
        if touch == .venus, (venus.phase == .flying && !venus.released) || venus.phase == .circling { venus.release(); letGo = true }
        touch = .none; turning = false; speed = .zero
    }

    private func turn(_ dx: Double, _ dy: Double) {
        yaw += dx
        if yaw > 180 { yaw -= 360 } else if yaw < -180 { yaw += 360 }
        pitch = min(Self.pitchRange.upperBound, max(Self.pitchRange.lowerBound, pitch + dy))
    }

    // MARK: 每一格

    var moving: Bool { turning || abs(speed.x) + abs(speed.y) > 0.5 }
    var lively: Bool { (toy?.moving ?? false) || touch == .toy || venus.phase == .flying || venus.phase == .returning }

    func step(talk: Talk) {
        let nowT = CACurrentMediaTime()
        let dt = firstFrame ? 1.0 / 60.0 : min(0.1, max(0, nowT - last))
        last = nowT; firstFrame = false
        frame = dt
        clock += dt
        fade = min(1, fade + dt / 0.7)
        let now = Date()
        if now.timeIntervalSince(skyAt) > 1 { skyAt = now; everySecond(now, talk) }

        // 按住天空不動：叫金星
        if touch == .wait, now.timeIntervalSince(touchStart) > 0.35 {
            if isSky(startPoint) { callVenus(startPoint, talk) } else { touch = .ignore }
        }
        if !turning {
            turn(speed.x * dt, speed.y * dt)
            speed *= exp(-dt * 3.4)
            if abs(speed.x) + abs(speed.y) < 0.5 { speed = .zero }
        }
        // 天氣慢慢變；雨停了玻璃還會濕一陣子
        let w = sky.weather, ease = 1 - exp(-dt / 3)
        rain += (w.rain - rain) * ease; wind += (w.windiness - wind) * ease
        cloud += (w.cloud - cloud) * ease; fog += (w.fog - fog) * ease
        if rain > 0.05 {
            let full: Double = min(1, rain * 1.5)
            wet += (full - wet) * (1 - exp(-dt / 20))
        } else {
            wet = max(0, wet - dt / 150)
        }
        // 檯燈跟著她的聲音：變亮快、暗下來慢一點
        let want = min(1, max(0, talk.level))
        level += (want - level) * (1 - exp(-dt / (want > level ? 0.05 : 0.18)))
    }

    /// 每秒一次：天空、背景聲音、聊完讓她飛回去
    private func everySecond(_ now: Date, _ talk: Talk) {
        sky = Self.skyNow()
        facing = UserDefaults.standard.object(forKey: "homeFacing") as? Double ?? 250
        if venus.phase == .resting, !talk.active, letGo || now.timeIntervalSince(talk.endedAt ?? now) > 8 { letGo = false; venus.goHome() }
        Ambience.shared.update(weather: sky.weather, night: sky.wNight, t: clock, talk: talk.phase)
    }

    func uniforms(drawable: CGSize, talk: Talk) -> HomeUniforms {
        var u = HomeUniforms()
        let t = clock
        func v(_ a: SIMD3<Double>, _ w: Double) -> SIMD4<Float> { SIMD4(Float(a.x), Float(a.y), Float(a.z), Float(w)) }
        func f(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> SIMD4<Float> { SIMD4(Float(a), Float(b), Float(c), Float(d)) }
        u.right = v(right, tanX); u.up = v(up, tanY); u.fwd = v(forward, t.truncatingRemainder(dividingBy: 14400))     // 開一整晚數字也不會大到抖動

        let lamp = (1 + 0.42 * level) * (1 + 0.004 * sin(t * 7))
        let f1: Double = sin(t * 9.1), f2: Double = sin(t * 5.3), f3: Double = sin(t * 23 + 1), f4: Double = sin(t * 41)
        let fire: Double = 0.80 + 0.24 * f1 * f2 + 0.10 * f3 + 0.06 * f4
        // 眼睛適應：轉到暗的那一邊會慢慢亮一點
        let toLamp = simd_dot(forward, Self.direction(yaw: 0, pitch: -4))
        let facingLamp: Double = min(1, max(0, (toLamp + 0.35) / 0.95))
        let want: Double = pow(2.0, 0.55 * (1 - facingLamp))
        bright += (want - bright) * (1 - exp(-frame * 3))
        u.light = f(lamp, fire, bright * fade, (t * 7.3).truncatingRemainder(dividingBy: 1))
        u.air = f(min(1, 0.30 + 0.7 * wind), rain, fog, wet)
        let bolt = sky.weather.thunder ? Self.lightning(t) : 0
        u.sky = f(sky.starAlpha, cloud, bolt, Double(drawable.width) / 1284)

        u.moon = v(sphere(sky.moon.pos), sky.moon.pos.alt > -1 ? sky.moon.lit : -1)
        u.sun = v(sphere(sky.sun), 0)
        let dw = Double(drawable.width), dh = Double(drawable.height)
        u.size = f(dw, dh, 1 / dw, 1 / dh)
        // 赤道座標的三個軸現在指向哪裡（三列）
        let ax = sphere(Astro.horizon(ra: 0, dec: 0, lst: sky.lst)), ay = sphere(Astro.horizon(ra: 90, dec: 0, lst: sky.lst)), az = sphere(Astro.horizon(ra: 0, dec: 90, lst: sky.lst))
        u.star0 = f(ax.x, ay.x, az.x, 0); u.star1 = f(ax.y, ay.y, az.y, 0); u.star2 = f(ax.z, ay.z, az.z, 0)

        // 金星：在家的時候照真的位置（看不到就不畫）；被叫來就跟著手指
        let spot = venusSpot, p = venus.position(now: Date(), home: screen(spot.dir))
        let shown = venus.away || spot.visible
        let covered: Double = min(1, sky.weather.cloud * 0.9 + sky.weather.rain)
        let dim: Double = venus.away ? 1 : 1 - 0.8 * covered
        if shown {
            let x: Double = Double(p.x) / Double(size.width) * 2 - 1, y: Double = 1 - Double(p.y) / Double(size.height) * 2
            u.venus = f(x, y, venus.away ? talk.level : 0, sky.venusWarm)
        } else {
            u.venus = f(-9, -9, 0, 0)
        }

        // 剛天黑、快天亮：天空比深夜亮多少就加多少
        u.dusk0 = Self.extra(sky.skyTop, 0x070b22); u.dusk1 = Self.extra(sky.skyMid, 0x0b1230); u.dusk2 = Self.extra(sky.skyHorizon, 0x16204a)
        u.dusk0.w = Float(dim)

        u.toy = toy?.step(frame) ?? .zero
        // 小營火被拿著跑的時候，火焰往後飄
        let vx: Double = (Double(u.toy.x) - lastFlame) / (max(0.004, frame) * 60)
        lastFlame = Double(u.toy.x)
        let blown: Double = min(0.9, max(-0.9, -vx * 0.05))
        lean += (blown - lean) * (1 - exp(-frame * 13))
        u.flame = f((t * 42).truncatingRemainder(dividingBy: 122), lean, 1, 0)

        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let hh = c.hour ?? 0, mm = c.minute ?? 0
        u.clock = f(Self.digit(hh / 10), Self.digit(hh % 10), Self.digit(mm / 10), Self.digit(mm % 10))
        var a = 64.0, b = 64.0                       // 還沒有氣溫：--
        if let deg = WeatherStore.shared.now.temp {
            let n = Int(deg.rounded())
            a = n < 0 ? 64 : (n >= 10 ? Self.digit(n / 10 % 10) : 0)
            b = Self.digit(abs(n) % 10)
        }
        u.temp = f(a, b, 57, Int(t * 2) % 2 == 0 ? 1 : 0)       // 冒號一秒閃一次
        return u
    }

    /// 數字 → 亮哪幾段
    private static func digit(_ n: Int) -> Double { [63, 6, 91, 79, 102, 109, 125, 7, 127, 111][max(0, n) % 10] }
    /// 方位、仰角 → 房間裡的方向（正前方是設定裡的窗戶朝向）
    private func sphere(_ p: Astro.HorizonPos) -> SIMD3<Double> { Self.direction(yaw: p.az - facing, pitch: p.alt) }
    private static func extra(_ c: RGB, _ night: UInt32) -> SIMD4<Float> {
        func l(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let n = RGB(hex: night)
        let r = max(0, l(c.r) - l(n.r)), g = max(0, l(c.g) - l(n.g)), b = max(0, l(c.b) - l(n.b))
        // 像素畫的顏色很濃，真的天空淡一點
        let y: Double = (r * 0.30 + g * 0.59 + b * 0.11) * 0.975
        let zr: Double = r * 0.525 + y * 0.70, zg: Double = g * 0.525 + y, zb: Double = b * 0.525 + y * 1.75
        return SIMD4<Float>(Float(zr), Float(zg), Float(zb), 0)
    }
    /// 跟原本畫面、雷聲（Ambience）同一組時間，閃完 1～4 秒才聽到雷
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

final class HomeUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private var gpu: HomeGPU?
    private var link: CADisplayLink?
    private var light: MTLTexture?
    private let look: HomeLook
    private let inFlight = DispatchSemaphore(value: 2)
    private var rate: Float = 0
    private var stopped = false, loading = false, tries = 0, hot = false
    private var awaySince: Date?

    init(look: HomeLook) {
        self.look = look
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = .black
        isUserInteractionEnabled = false          // 手勢由 SwiftUI 那一層處理
        metal.pixelFormat = HomeGPU.screen
        metal.framebufferOnly = true
        metal.isOpaque = true
        metal.maximumDrawableCount = 2            // 少一張全螢幕的暫存
        metal.allowsNextDrawableTimeout = true
        readPictures()
        let l = CADisplayLink(target: HomeTick(self), selector: #selector(HomeTick.tick))
        l.add(to: .main, forMode: .common)
        link = l
        setRate()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 沒有用到") }

    /// 貼圖在背景讀，讀好再淡入
    private func readPictures() {
        guard gpu == nil, !loading, !stopped, tries < 2 else { return }
        loading = true
        Task { [weak self] in
            let g = await Task.detached(priority: .userInitiated) { HomeGPU() }.value
            guard let self else { return }
            self.loading = false
            guard !self.stopped else { return }
            guard let g else {
                self.tries += 1
                if self.tries >= 2 { self.look.broken() }
                return
            }
            self.tries = 0
            self.gpu = g
            self.metal.device = g.device
            self.resize()
        }
    }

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

    /// 轉頭、拿著小營火的時候越順越好；坐著看每秒 30 張就夠，省電也不燙
    private func setRate() {
        let warm = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if warm != hot { hot = warm; resize() }
        let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        var r: Float = 30
        if look.paused { r = 10 }
        else if look.moving { r = hot || saving ? 60 : 120 }
        else if look.lively { r = 60 }
        else if Talk.shared.voicing, look.touch == .none { r = 15 }        // 她在換聲：把手機讓給她
        if r != rate, let link {
            rate = r
            link.preferredFrameRateRange = r > 60 ? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120) : CAFrameRateRange(minimum: min(r, 15), maximum: r, preferred: r)
        }
    }

    fileprivate func tick() {
        guard !stopped, bounds.width > 0 else { return }
        setRate()
        if look.paused {
            // 去了戶外或 3D 桌子：兩秒後把貼圖還給手機，最後一張畫面留著；回來再讀
            if awaySince == nil { awaySince = Date() }
            if gpu != nil, let a = awaySince, Date().timeIntervalSince(a) > 2 { gpu = nil; light = nil }
            return
        }
        awaySince = nil
        guard let gpu else { readPictures(); return }
        draw(gpu)
    }

    private func draw(_ gpu: HomeGPU) {
        guard inFlight.wait(timeout: .now()) == .success else { return }
        look.step(talk: Talk.shared)
        guard let drawable = metal.nextDrawable(), let cmd = gpu.queue.makeCommandBuffer() else { inFlight.signal(); return }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        if light == nil || light?.width != drawable.texture.width || light?.height != drawable.texture.height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: HomeGPU.light, width: drawable.texture.width, height: drawable.texture.height, mipmapped: false)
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

        var u = look.uniforms(drawable: size, talk: Talk.shared)
        e.setVertexBytes(&u, length: MemoryLayout<HomeUniforms>.stride, index: 0)
        e.setFragmentBytes(&u, length: MemoryLayout<HomeUniforms>.stride, index: 0)
        func quads(_ p: MTLRenderPipelineState, _ n: Int = 1) {
            e.setRenderPipelineState(p)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: n)
        }
        func full(_ p: MTLRenderPipelineState) {
            e.setRenderPipelineState(p)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        e.setFragmentTexture(gpu.tPano, index: 0); e.setFragmentTexture(gpu.tFront, index: 1); e.setFragmentTexture(gpu.tInfo, index: 2)
        // 窗外：背對窗戶的時候整個不用畫
        let yaw = look.yaw
        if yaw > -80, yaw < 115 {
            full(gpu.sky)
            if u.sky.x > 0.01 {
                e.setRenderPipelineState(gpu.stars)
                e.setVertexBuffer(gpu.bStars, offset: 0, index: 1)
                e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: gpu.starCount)
            }
            e.setFragmentTexture(gpu.tCity, index: 3)
            full(gpu.city)
            if u.air.y > 0.02 { quads(gpu.rain, 1400) }
        }
        e.setFragmentTexture(gpu.tFrontInfo, index: 3); e.setFragmentTexture(gpu.tShade, index: 4)
        full(gpu.room)
        if u.fwd.y > 0.1 {
            quads(gpu.clock)
            let q = gpu.scene.toy
            var r = SIMD4<Float>(q[0], q[1], q[2], q[3]), m = u.toy
            e.setVertexBytes(&r, length: 16, index: 1)
            e.setVertexBytes(&m, length: 16, index: 2)
            e.setFragmentTexture(gpu.tToys, index: 0); e.setFragmentTexture(gpu.tToyInfo, index: 1)
            quads(gpu.toy)
            e.setFragmentTexture(gpu.tFlame, index: 0)
            quads(gpu.flame)
        }
        if yaw > -105, yaw < 60 {
            e.setFragmentTexture(gpu.tPlant, index: 0)
            full(gpu.plant)
        }
        if u.venus.x > -3 { quads(gpu.orb) }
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
private final class HomeTick: NSObject {
    weak var view: HomeUIView?
    init(_ v: HomeUIView) { view = v }
    @objc func tick() { view?.tick() }
}

private struct HomeMetalView: UIViewRepresentable {
    let look: HomeLook
    func makeUIView(context: Context) -> HomeUIView { HomeUIView(look: look) }
    func updateUIView(_ v: HomeUIView, context: Context) {}
    static func dismantleUIView(_ v: HomeUIView, coordinator: ()) { v.stop() }
}

/// 放進 HomeView 的那一層：晚上的寫實房間
struct HomeNightView: View {
    let away: Bool                                  // 去了戶外或 3D 桌子：停下來不畫
    let openCamp: (UnitPoint) -> Void
    let openDesk: () -> Void
    let broken: () -> Void
    @StateObject private var look: HomeLook
    @Environment(\.scenePhase) private var scenePhase
    @State private var down = false
    @GestureState private var pressing = false

    init(venus: VenusCall, away: Bool, openCamp: @escaping (UnitPoint) -> Void, openDesk: @escaping () -> Void, broken: @escaping () -> Void) {
        self.away = away
        self.openCamp = openCamp
        self.openDesk = openDesk
        self.broken = broken
        _look = StateObject(wrappedValue: HomeLook(venus: venus))
    }

    var body: some View {
        HomeMetalView(look: look)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, s, _ in s = true }
                    .onChanged { g in
                        if !down { down = true; look.began(g.startLocation, talk: Talk.shared) }
                        look.moved(g.location)
                    }
                    .onEnded { g in
                        down = false
                        look.ended(g.location, velocity: g.velocity, talk: Talk.shared)
                    }
            )
            .onChange(of: pressing) { _, p in
                // 沒有放開就不見了＝被系統拿走
                if !p, down { down = false; look.cancelled() }
            }
            .onChange(of: scenePhase, initial: true) { _, p in look.paused = away || p != .active }
            .onChange(of: away) { _, a in look.paused = a || scenePhase != .active }
            .onAppear {
                look.openCamp = openCamp
                look.openDesk = openDesk
                look.broken = broken
            }
    }
}
