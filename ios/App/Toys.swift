// 桌上的三個小模型（釣魚、篝火、種菜）：圖片、魚和蔬菜的資料、存檔
// 圖片放在 Assets.xcassets：VesperPropFishing/Camp/Garden、VesperLake/Camp/Garden + Day/Dusk/Night、VesperFishSheet、VesperVeggieSheet
import Combine
import SwiftUI
import UIKit

enum Toy: Int, CaseIterable, Codable {
    case fishing, camp, garden

    var prop: String { ["VesperPropFishing", "VesperPropCamp", "VesperPropGarden"][rawValue] }
    var scene: String { ["VesperLake", "VesperCamp", "VesperGarden"][rawValue] }
    var title: String { ["湖邊", "篝火", "菜園"][rawValue] }
    /// 放在 2D 桌上的高度（原圖像素，跟房間圖同一個比例）
    var deskHeight: CGFloat { [130, 120, 80][rawValue] }
    /// 2D 桌上一開始的位置（原圖 x）
    var deskX: CGFloat { [380, 540, 700][rawValue] }
    /// 3D 桌上的高度和厚度
    var height3D: Float { [10, 9, 6][rawValue] }
    var depthVoxels: Int { [6, 8, 12][rawValue] }
}

// MARK: - 圖片

enum ToyArt {
    private static var cache: [String: UIImage] = [:]

    static func image(_ name: String) -> UIImage? {
        if let i = cache[name] { return i }
        guard let i = UIImage(named: name) else { return nil }
        cache[name] = i
        return i
    }

    /// 從一張大圖切出一格（col, row），格子大小 w×h 像素
    static func cell(_ sheet: String, col: Int, row: Int, w: Int, h: Int) -> UIImage? {
        let key = "\(sheet)#\(col),\(row)"
        if let i = cache[key] { return i }
        guard let src = image(sheet)?.cgImage,
              let cg = src.cropping(to: CGRect(x: col * w, y: row * h, width: w, height: h)) else { return nil }
        let i = UIImage(cgImage: cg)
        cache[key] = i
        return i
    }

    static func fish(_ i: Int) -> UIImage? { cell("VesperFishSheet", col: i % 4, row: i / 4, w: 192, h: 128) }
    static func veggie(_ crop: Int, stage: Int) -> UIImage? { cell("VesperVeggieSheet", col: stage, row: crop, w: 128, h: 128) }

    private static var swiftUICache: [String: Image] = [:]
    static func swiftUI(_ name: String) -> Image {
        if let i = swiftUICache[name] { return i }
        let i = Image(uiImage: image(name) ?? UIImage())
        swiftUICache[name] = i
        return i
    }
    static func swiftUI(_ ui: UIImage?, key: String) -> Image {
        if let i = swiftUICache[key] { return i }
        let i = Image(uiImage: ui ?? UIImage()).interpolation(.none)
        swiftUICache[key] = i
        return i
    }
}

// MARK: - 魚

struct FishKind {
    let name: String
    let minCm: Double, maxCm: Double
    /// 這時候這種魚有多容易上鉤
    let weight: (_ night: Double, _ dusk: Double, _ rain: Double, _ season: Double) -> Double
}

enum Fishes {
    static let all: [FishKind] = [
        FishKind(name: "鱸魚", minCm: 20, maxCm: 55) { _, dusk, _, _ in 1 + 1.5 * dusk },
        FishKind(name: "鯉魚", minCm: 25, maxCm: 70) { _, _, rain, _ in 1.1 + 0.8 * rain },
        FishKind(name: "香魚", minCm: 12, maxCm: 25) { night, _, _, season in (season > 0.2 ? 1 : 0.15) * (1 - 0.7 * night) },
        FishKind(name: "虹鱒", minCm: 20, maxCm: 50) { _, _, _, season in season < -0.2 ? 1 : 0.2 },
        FishKind(name: "鯰魚", minCm: 30, maxCm: 90) { night, _, rain, _ in 0.2 + 1.4 * night + 0.4 * rain },
        FishKind(name: "錦鯉", minCm: 30, maxCm: 70) { _, _, _, _ in 0.22 },
        FishKind(name: "吳郭魚", minCm: 15, maxCm: 35) { _, _, _, season in 1.4 + 0.3 * season },
        FishKind(name: "藍鰓太陽魚", minCm: 10, maxCm: 22) { night, _, _, _ in 0.8 * (1 - 0.6 * night) },
        FishKind(name: "溪哥", minCm: 8, maxCm: 15) { _, _, _, _ in 0.8 },
        FishKind(name: "花鰍", minCm: 8, maxCm: 18) { _, _, rain, _ in 0.4 + 0.8 * rain },
        FishKind(name: "鰕虎", minCm: 5, maxCm: 12) { _, _, _, _ in 0.6 },
        FishKind(name: "霓虹燈魚", minCm: 2, maxCm: 4) { night, _, _, _ in 0.04 + 0.1 * night },
    ]

    static func pick(sky: SkyState) -> (Int, Double) {
        let w = all.map { max(0.001, $0.weight(sky.wNight, sky.wDusk, sky.weather.rain, sky.season)) }
        var r = Double.random(in: 0..<w.reduce(0, +))
        var i = 0
        for (k, x) in w.enumerated() { r -= x; if r <= 0 { i = k; break } }
        let f = all[i]
        let cm = f.minCm + (f.maxCm - f.minCm) * pow(Double.random(in: 0...1), 1.6)
        return (i, (cm * 10).rounded() / 10)
    }
}

