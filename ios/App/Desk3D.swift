// 點主畫面的桌面 → 拉近成 3D 的桌子：三個小模型用同一張圖在程式裡長成方塊（體素）模型，
// SceneKit 真實物理：拖著走、甩出去會滑會轉、彼此會撞（永遠站著，不會掉出桌子）；點一下模型就進去那個場景；右上角「重置」擺回原位。
// 模型會動：篝火冒火焰和火星、火光會閃；釣魚桶偶爾跳出一條魚；菜園長著遊戲裡種的菜，會搖、可以收的會跳。
import SceneKit
import SwiftUI
import UIKit

struct Desk3DScreen: View {
    var open: (Toy) -> Void
    var close: () -> Void
    /// 上面蓋著戶外場景（從桌上點進去了）：3D 桌子看不到，停下來不畫，不然一直用 GPU 全速跑
    var paused = false
    @State private var hint = true
    @State private var resetTick = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 主畫面稍微壓暗，桌子比較跳出來
            Color.black.opacity(0.3).ignoresSafeArea()
            Desk3DView(open: open, resetTick: resetTick, paused: paused)
                .ignoresSafeArea()
            Button(action: close) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(14)
                    .background(.black.opacity(0.25), in: Circle())
            }
            .padding(.leading, 14)
            .padding(.top, 8)
            // 重置：三個模型擺回原位，存的位置也清掉
            Button { resetTick += 1 } label: {
                Label("重置", systemImage: "arrow.counterclockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(.black.opacity(0.3), in: Capsule())
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 14)
            .padding(.top, 10)
            if hint {
                Text("拖著走、甩出去；點一下進去")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .shadow(color: .black, radius: 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 60)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            withAnimation { hint = false }
        }
    }
}

struct Desk3DView: UIViewRepresentable {
    var open: (Toy) -> Void
    var resetTick: Int
    var paused = false

    func makeCoordinator() -> Desk3DController { Desk3DController() }

    func makeUIView(context: Context) -> SCNView {
        let c = context.coordinator
        c.open = open
        c.resetTick = resetTick
        let v = c.makeView()
        c.setPaused(paused)
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        let c = context.coordinator
        c.open = open
        if c.resetTick != resetTick {
            c.resetTick = resetTick
            c.reset()
        }
        c.setPaused(paused)
    }

    static func dismantleUIView(_ v: SCNView, coordinator: Desk3DController) { coordinator.teardown() }
}

@MainActor
final class Desk3DController: NSObject {
    var open: (Toy) -> Void = { _ in }
    var resetTick = 0

    private let scene = SCNScene()
    private weak var view: SCNView?
    private var toys: [Toy: SCNNode] = [:]
    /// 每個模型從中心到邊最遠多少（不管怎麼轉），用來把它整個留在桌上
    private var reach: [Toy: Float] = [:]
    private var link: CADisplayLink?

    // 小動作：篝火的火和光、釣魚桶裡跳出來的魚、菜園的菜
    private var night: Double = 0
    private let born = CACurrentMediaTime()
    private var fireLight: SCNLight?
    private var fireBase: CGFloat = 400
    private var fishHolder = SCNNode()
    private var splash = SCNNode()
    private var fishModels: [Int: SCNNode] = [:]
    private var nextJump = CACurrentMediaTime() + 4
    private var splashAt: CFTimeInterval = .infinity
    private var plants: [SCNNode] = []
    private var plantKey: [Int] = []
    private var nextGarden: CFTimeInterval = 0

    // 拖著的
    private var held: Toy?
    private var touch: CGPoint = .zero
    private let lift: Float = 5

    // 桌子：桌面在 y = 0；後緣靠牆 (z = -8)，前面一直延伸到畫面外
    private let deskW: Float = 48, deskBack: Float = -8, deskFront: Float = 40
    // 能玩的範圍：後面是桌子後緣，前面到 frontZ；左右跟著鏡頭視野往前收（梯形），整塊都在畫面裡
    private let frontZ: Float = 22
    private let edgeA: Float = 16.4, edgeB: Float = 0.3
    private let wallH: Float = 16
    /// 存檔格式換了就換這個數字，舊的位置不用（舊的桌子座標不一樣）
    private static let layout: Double = 3
    /// 預設位置：釣魚左後、篝火右後、菜園前面中間
    private static let spots: [(Float, Float)] = [(-7.5, -1), (7.5, -1), (0, 9)]

