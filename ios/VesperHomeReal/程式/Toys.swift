// 桌上的小營火：圖片和存檔
// 圖片放在 Assets.xcassets：VesperPropCamp、VesperCampDay/Dusk/Night
import Combine
import SwiftUI
import UIKit

/// 桌上的小模型。釣魚（0）和種菜（2）拿掉了，營火照舊是 1，以前記住的位置才對得上
enum Toy: Int, CaseIterable, Codable {
    case camp = 1

    /// 存檔裡位置那一排有幾格（以前三個模型）
    static let slots = 3

    var prop: String { "VesperPropCamp" }
    var scene: String { "VesperCamp" }
    var title: String { "篝火" }
    /// 放在 2D 桌上的高度（原圖像素，跟房間圖同一個比例）
    var deskHeight: CGFloat { 120 }
    /// 2D 桌上一開始的位置（原圖 x）
    var deskX: CGFloat { 540 }
    /// 3D 桌上的高度和厚度
    var height3D: Float { 9 }
    var depthVoxels: Int { 8 }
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

    private static var swiftUICache: [String: Image] = [:]
    static func swiftUI(_ name: String) -> Image {
        if let i = swiftUICache[name] { return i }
        let i = Image(uiImage: image(name) ?? UIImage())
        swiftUICache[name] = i
        return i
    }
}

// MARK: - 存檔

@MainActor
final class ToyStore: ObservableObject {
    static let shared = ToyStore()

    /// 以前的存檔裡還有釣魚和種菜的紀錄：讀的時候跳過，少了哪一格也照樣讀得起來
    nonisolated struct Saved: Codable {
        var desk2D: [[Double]] = []     // 每個模型 [x, y, 角度]，原圖座標
        var desk3D: [[Double]] = []     // 每個模型 [x, z, 角度]
        var fuel = 0.7
        var fuelAt = Date()
        var marshmallows = 0

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            desk2D = (try? c.decode([[Double]].self, forKey: .desk2D)) ?? []
            desk3D = (try? c.decode([[Double]].self, forKey: .desk3D)) ?? []
            fuel = (try? c.decode(Double.self, forKey: .fuel)) ?? 0.7
            fuelAt = (try? c.decode(Date.self, forKey: .fuelAt)) ?? Date()
            marshmallows = (try? c.decode(Int.self, forKey: .marshmallows)) ?? 0
        }
    }

    @Published var s: Saved

    init() {
        let d = UserDefaults.standard
        guard let old = d.data(forKey: "vesperToys") else { s = Saved(); return }
        // 第一次換成只有營火的版本：把釣魚、種菜的舊紀錄原封不動留一份，App 不會再用到
        if d.data(forKey: "vesperToysBeforeCampOnly") == nil,
           let j = (try? JSONSerialization.jsonObject(with: old)) as? [String: Any], j["plots"] != nil || j["fishCount"] != nil {
            d.set(old, forKey: "vesperToysBeforeCampOnly")
        }
        s = (try? JSONDecoder().decode(Saved.self, from: old)) ?? Saved()
    }

    func save() {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "vesperToys") }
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
}
