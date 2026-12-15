// 螢幕廣播擴充和 Vesper App 共用：畫面、聲音放在 App Group 共用資料夾
// ⚠️ 這個檔案要同時勾 Vesper App 和 Broadcast 兩個 Target。
import CoreGraphics
import Foundation

enum ScreenShared {
    /// 和 Xcode 裡兩個 Target 的 App Groups 設定一模一樣（改這一行就好）
    static let groupID = "group.tw.vesper.app"

    /// 每隔幾秒抽一張畫面、最多留幾張、長邊縮到幾點
    static let frameInterval: TimeInterval = 2
    static let maxFrames = 4
    static let maxSide: CGFloat = 640
    /// 影片聲音留最近幾秒（16kHz 單聲道 16-bit，15 秒約 480KB）
    static let audioSeconds = 15

    static var dir: URL? {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        let d = base.appendingPathComponent("screen", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    struct Frame: Codable {
        let file: String
        let t: Double   // timeIntervalSince1970
    }

    struct Status: Codable {
        var live: Bool
        var started: Double
        var updated: Double
    }

    // MARK: 擴充寫入

    static func setLive(_ live: Bool) {
        guard let d = dir else { return }
        let now = Date().timeIntervalSince1970
        var s = status() ?? Status(live: live, started: now, updated: now)
        if live { s.started = now; clearAll() }
        s.live = live
        s.updated = now
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(to: d.appendingPathComponent("status.json"), options: .atomic)
        }
    }

    /// 存一張畫面（輪流覆蓋 frame-0…frame-3）
    static func saveFrame(_ jpeg: Data, slot: Int) {
        guard let d = dir else { return }
        let name = "frame-\(slot % maxFrames).jpg"
        try? jpeg.write(to: d.appendingPathComponent(name), options: .atomic)
        var list = frames().filter { $0.file != name }
        list.append(Frame(file: name, t: Date().timeIntervalSince1970))
        list.sort { $0.t < $1.t }
        if let data = try? JSONEncoder().encode(Array(list.suffix(maxFrames))) {
            try? data.write(to: d.appendingPathComponent("frames.json"), options: .atomic)
        }
    }

    /// 最近的聲音（Int16 原始資料，由舊到新）
    static func saveAudio(_ pcm16: Data) {
        guard let d = dir else { return }
        try? pcm16.write(to: d.appendingPathComponent("audio.raw"), options: .atomic)
    }

    static func clearAll() {
        guard let d = dir else { return }
        for f in (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent != "status.json" {
            try? FileManager.default.removeItem(at: f)
        }
    }

    // MARK: App 讀取

    static func status() -> Status? {
        guard let d = dir, let data = try? Data(contentsOf: d.appendingPathComponent("status.json")) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    static func frames() -> [Frame] {
        guard let d = dir, let data = try? Data(contentsOf: d.appendingPathComponent("frames.json")) else { return [] }
        return (try? JSONDecoder().decode([Frame].self, from: data)) ?? []
    }

    /// maxAge 秒內的畫面，由舊到新；回傳 (JPEG, 幾秒前)
    static func recentFrames(maxAge: TimeInterval = 20) -> [(Data, Double)] {
        guard let d = dir else { return [] }
        let now = Date().timeIntervalSince1970
        return frames().filter { now - $0.t <= maxAge }.compactMap { f in
            guard let data = try? Data(contentsOf: d.appendingPathComponent(f.file)) else { return nil }
            return (data, now - f.t)
        }
    }

    /// 最近的影片聲音（Int16，16kHz），檔案太舊（廣播停了）就不給
    static func recentAudio(maxAge: TimeInterval = 10) -> Data? {
        guard let d = dir else { return nil }
        let url = d.appendingPathComponent("audio.raw")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mod = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mod) <= maxAge else { return nil }
        return try? Data(contentsOf: url)
    }
}