    private func halfWidth(_ z: Float) -> Float { edgeA - edgeB * z }

    /// 中心點收回桌上；m 是模型半徑
    private func clampToDesk(_ x: Float, _ z: Float, margin m: Float) -> (Float, Float) {
        let cz = min(frontZ - m, max(deskBack + m, z.isFinite ? z : 0))
        let hw = max(0, halfWidth(cz) - m)
        let cx = min(hw, max(-hw, x.isFinite ? x : 0))
        return (cx, cz)
    }

    func makeView() -> SCNView {
        let v = SCNView(frame: .zero)
        v.scene = scene
        v.antialiasingMode = .multisampling4X
        v.backgroundColor = .clear
        v.isOpaque = false
        v.isPlaying = true
        v.rendersContinuously = true
        view = v
        build()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.maximumNumberOfTouches = 1
        v.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
        v.addGestureRecognizer(tap)
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        return v
    }

    /// 看不到的時候整個停：畫面不畫、物理和動畫不跑、每格的 tick 也停
    func setPaused(_ p: Bool) {
        guard let v = view, v.isPlaying == p else { return }   // 已經是這個狀態就不用動
        if p { held = nil }
        scene.isPaused = p
        v.isPlaying = !p
        v.rendersContinuously = !p
        link?.isPaused = p
    }

    func teardown() {
        savePositions()
        link?.invalidate()
        link = nil
    }

    /// 三個模型擺回預設位置，存檔清掉
    func reset() {
        held = nil
        for t in Toy.allCases {
            guard let n = toys[t] else { continue }
            let s = Self.spots[t.rawValue]
            place(n, x: s.0, z: s.1, y: 2.5, angle: 0)
        }
        ToyStore.shared.s.desk3D = []
        ToyStore.shared.save()
    }

    // MARK: 場景