// MARK: - 蔬菜

struct VeggieKind {
    let name: String
    let hours: Double      // 一直有水的話幾小時長好
}

enum Veggies {
    // 順序跟 VesperVeggieSheet 的列一樣
    static let all: [VeggieKind] = [
        VeggieKind(name: "番茄", hours: 6),
        VeggieKind(name: "青江菜", hours: 3),
        VeggieKind(name: "紅蘿蔔", hours: 5),
        VeggieKind(name: "草莓", hours: 8),
        VeggieKind(name: "玉米", hours: 10),
        VeggieKind(name: "南瓜", hours: 16),
    ]
    static let dryRate = 0.4        // 沒澆水長得比較慢，但不會死
    static let wetHours = 8.0       // 澆一次水濕多久
}

// MARK: - 存檔

@MainActor
final class ToyStore: ObservableObject {
    static let shared = ToyStore()

    struct Plot: Codable {
        var crop = -1               // -1 = 空的
        var growth = 0.0            // 已經長了幾小時（有水的等值）
        var updated = Date.distantPast
        var wetUntil = Date.distantPast
    }

    struct Saved: Codable {
        var fishCount = [Int](repeating: 0, count: 12)
        var fishBest = [Double](repeating: 0, count: 12)
        var harvest = [Int](repeating: 0, count: 6)
        var plots = [Plot](repeating: Plot(), count: 6)
        var desk2D: [[Double]] = []     // 每個模型 [x, y, 角度]，原圖座標
        var desk3D: [[Double]] = []     // 每個模型 [x, z, 角度]
        var fuel = 0.7
        var fuelAt = Date()
        var marshmallows = 0
    }

    @Published var s: Saved

    init() {
        if let d = UserDefaults.standard.data(forKey: "vesperToys"), let v = try? JSONDecoder().decode(Saved.self, from: d) { s = v }
        else { s = Saved() }
    }

    func save() {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "vesperToys") }
    }

    // MARK: 菜園

    /// 把每塊地長到現在；下雨就算有澆水
    func growGarden(now: Date = Date(), raining: Bool) {
        // 長大只是用時間算的，不用每秒存；下雨讓土變濕才存
        var rained = false
        var next = s.plots
        for i in next.indices {
            var p = next[i]
            if p.crop >= 0, p.updated < now {
                let from = p.updated == .distantPast ? now : p.updated
                let total = now.timeIntervalSince(from) / 3600
                let wet = max(0, min(now, p.wetUntil).timeIntervalSince(from) / 3600)
                p.growth += min(total, wet) + max(0, total - wet) * Veggies.dryRate
            }
            if raining, p.wetUntil < now.addingTimeInterval(1.5 * 3600) { p.wetUntil = now.addingTimeInterval(2 * 3600); rained = true }
            p.updated = now
            next[i] = p
        }
        s.plots = next
        if rained { save() }
    }

    /// 0 種子、1 發芽、2 長大中、3 可以收
    func stage(_ i: Int) -> Int {
        let p = s.plots[i]
        guard p.crop >= 0 else { return -1 }
        let k = p.growth / Veggies.all[p.crop].hours
        return k >= 1 ? 3 : (k >= 0.5 ? 2 : (k >= 0.15 ? 1 : 0))
    }

    func isWet(_ i: Int, now: Date = Date()) -> Bool { s.plots[i].wetUntil > now }

    var gardenReady: Bool { s.plots.indices.contains { stage($0) == 3 } }

    func plant(_ i: Int, crop: Int) {
        s.plots[i] = Plot(crop: crop, growth: 0, updated: Date(), wetUntil: s.plots[i].wetUntil)
        save()
    }

    func water(_ i: Int) {
        s.plots[i].wetUntil = Date().addingTimeInterval(Veggies.wetHours * 3600)
        save()
    }

    func harvest(_ i: Int) -> Int? {
        let c = s.plots[i].crop
        guard c >= 0, stage(i) == 3 else { return nil }
        s.harvest[c] += 1
        s.plots[i] = Plot(crop: -1, growth: 0, updated: Date(), wetUntil: s.plots[i].wetUntil)
        save()
        return c
    }

    // MARK: 篝火

    /// 柴火 0.3～1：每 10 分鐘少 0.1，最小 0.3，不會熄
    var fuel: Double {
        let mins = Date().timeIntervalSince(s.fuelAt) / 60
        return max(0.3, s.fuel - mins * 0.01)
    }

    func addLog() {
        s.fuel = min(1, fuel + 0.25)
        s.fuelAt = Date()
        save()
    }

    // MARK: 釣魚

    /// 記下釣到的魚；回傳是不是第一次、是不是新紀錄
    func caught(_ i: Int, cm: Double) -> (first: Bool, record: Bool) {
        let first = s.fishCount[i] == 0
        let record = !first && cm > s.fishBest[i]
        s.fishCount[i] += 1
        s.fishBest[i] = max(s.fishBest[i], cm)
        save()
        return (first, record)
    }
}
