// 點主畫面的桌面 → 拉近成 3D 的桌子：三個小模型用同一張圖在程式裡長成方塊（體素）模型，
// SceneKit 真實物理：拖著走、甩出去會翻滾、彼此會撞；點一下模型就進去那個場景。
import SceneKit
import SwiftUI
import UIKit

struct Desk3DScreen: View {
    var open: (Toy) -> Void
    var close: () -> Void
    @State private var hint = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 主畫面稍微壓暗，桌子比較跳出來
            Color.black.opacity(0.3).ignoresSafeArea()
            Desk3DView(open: open)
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

    func makeCoordinator() -> Desk3DController { Desk3DController() }

    func makeUIView(context: Context) -> SCNView {
        let c = context.coordinator
        c.open = open
        return c.makeView()
    }

    func updateUIView(_ v: SCNView, context: Context) { context.coordinator.open = open }

    static func dismantleUIView(_ v: SCNView, coordinator: Desk3DController) { coordinator.teardown() }
}

@MainActor
final class Desk3DController: NSObject {
    var open: (Toy) -> Void = { _ in }

    private let scene = SCNScene()
    private weak var view: SCNView?
    private var toys: [Toy: SCNNode] = [:]
    private var link: CADisplayLink?

    // 拖著的
    private var held: Toy?
    private var touch: CGPoint = .zero
    private let lift: Float = 5
    private let deskW: Float = 36, deskD: Float = 50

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

    func teardown() {
        savePositions()
        link?.invalidate()
        link = nil
    }

    // MARK: 場景