    private func build() {
        let sky = SkyState(date: Date(), weather: WeatherStore.shared.now)
        let night = sky.wNight
        self.night = night
        scene.physicsWorld.gravity = SCNVector3(0, -60, 0)
        scene.physicsWorld.speed = 1

        // 背景透明：後面直接看到主畫面的房間和窗外的天空
        scene.background.contents = UIColor.clear

        // 桌子：像素風木紋，木紋左右走；比畫面寬，前緣在畫面下面外面
        let deskD = deskFront - deskBack
        let desk = SCNBox(width: CGFloat(deskW), height: 2, length: CGFloat(deskD), chamferRadius: 0.2)
        let top = SCNMaterial()
        top.diffuse.contents = Self.woodTexture()
        top.diffuse.magnificationFilter = .nearest
        top.diffuse.minificationFilter = .nearest
        top.diffuse.mipFilter = .none
        // 一張木紋 = 5 單位見方，重複鋪滿
        top.diffuse.contentsTransform = SCNMatrix4MakeScale(deskW / 5, deskD / 5, 1)
        top.diffuse.wrapS = .repeat
        top.diffuse.wrapT = .repeat
        top.lightingModel = .lambert
        let side = SCNMaterial()
        side.diffuse.contents = UIColor(red: 0.34, green: 0.23, blue: 0.2, alpha: 1)
        side.lightingModel = .lambert
        desk.materials = [side, side, side, side, top, side]
        let deskNode = SCNNode(geometry: desk)
        deskNode.position = SCNVector3(0, -1, (deskBack + deskFront) / 2)
        let deskBody = SCNPhysicsBody.static()
        deskBody.friction = 0.7
        deskBody.restitution = 0.2
        deskNode.physicsBody = deskBody
        scene.rootNode.addChildNode(deskNode)

        // 看不見的牆和天花板：模型不會掉下桌、不會飛出畫面
        func wall(_ p: SCNVector3, _ w: Float, _ h: Float, _ d: Float, yaw: Float = 0) {
            let n = SCNNode()
            n.position = p
            n.eulerAngles = SCNVector3(0, yaw, 0)
            let body = SCNPhysicsBody(type: .static, shape: SCNPhysicsShape(geometry: SCNBox(width: CGFloat(w), height: CGFloat(h), length: CGFloat(d), chamferRadius: 0), options: nil))
            body.restitution = 0.4
            body.friction = 0.3
            n.physicsBody = body
            scene.rootNode.addChildNode(n)
        }
        let t: Float = 4      // 牆厚，太薄甩很快會穿過去
        wall(SCNVector3(0, wallH / 2, deskBack - t / 2), 80, wallH, t)
        wall(SCNVector3(0, wallH / 2, frontZ + t / 2), 80, wallH, t)
        // 左右兩面斜牆，沿著 x = ±(edgeA - edgeB·z)
        let midZ = (deskBack + frontZ) / 2
        let len = (frontZ - deskBack + 2 * t) * sqrt(1 + edgeB * edgeB)
        let ang = atan(edgeB)
        for sign: Float in [-1, 1] {
            let x = sign * (halfWidth(midZ) + t / 2 / cos(ang))
            wall(SCNVector3(x, wallH / 2, midZ), t, wallH, len, yaw: -sign * ang)
        }
        wall(SCNVector3(0, wallH + 1, midZ), 80, 2, 60)

        // 燈：環境光＋一盞有影子的主光；晚上主光是檯燈的暖光
        let amb = SCNNode()
        amb.light = SCNLight()
        amb.light?.type = .ambient
        amb.light?.intensity = CGFloat(500 - 280 * night)
        amb.light?.color = UIColor(red: 0.9, green: 0.85, blue: 1, alpha: 1)
        scene.rootNode.addChildNode(amb)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = night > 0.5 ? .spot : .directional
        key.light?.intensity = night > 0.5 ? 1600 : 900
        key.light?.color = night > 0.5 ? UIColor(red: 1, green: 0.78, blue: 0.5, alpha: 1) : UIColor(white: 1, alpha: 1)
        key.light?.castsShadow = true
        key.light?.shadowRadius = 4
        key.light?.shadowSampleCount = 8
        key.light?.shadowColor = UIColor(white: 0, alpha: 0.5)
        key.light?.orthographicScale = 30      // 平行光的影子要罩住整個能玩的地方
        key.light?.spotOuterAngle = 110
        key.light?.attenuationStartDistance = 20
        key.light?.attenuationEndDistance = 120
        key.position = night > 0.5 ? SCNVector3(-26, 30, -4) : SCNVector3(-20, 40, 26)
        key.look(at: SCNVector3(0, 0, 6))
        scene.rootNode.addChildNode(key)

        // 相機：坐在桌前斜斜往下看；桌子後緣在畫面一半左右，上面看得到房間和窗外
        let cam = SCNNode()
        cam.camera = SCNCamera()
        // 手機是直的：用橫向視角固定寬度，左右都在畫面裡
        cam.camera?.projectionDirection = .horizontal
        cam.camera?.fieldOfView = 40
        cam.camera?.zNear = 1
        cam.camera?.zFar = 400
        cam.position = SCNVector3(0, 26, 38)
        cam.eulerAngles = SCNVector3(-32 * Float.pi / 180, 0, 0)
        scene.rootNode.addChildNode(cam)
        view?.pointOfView = cam

        // 三個模型
        let saved = ToyStore.shared.s.desk3D
        for toy in Toy.allCases {
            guard let img = ToyArt.image(toy.prop) else { continue }
            let node = Voxel.model(img, height: toy.height3D, columns: 30, depth: toy.depthVoxels)
            let (bmin, bmax) = node.boundingBox
            let r = max(max(abs(bmin.x), abs(bmax.x)), max(abs(bmin.z), abs(bmax.z))) + 0.3
            reach[toy] = r
            var x = Self.spots[toy.rawValue].0, z = Self.spots[toy.rawValue].1, yaw: Float = 0
            if toy.rawValue < saved.count, saved[toy.rawValue].count == 4, saved[toy.rawValue][3] == Self.layout {
                let v = saved[toy.rawValue]
                (x, z) = clampToDesk(Float(v[0]), Float(v[1]), margin: r)
                yaw = Float(v[2]).isFinite ? Float(v[2]) : 0
            }
            node.position = SCNVector3(x, 0.5, z)
            node.eulerAngles = SCNVector3(0, yaw, 0)
            let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(node: node, options: [.type: SCNPhysicsShape.ShapeType.boundingBox, .keepAsCompound: true]))
            body.mass = 1
            body.friction = 0.6
            body.restitution = 0.25
            body.rollingFriction = 0.1
            body.angularDamping = 0.5
            body.damping = 0.1
            // 只能繞著直的軸轉：永遠站著，不會倒
            body.angularVelocityFactor = SCNVector3(0, 1, 0)
            body.continuousCollisionDetectionThreshold = 0.5
            node.physicsBody = body
            node.name = "toy\(toy.rawValue)"
            scene.rootNode.addChildNode(node)
            toys[toy] = node
        }
        // 物理形狀已經做好了，之後加在模型上的東西不會改變它的大小
        addFire()
        addFish()
        refreshGarden(force: true)
    }

    /// 像素風的桌面木紋：一條條左右走的木紋，每 16 列一條木板縫
    private static func woodTexture() -> UIImage {
        let w = 64, h = 64
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            let g = ctx.cgContext
            var seed: UInt32 = 12345
            func rnd() -> CGFloat {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return CGFloat(seed >> 8) / CGFloat(1 << 24)
            }
            for y in 0..<h {
                let seam = y % 16 == 0
                let row: CGFloat = seam ? 0.62 : 0.93 + rnd() * 0.12
                var x = 0
                while x < w {
                    let run = 3 + Int(rnd() * 14)
                    let f = seam ? row : row * (0.95 + rnd() * 0.08)
                    g.setFillColor(UIColor(red: 0.7 * f, green: 0.45 * f, blue: 0.3 * f, alpha: 1).cgColor)
                    g.fill(CGRect(x: x, y: y, width: min(run, w - x), height: 1))
                    x += run
                }
            }
        }
    }

    private func toy(at p: CGPoint) -> Toy? {
        guard let v = view else { return nil }
        for h in v.hitTest(p, options: [.searchMode: SCNHitTestSearchMode.all.rawValue]) {
            var n: SCNNode? = h.node
            while let cur = n {
                if let name = cur.name, name.hasPrefix("toy"), let i = Int(name.dropFirst(3)), let t = Toy(rawValue: i) { return t }
                n = cur.parent
            }
        }
        return nil
    }

    /// 手指那一點的視線，跟高度 y 的水平面交在哪（收在桌上，m 是模型半徑）
    private func planePoint(_ p: CGPoint, y: Float, margin m: Float) -> SCNVector3? {
        guard let v = view else { return nil }
        let a = v.unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 0))
        let b = v.unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 1))
        let dy = b.y - a.y
        guard abs(dy) > 0.0001 else { return nil }
        let k = (y - a.y) / dy
        guard k > 0 else { return nil }
        let (x, z) = clampToDesk(a.x + (b.x - a.x) * k, a.z + (b.z - a.z) * k, margin: m)
        return SCNVector3(x, y, z)
    }

    /// 直接把模型放到某個位置，速度歸零
    private func place(_ n: SCNNode, x: Float, z: Float, y: Float, angle: Float? = nil) {
        let yaw = angle ?? Self.facing(n)
        n.position = SCNVector3(x, y, z)
        n.eulerAngles = SCNVector3(0, yaw.isFinite ? yaw : 0, 0)
        n.physicsBody?.velocity = SCNVector3Zero
        n.physicsBody?.angularVelocity = SCNVector4Zero
        n.physicsBody?.resetTransform()
    }

    /// 模型現在面向哪（只算繞直軸的角度）
    private static func facing(_ n: SCNNode) -> Float {
        let f = n.presentation.simdWorldFront
        let a = atan2(-f.x, -f.z)
        return a.isFinite ? a : 0
    }

    /// 保險：萬一有模型穿出牆、掉下去或亂飛，把它放回桌上
    private func keepOnDesk() {
        for (t, n) in toys where t != held {
            let p = n.presentation.position
            let bad = !p.x.isFinite || !p.y.isFinite || !p.z.isFinite || p.y < -3 || p.y > wallH + 4
            let out = p.z < deskBack - 0.5 || p.z > frontZ + 0.5 || abs(p.x) > halfWidth(p.z) + 0.5
            // 歪掉了也扶正（理論上鎖住了，只是保險）；看「頭頂朝哪」，不看 euler 角（轉超過 90 度時 euler 會跳）
            let tipped = n.presentation.simdWorldUp.y < 0.97
            if bad || out {
                let (x, z) = clampToDesk(p.x, p.z, margin: reach[t] ?? 4)
                place(n, x: x, z: z, y: 1.5)
            } else if tipped {
                place(n, x: p.x, z: p.z, y: max(0.5, p.y))
            }
        }
    }

    // MARK: 小動作

    /// 一格白色的小方塊，給火花、水花用（像素風）
    private static let pixel: UIImage = {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: fmt).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }()

    private static func keyframes(_ values: [Any], _ times: [NSNumber]) -> SCNParticlePropertyController {
        let a = CAKeyframeAnimation()
        a.values = values
        a.keyTimes = times
        return SCNParticlePropertyController(animation: a)
    }

    /// 篝火：木頭上冒出一顆顆像素火焰和火星，旁邊一盞會閃的暖光；柴越多火越大
    private func addFire() {
        guard let camp = toys[.camp] else { return }
        let fuel = CGFloat(ToyStore.shared.fuel)
        let spot = SCNNode()
        spot.position = SCNVector3(0, 3.4, 0)
        camp.addChildNode(spot)

        let flame = SCNParticleSystem()
        flame.particleImage = Self.pixel
        flame.birthRate = 18 + 30 * fuel
        flame.particleLifeSpan = 0.65
        flame.particleLifeSpanVariation = 0.25
        flame.emitterShape = SCNBox(width: 1.8, height: 0.2, length: 1.4, chamferRadius: 0)
        flame.birthLocation = .volume
        flame.emittingDirection = SCNVector3(0, 1, 0)
        flame.spreadingAngle = 12
        flame.particleVelocity = 2.6 + 1.2 * fuel
        flame.particleVelocityVariation = 1
        flame.particleSize = 0.34
        flame.particleSizeVariation = 0.08
        flame.isLightingEnabled = false
        flame.isLocal = true
        flame.blendMode = .alpha
        flame.sortingMode = .none
        flame.propertyControllers = [
            .color: Self.keyframes([UIColor(red: 1, green: 0.95, blue: 0.62, alpha: 1), UIColor(red: 1, green: 0.63, blue: 0.19, alpha: 1),
                                    UIColor(red: 0.88, green: 0.25, blue: 0.1, alpha: 0.9), UIColor(red: 0.48, green: 0.1, blue: 0.06, alpha: 0)],
                                   [0, 0.3, 0.65, 1]),
            .size: Self.keyframes([0.36, 0.26, 0.1], [0, 0.5, 1]),
        ]
        spot.addParticleSystem(flame)

        let sparks = SCNParticleSystem()
        sparks.particleImage = Self.pixel
        sparks.birthRate = 2 + 4 * fuel
        sparks.particleLifeSpan = 1.6
        sparks.particleLifeSpanVariation = 0.5
        sparks.emitterShape = SCNBox(width: 1.4, height: 0.2, length: 1, chamferRadius: 0)
        sparks.birthLocation = .volume
        sparks.emittingDirection = SCNVector3(0, 1, 0)
        sparks.spreadingAngle = 25
        sparks.particleVelocity = 4
        sparks.particleVelocityVariation = 1.5
        sparks.particleSize = 0.1
        sparks.isLightingEnabled = false
        sparks.isLocal = true
        sparks.blendMode = .alpha
        sparks.propertyControllers = [
            .color: Self.keyframes([UIColor(red: 1, green: 0.8, blue: 0.35, alpha: 1), UIColor(red: 1, green: 0.5, blue: 0.2, alpha: 0)], [0, 1]),
        ]
        spot.addParticleSystem(sparks)

        // 火光：白天淡淡的，晚上照亮旁邊的桌面
        let glow = SCNNode()
        glow.position = SCNVector3(0, 1.5, 0)
        let light = SCNLight()
        light.type = .omni
        light.color = UIColor(red: 1, green: 0.62, blue: 0.3, alpha: 1)
        light.attenuationStartDistance = 0
        light.attenuationEndDistance = 16
        light.attenuationFalloffExponent = 1.5
        glow.light = light
        spot.addChildNode(glow)
        fireLight = light
        fireBase = CGFloat((250 + 950 * night) * (0.6 + 0.4 * ToyStore.shared.fuel))
    }

    /// 釣魚：桶子上面，偶爾有魚跳出來翻一圈再掉回去
    private func addFish() {
        guard let rod = toys[.fishing] else { return }
        // 桶口在模型右邊、大約 3.8 高
        fishHolder.position = SCNVector3(2.2, 3.2, 0)
        rod.addChildNode(fishHolder)
        splash.position = SCNVector3(2.2, 3.9, 0)
        rod.addChildNode(splash)
    }

    private func fishModel(_ i: Int) -> SCNNode? {
        if let n = fishModels[i] { return n }
        guard let img = ToyArt.fish(i) else { return nil }
        let n = Voxel.model(img, height: 1.1, columns: 12, depth: 2)
        n.castsShadow = false
        // 繞魚身中間翻
        n.pivot = SCNMatrix4MakeTranslation(0, 0.55, 0)
        n.isHidden = true
        fishHolder.addChildNode(n)
        fishModels[i] = n
        return n
    }

    private func jumpFish() {
        // 抓過的魚裡挑一隻；還沒抓過就是小溪哥、鰕虎、吳郭魚
        let caught = ToyStore.shared.s.fishCount.indices.filter { ToyStore.shared.s.fishCount[$0] > 0 }
        let i = caught.randomElement() ?? [8, 10, 6].randomElement() ?? 8
        guard let fish = fishModel(i), fish.action(forKey: "jump") == nil else { return }
        let dir: CGFloat = Bool.random() ? 1 : -1
        fish.position = SCNVector3(0, 0, 0)
        fish.eulerAngles = SCNVector3(0, 0, 0)
        let up = SCNAction.moveBy(x: -0.3 * dir, y: 3.4, z: 0, duration: 0.42)
        up.timingMode = .easeOut
        let down = SCNAction.moveBy(x: -0.3 * dir, y: -3.4, z: 0, duration: 0.4)
        down.timingMode = .easeIn
        let flip = SCNAction.rotateBy(x: 0, y: 0, z: .pi * 2 * dir, duration: 0.82)
        fish.runAction(.sequence([.unhide(), .group([.sequence([up, down]), flip]), .hide()]), forKey: "jump")
        splashAt = CACurrentMediaTime() + 0.82
    }

    private func makeSplash() {
        splash.removeAllParticleSystems()
        let s = SCNParticleSystem()
        s.particleImage = Self.pixel
        s.loops = false
        s.birthRate = 90
        s.emissionDuration = 0.08
        s.particleLifeSpan = 0.5
        s.emitterShape = SCNBox(width: 0.8, height: 0.1, length: 0.8, chamferRadius: 0)
        s.emittingDirection = SCNVector3(0, 1, 0)
        s.spreadingAngle = 40
        s.particleVelocity = 3
        s.particleVelocityVariation = 1
        s.acceleration = SCNVector3(0, -18, 0)
        s.particleSize = 0.12
        s.particleColor = UIColor(red: 0.65, green: 0.85, blue: 1, alpha: 0.9)
        s.isLightingEnabled = false
        s.isLocal = true
        splash.addParticleSystem(s)
    }

    /// 菜園：遊戲裡種的菜長在模型上（跟菜園場景同一份存檔），會輕輕搖；可以收的會跳一下
    private func refreshGarden(force: Bool = false) {
        guard let box = toys[.garden] else { return }
        let st = ToyStore.shared
        let key = st.s.plots.indices.map { i in st.s.plots[i].crop * 10 + max(0, st.stage(i)) }
        guard force || key != plantKey else { return }
        plantKey = key
        plants.forEach { $0.removeFromParentNode() }
        plants = []
        let wind = Float(WeatherStore.shared.now.windiness)
        // 模型 12 寬、6 高、前面在 z = 2.4；後排 0～2、前排 3～5
        let xs: [Float] = [-2.4, 0, 2.4, -2.9, 0, 2.9]
        let ys: [Float] = [3.9, 3.9, 3.9, 3.0, 3.0, 3.0]
        let sizes: [Float] = [2, 2, 2, 2.3, 2.3, 2.3]
        for i in st.s.plots.indices where i < 6 {
            let stage = st.stage(i)
            guard stage >= 0, let img = ToyArt.veggie(st.s.plots[i].crop, stage: stage) else { continue }
            let n = Voxel.model(img, height: sizes[i], columns: 14, depth: 2)
            n.castsShadow = false
            n.position = SCNVector3(xs[i], ys[i], 2.4 + (i >= 3 ? 0.35 : 0.15))
            box.addChildNode(n)
            plants.append(n)
            if stage >= 1 {
                let a = CGFloat(0.04 + 0.07 * wind)
                let d = Double.random(in: 1.5...2.2)
                let swing = SCNAction.sequence([.rotateTo(x: 0, y: 0, z: a, duration: d, usesShortestUnitArc: true),
                                                .rotateTo(x: 0, y: 0, z: -a, duration: d, usesShortestUnitArc: true)])
                swing.timingMode = .easeInEaseOut
                n.runAction(.repeatForever(swing), forKey: "sway")
            }
            if stage == 3 {
                let hop = SCNAction.sequence([.wait(duration: Double.random(in: 2.5...5)),
                                              .moveBy(x: 0, y: 0.35, z: 0, duration: 0.14),
                                              .moveBy(x: 0, y: -0.35, z: 0, duration: 0.16)])
                n.runAction(.repeatForever(hop), forKey: "hop")
            }
        }
    }

    private func animate(_ now: CFTimeInterval) {
        let t = now - born
        // 火光一直輕輕閃
        if let l = fireLight {
            let f = 0.8 + 0.12 * sin(t * 9.1) * sin(t * 5.3) + 0.08 * sin(t * 23)
            l.intensity = fireBase * CGFloat(f)
        }
        // 魚：每 8～16 秒跳一次（拿著的時候不跳）
        if now > nextJump {
            nextJump = now + Double.random(in: 8...16)
            if held != .fishing { jumpFish() }
        }
        if now > splashAt {
            splashAt = .infinity
            makeSplash()
        }
        // 菜園：半分鐘長一次，有變就換新的菜
        if now > nextGarden {
            nextGarden = now + 30
            ToyStore.shared.growGarden(raining: WeatherStore.shared.now.rain > 0.1)
            refreshGarden()
        }
    }

    // MARK: 手勢

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        guard let v = view else { return }
        let p = g.location(in: v)
        switch g.state {
        case .began:
            held = toy(at: p)
            touch = p
        case .changed:
            touch = p
        case .ended, .cancelled, .failed:
            if let t = held, let b = toys[t]?.physicsBody {
                // 甩出去：保留現在的速度，太快的話壓一下；只在桌面上滑，不往上飛
                var vel = b.velocity
                vel.y = min(vel.y, 4)
                let s = sqrt(vel.x * vel.x + vel.y * vel.y + vel.z * vel.z)
                if s > 70 { vel = SCNVector3(vel.x * 70 / s, vel.y * 70 / s, vel.z * 70 / s) }
                b.velocity = vel
                b.angularVelocity = SCNVector4(0, 1, 0, Float.random(in: -6...6) * min(1, s / 30))
            }
            held = nil
        default:
            break
        }
    }

    @objc private func tap(_ g: UITapGestureRecognizer) {
        guard let v = view, let t = toy(at: g.location(in: v)) else { return }
        open(t)
    }

    @objc private func tick(_ l: CADisplayLink) {
        keepOnDesk()
        animate(CACurrentMediaTime())
        guard let t = held, let n = toys[t], let b = n.physicsBody else { return }
        let pos = n.presentation.position
        guard let target = planePoint(touch, y: lift, margin: reach[t] ?? 4) else { return }
        // 用速度把它拉到手指下面，所以撞到別的模型會推開它
        let k: Float = 14
        b.velocity = SCNVector3((target.x - pos.x) * k, (target.y - pos.y) * k, (target.z - pos.z) * k)
        // 拿著的時候慢慢停止轉
        let w = b.angularVelocity
        b.angularVelocity = SCNVector4(w.x, w.y, w.z, w.w * 0.9)
    }

    private func savePositions() {
        var out: [[Double]] = []
        for t in Toy.allCases {
            guard let n = toys[t] else { out.append([]); continue }
            let p = n.presentation.position
            out.append([Double(p.x), Double(p.z), Double(Self.facing(n)), Self.layout])
        }
        ToyStore.shared.s.desk3D = out
        ToyStore.shared.save()
    }
}

