// 主畫面桌上的三個小模型（2D）：SpriteKit 真實物理。
// 按住拿起來（會晃）、放開掉回桌上彈一下、甩出去會飛、模型之間會撞；位置會記住。
// 手勢由 HomeView 傳進來，這個場景本身不接觸控（SpriteView 設成不接觸控）。
import SpriteKit
import SwiftUI
import UIKit

@MainActor
final class DeskScene: SKScene {
    static let shared: DeskScene = {
        let s = DeskScene(size: CGSize(width: 390, height: 844))
        s.scaleMode = .resizeFill
        s.backgroundColor = .clear
        return s
    }()

    static let floorImageY: CGFloat = 1735      // 房間圖裡桌面上放模型的那條線

    private var nodes: [Toy: SKSpriteNode] = [:]
    private var sparkle: SKShapeNode?
    private var map = SceneMap(size: CGSize(width: 390, height: 844))
    private var floorY: CGFloat = 100

    // 拿著的狀態
    private var held: Toy?
    private var anchor = SKNode()
    private var joint: SKPhysicsJoint?
    private var finger: CGPoint = .zero          // 場景座標
    private var fingerStart: CGPoint = .zero
    private var grabbedAt: TimeInterval = 0
    private var history: [(CGPoint, TimeInterval)] = []
    private(set) var lifted = false
    private var lastTime: TimeInterval = 0
    private var restSince: TimeInterval = 0
    private var stillSince: TimeInterval = 0
    /// 都停著、沒人拿：主畫面就少畫幾格省電
    private(set) var calm = false

    override func didMove(to view: SKView) {
        view.allowsTransparency = true
        view.backgroundColor = .clear
        physicsWorld.gravity = CGVector(dx: 0, dy: -14)
        if anchor.parent == nil {
            let b = SKPhysicsBody(circleOfRadius: 1)
            b.isDynamic = false
            b.categoryBitMask = 0
            b.collisionBitMask = 0
            b.contactTestBitMask = 0
            anchor.physicsBody = b
            addChild(anchor)
        }
        layout()
    }

    override func didChangeSize(_ oldSize: CGSize) {
        super.didChangeSize(oldSize)
        layout()
    }