    private func build() {
        let sky = SkyState(date: Date(), weather: WeatherStore.shared.now)
        let night = sky.wNight
        scene.physicsWorld.gravity = SCNVector3(0, -60, 0)
        scene.physicsWorld.speed = 1

        // 背景透明：後面直接看到主畫面的房間和窗外的天空
        scene.background.contents = UIColor.clear

        // 桌子：上面貼房間圖裡的桌面木紋
        let desk = SCNBox(width: CGFloat(deskW), height: 2, length: CGFloat(deskD), chamferRadius: 0.4)
        let top = SCNMaterial()
        if let room = ToyArt.image("VesperRoomDay")?.cgImage, let wood = room.cropping(to: CGRect(x: 0, y: 1615, width: 853, height: 170)) {
            top.diffuse.contents = UIImage(cgImage: wood)
            top.diffuse.magnificationFilter = .nearest
            // 木紋條是橫的，桌子變深了，往深度方向重複幾次
            top.diffuse.contentsTransform = SCNMatrix4MakeScale(1, 5, 1)
            top.diffuse.wrapT = .repeat
        } else {
            top.diffuse.contents = UIColor(red: 0.6, green: 0.38, blue: 0.2, alpha: 1)
        }
        top.lightingModel = .lambert
        let side = SCNMaterial()
        side.diffuse.contents = UIColor(red: 0.36, green: 0.2, blue: 0.11, alpha: 1)
        side.lightingModel = .lambert
        desk.materials = [side, side, side, side, top, side]
        let deskNode = SCNNode(geometry: desk)
        deskNode.position = SCNVector3(0, -1, 0)
        let deskBody = SCNPhysicsBody.static()
        deskBody.friction = 0.7
        deskBody.restitution = 0.2
        deskNode.physicsBody = deskBody
        scene.rootNode.addChildNode(deskNode)

        // 看不見的矮牆，模型不會掉下桌
        let wallH: Float = 14
        let walls: [(SCNVector3, CGFloat, CGFloat)] = [
            (SCNVector3(0, wallH / 2, -deskD / 2 - 0.5), CGFloat(deskW), 1),
            (SCNVector3(0, wallH / 2, deskD / 2 + 0.5), CGFloat(deskW), 1),
            (SCNVector3(-deskW / 2 - 0.5, wallH / 2, 0), 1, CGFloat(deskD)),
            (SCNVector3(deskW / 2 + 0.5, wallH / 2, 0), 1, CGFloat(deskD)),
        ]
        for (p, w, d) in walls {
            let n = SCNNode()
            n.position = p
            n.physicsBody = SCNPhysicsBody.static()
            n.physicsBody?.physicsShape = SCNPhysicsShape(geometry: SCNBox(width: w, height: CGFloat(wallH), length: d, chamferRadius: 0), options: nil)
            n.physicsBody?.restitution = 0.4
            scene.rootNode.addChildNode(n)
        }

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
        key.light?.shadowColor = UIColor(white: 0, alpha: 0.55)
        key.light?.spotOuterAngle = 110
        key.light?.attenuationStartDistance = 20
        key.light?.attenuationEndDistance = 120
        key.position = night > 0.5 ? SCNVector3(-26, 30, -10) : SCNVector3(-20, 40, 20)
        key.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(key)

        // 相機：從前上方斜看桌面
        let cam = SCNNode()
        cam.camera = SCNCamera()
        // 手機是直的：用橫向視角，整張桌子的寬度都看得到
        cam.camera?.projectionDirection = .horizontal
        cam.camera?.fieldOfView = 40
        cam.camera?.zNear = 1
        cam.camera?.zFar = 400
        // 從上面斜斜往下看：桌子鋪滿下面四分之三，上面露出房間和窗外
        cam.position = SCNVector3(0, 36, 10)
        cam.look(at: SCNVector3(0, 0, -6))
        scene.rootNode.addChildNode(cam)
        view?.pointOfView = cam

        // 三個模型
        let saved = ToyStore.shared.s.desk3D
        for toy in Toy.allCases {
            guard let img = ToyArt.image(toy.prop) else { continue }
            let node = Voxel.model(img, height: toy.height3D, columns: 30, depth: toy.depthVoxels)
            if toy.rawValue < saved.count, saved[toy.rawValue].count == 3 {
                let v = saved[toy.rawValue]
                let sx = min(deskW / 2 - 6, max(-deskW / 2 + 6, Float(v[0])))
                let sz = min(deskD / 2 - 5, max(-deskD / 2 + 5, Float(v[1])))
                node.position = SCNVector3(sx.isFinite ? sx : 0, 1, sz.isFinite ? sz : 0)
                node.eulerAngles.y = Float(v[2])
            } else {
                let spots: [(Float, Float)] = [(-8, -13), (8, -1), (-3, 13)]
                node.position = SCNVector3(spots[toy.rawValue].0, 1, spots[toy.rawValue].1)
            }
            let body = SCNPhysicsBody(type: .dynamic, shape: SCNPhysicsShape(node: node, options: [.type: SCNPhysicsShape.ShapeType.boundingBox, .keepAsCompound: true]))
            body.mass = 1
            body.friction = 0.6
            body.restitution = 0.25
            body.rollingFriction = 0.1
            body.angularDamping = 0.3
            body.damping = 0.1
            node.physicsBody = body
            node.name = "toy\(toy.rawValue)"
            scene.rootNode.addChildNode(node)
            toys[toy] = node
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

    /// 手指那一點的視線，跟高度 y 的水平面交在哪
    private func planePoint(_ p: CGPoint, y: Float) -> SCNVector3? {
        guard let v = view else { return nil }
        let a = v.unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 0))
        let b = v.unprojectPoint(SCNVector3(Float(p.x), Float(p.y), 1))
        let dy = b.y - a.y
        guard abs(dy) > 0.0001 else { return nil }
        let k = (y - a.y) / dy
        guard k > 0 else { return nil }
        var q = SCNVector3(a.x + (b.x - a.x) * k, y, a.z + (b.z - a.z) * k)
        q.x = min(deskW / 2 - 3, max(-deskW / 2 + 3, q.x))
        q.z = min(deskD / 2 - 3, max(-deskD / 2 + 3, q.z))
        return q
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
                // 甩出去：保留現在的速度，太快的話壓一下
                var vel = b.velocity
                let s = sqrt(vel.x * vel.x + vel.y * vel.y + vel.z * vel.z)
                if s > 70 { vel = SCNVector3(vel.x * 70 / s, vel.y * 70 / s, vel.z * 70 / s) }
                b.velocity = vel
                b.angularVelocity = SCNVector4(Float.random(in: -1...1), 1, Float.random(in: -1...1), Float.random(in: 2...6) * min(1, s / 30))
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
        guard let t = held, let n = toys[t], let b = n.physicsBody else { return }
        let pos = n.presentation.position
        guard let target = planePoint(touch, y: lift) else { return }
        // 用速度把它拉到手指下面，所以撞到別的模型會推開它
        let k: Float = 14
        b.velocity = SCNVector3((target.x - pos.x) * k, (target.y - pos.y) * k, (target.z - pos.z) * k)
        // 拿著的時候慢慢轉正一點，不要一直翻
        let w = b.angularVelocity
        b.angularVelocity = SCNVector4(w.x, w.y, w.z, w.w * 0.9)
    }

    private func savePositions() {
        var out: [[Double]] = []
        for t in Toy.allCases {
            guard let n = toys[t] else { out.append([]); continue }
            let p = n.presentation.position
            out.append([Double(p.x), Double(p.z), Double(n.presentation.eulerAngles.y)])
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