// MARK: - 把一張像素圖長成方塊模型

enum Voxel {
    /// columns：寬度方向切幾格；depth：厚度幾格。底部中心在原點。
    static func model(_ img: UIImage, height: Float, columns: Int, depth: Int) -> SCNNode {
        guard let cg = img.cgImage else { return SCNNode() }
        let aspect = Double(cg.width) / Double(cg.height)
        let w = max(4, aspect >= 1 ? columns : Int((Double(columns) * aspect).rounded()))
        let h = max(4, aspect >= 1 ? Int((Double(columns) / aspect).rounded()) : columns)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        // CGContext 的第 0 列是圖的最上面
        func solid(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            return px[(y * w + x) * 4 + 3] > 110
        }
        func color(_ x: Int, _ y: Int, _ shade: Float) -> SIMD4<Float> {
            let i = (y * w + x) * 4
            let a = max(1, Float(px[i + 3]))
            return SIMD4(min(1, Float(px[i]) / a * shade), min(1, Float(px[i + 1]) / a * shade), min(1, Float(px[i + 2]) / a * shade), 1)
        }

        let unit = height / Float(h)
        let dz = Float(depth) * unit
        var verts: [SCNVector3] = [], norms: [SCNVector3] = [], cols: [SIMD4<Float>] = [], idx: [UInt32] = []
        func quad(_ a: SCNVector3, _ b: SCNVector3, _ c: SCNVector3, _ d: SCNVector3, _ n: SCNVector3, _ col: SIMD4<Float>) {
            let base = UInt32(verts.count)
            verts += [a, b, c, d]
            norms += [n, n, n, n]
            cols += [col, col, col, col]
            idx += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        let x0 = -Float(w) * unit / 2, z0 = -dz / 2
        for y in 0..<h {
            for x in 0..<w where solid(x, y) {
                let L = x0 + Float(x) * unit, R = L + unit
                let T = Float(h - y) * unit, B = T - unit
                let F = z0 + dz, K = z0
                // 前後兩面
                quad(SCNVector3(L, B, F), SCNVector3(R, B, F), SCNVector3(R, T, F), SCNVector3(L, T, F), SCNVector3(0, 0, 1), color(x, y, 1))
                quad(SCNVector3(R, B, K), SCNVector3(L, B, K), SCNVector3(L, T, K), SCNVector3(R, T, K), SCNVector3(0, 0, -1), color(x, y, 0.8))
                // 旁邊：隔壁沒有方塊才畫
                if !solid(x - 1, y) { quad(SCNVector3(L, B, K), SCNVector3(L, B, F), SCNVector3(L, T, F), SCNVector3(L, T, K), SCNVector3(-1, 0, 0), color(x, y, 0.72)) }
                if !solid(x + 1, y) { quad(SCNVector3(R, B, F), SCNVector3(R, B, K), SCNVector3(R, T, K), SCNVector3(R, T, F), SCNVector3(1, 0, 0), color(x, y, 0.72)) }
                if !solid(x, y - 1) { quad(SCNVector3(L, T, F), SCNVector3(R, T, F), SCNVector3(R, T, K), SCNVector3(L, T, K), SCNVector3(0, 1, 0), color(x, y, 1.08)) }
                if !solid(x, y + 1) { quad(SCNVector3(L, B, K), SCNVector3(R, B, K), SCNVector3(R, B, F), SCNVector3(L, B, F), SCNVector3(0, -1, 0), color(x, y, 0.6)) }
            }
        }
        let vs = SCNGeometrySource(vertices: verts)
        let ns = SCNGeometrySource(normals: norms)
        let cdata = cols.withUnsafeBufferPointer { Data(buffer: $0) }
        let cs2 = SCNGeometrySource(data: cdata, semantic: .color, vectorCount: cols.count, usesFloatComponents: true,
                                    componentsPerVector: 4, bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                    dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let el = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        let geo = SCNGeometry(sources: [vs, ns, cs2], elements: [el])
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.white
        m.lightingModel = .lambert
        geo.materials = [m]
        let node = SCNNode(geometry: geo)
        node.castsShadow = true
        return node
    }
}