    private func sceneY(_ screenY: CGFloat) -> CGFloat { size.height - screenY }
    private func toScene(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: size.height - p.y) }
    private func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: size.height - p.y) }

    /// 螢幕大小變了：重算桌面、牆、模型大小
    private func layout() {
        guard size.width > 10, size.height > 10 else { return }
        map = SceneMap(size: size)
        floorY = sceneY(map.pt(CGPoint(x: 0, y: Self.floorImageY)).y)
        // 桌面和左右兩邊；上面開很高，丟出去還會掉回來
        let box = CGRect(x: 0, y: floorY, width: size.width, height: size.height * 4)
        let edge = SKPhysicsBody(edgeLoopFrom: box)
        edge.friction = 0.7
        edge.restitution = 0.2
        physicsBody = edge

        let saved = ToyStore.shared.s.desk2D
        for toy in Toy.allCases {
            guard let img = ToyArt.image(toy.prop) else { continue }
            let h = toy.deskHeight * map.scale
            let sz = CGSize(width: h * img.size.width / img.size.height, height: h)
            if let n = nodes[toy] {
                guard abs(n.size.height - sz.height) > 0.5 else { continue }
                n.removeFromParent()
                nodes[toy] = nil
            }
            let tex = SKTexture(image: img)
            tex.filteringMode = .nearest
            let n = SKSpriteNode(texture: tex, size: sz)
            let body = SKPhysicsBody(texture: tex, alphaThreshold: 0.4, size: sz)
            body.friction = 0.6
            body.restitution = 0.25
            body.angularDamping = 0.6
            body.linearDamping = 0.15
            body.density = 1
            n.physicsBody = body
            n.name = "toy\(toy.rawValue)"
            if toy.rawValue < saved.count, saved[toy.rawValue].count == 3 {
                let v = saved[toy.rawValue]
                let sp = map.pt(CGPoint(x: v[0], y: v[1]))
                n.position = CGPoint(x: min(size.width - 10, max(10, sp.x)), y: max(floorY + sz.height / 2, sceneY(sp.y)))
                n.zRotation = CGFloat(v[2])
            } else {
                n.position = CGPoint(x: map.pt(CGPoint(x: toy.deskX, y: 0)).x, y: floorY + sz.height / 2 + 2)
            }
            addChild(n)
            nodes[toy] = n
        }
        if sparkle == nil, let g = nodes[.garden] {
            let s = SKShapeNode(circleOfRadius: 2.5)
            s.fillColor = .white
            s.strokeColor = .clear
            s.glowWidth = 6
            s.alpha = 0
            s.position = CGPoint(x: 0, y: g.size.height * 0.65)
            g.addChild(s)
            sparkle = s
        }
    }

    // MARK: 從 HomeView 來的手勢（螢幕座標）

    /// 按到哪個模型（有一點寬容）
    func hit(_ screen: CGPoint) -> Toy? {
        let p = toScene(screen)
        var best: (Toy, CGFloat)?
        for (toy, n) in nodes {
            let f = n.frame.insetBy(dx: -10, dy: -10)
            guard f.contains(p) else { continue }
            let d = hypot(p.x - n.position.x, p.y - n.position.y)
            if best == nil || d < best!.1 { best = (toy, d) }
        }
        return best?.0
    }

    func screenPosition(_ toy: Toy) -> CGPoint? { nodes[toy].map { toScreen($0.position) } }

    func grab(_ toy: Toy, at screen: CGPoint) {
        release(velocity: .zero, throwIt: false)
        calm = false
        held = toy
        finger = toScene(screen)
        fingerStart = finger
        grabbedAt = lastTime
        history = [(finger, lastTime)]
        lifted = false
    }

    func move(to screen: CGPoint) {
        guard held != nil else { return }
        finger = toScene(screen)
        history.append((finger, lastTime))
        if history.count > 6 { history.removeFirst() }
        if !lifted, hypot(finger.x - fingerStart.x, finger.y - fingerStart.y) > 6 { lift() }
    }

    /// 放開；velocity 是 SwiftUI 給的手指速度（螢幕座標，點／秒）
    func release(velocity: CGSize, throwIt: Bool = true) {
        if let j = joint { physicsWorld.remove(j); joint = nil }
        if throwIt, lifted, let t = held, let b = nodes[t]?.physicsBody {
            let v = CGVector(dx: velocity.width, dy: -velocity.height)
            let speed = hypot(v.dx, v.dy)
            if speed > 250 {
                let k = min(1, 1800 / speed) * 0.85
                b.velocity = CGVector(dx: v.dx * k, dy: v.dy * k)
                b.angularVelocity += CGFloat.random(in: -4...4)
            }
        }
        held = nil
        lifted = false
    }

    /// 只是點一下：放掉，不動它
    func cancel() { release(velocity: .zero, throwIt: false) }

    private func lift() {
        guard let t = held, let n = nodes[t], let b = n.physicsBody, joint == nil else { return }
        lifted = true
        anchor.position = finger
        // 從按到的那一點吊起來，所以會自然地晃
        let grabPoint = CGPoint(x: min(n.frame.maxX, max(n.frame.minX, fingerStart.x)), y: min(n.frame.maxY, max(n.frame.minY, fingerStart.y)))
        let j = SKPhysicsJointSpring.joint(withBodyA: anchor.physicsBody!, bodyB: b, anchorA: anchor.position, anchorB: grabPoint)
        j.frequency = 5
        j.damping = 0.7
        physicsWorld.add(j)
        joint = j
        b.isResting = false
    }

    // MARK: 每一格

    override func update(_ currentTime: TimeInterval) {
        lastTime = currentTime
        // 按著不動超過 0.25 秒也會拿起來
        if held != nil, !lifted, grabbedAt > 0, currentTime - grabbedAt > 0.25 { lift() }
        if grabbedAt == 0, held != nil { grabbedAt = currentTime }
        if lifted {
            let lift = CGFloat(min(1, (currentTime - grabbedAt) / 0.2)) * 14
            anchor.position = CGPoint(x: finger.x, y: finger.y + lift)
        }
        // 跑出畫面的拉回來
        for (_, n) in nodes where n.position.x < -40 || n.position.x > size.width + 40 || n.position.y < floorY - 60 {
            n.position = CGPoint(x: size.width / 2, y: floorY + n.size.height)
            n.physicsBody?.velocity = .zero
        }
        // 都停下來兩秒後記住位置
        let still = nodes.values.allSatisfy { node in
            guard let v = node.physicsBody?.velocity else { return true }
            return hypot(v.dx, v.dy) < 3
        }
        if !still || held != nil { restSince = currentTime; stillSince = currentTime }
        else if restSince > 0, currentTime - restSince > 2 { restSince = 0; savePositions() }
        calm = held == nil && still && currentTime - stillSince > 0.5
    }

    private func savePositions() {
        var out: [[Double]] = []
        for toy in Toy.allCases {
            guard let n = nodes[toy] else { out.append([]); continue }
            let ip = map.image(toScreen(n.position))
            out.append([Double(ip.x), Double(ip.y), Double(n.zRotation)])
        }
        ToyStore.shared.s.desk2D = out
        ToyStore.shared.save()
    }

    /// 晚上模型暗一點，菜可以收的時候菜園上面會閃
    func setLight(night: Double, dusk: Double, gardenReady: Bool) {
        let tint = SKColor(red: 0.12, green: 0.12, blue: 0.3, alpha: 1)
        for n in nodes.values {
            n.color = tint
            n.colorBlendFactor = CGFloat(0.5 * night + 0.15 * dusk)
        }
        guard let s = sparkle else { return }
        if gardenReady, s.action(forKey: "blink") == nil {
            s.run(.repeatForever(.sequence([.fadeAlpha(to: 1, duration: 0.6), .fadeAlpha(to: 0.15, duration: 0.9)])), withKey: "blink")
        } else if !gardenReady, s.action(forKey: "blink") != nil {
            s.removeAction(forKey: "blink")
            s.alpha = 0
        }
    }
}
