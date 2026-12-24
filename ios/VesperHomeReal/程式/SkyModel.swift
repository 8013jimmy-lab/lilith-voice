// 主畫面的天空：太陽、月亮、金星、星星的真實位置（台中），天空顏色、四季，和台中現在的天氣
// 位置用簡化的天文公式在手機上算，不用網路；天氣每 20 分鐘從 Open-Meteo 抓一次（免費、不用金鑰）
import Combine
import Foundation
import SwiftUI

// MARK: - 顏色

struct RGB: Equatable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) { self.init(Double((hex >> 16) & 255) / 255, Double((hex >> 8) & 255) / 255, Double(hex & 255) / 255) }
    func mix(_ o: RGB, _ t: Double) -> RGB {
        let t = min(1, max(0, t))
        return RGB(r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t)
    }
    func scaled(_ k: Double) -> RGB { RGB(r * k, g * k, b * k) }
    var gray: RGB { let l = r * 0.3 + g * 0.59 + b * 0.11; return RGB(l, l, l) }
    var color: Color { Color(red: r, green: g, blue: b) }
}

func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(1, max(0, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
}

/// 0～1 的固定亂數（同一個 seed 每次都一樣）
func hash01(_ n: Int, _ salt: Int = 0) -> Double {
    var x = UInt64(bitPattern: Int64(n &* 374761393 &+ salt &* 668265263))
    x = (x ^ (x >> 13)) &* 1274126177
    x = x ^ (x >> 16)
    return Double(x & 0xFFFFFF) / Double(0xFFFFFF)
}

// MARK: - 天文

enum Astro {
    static let lat = 24.1477, lon = 120.6736   // 台中
    static let rad = Double.pi / 180

    struct HorizonPos { var alt: Double; var az: Double }   // 度；方位角從北往東

    static func days(_ d: Date) -> Double { d.timeIntervalSince1970 / 86400 + 2440587.5 - 2451545.0 }

    static func obliquity(_ d: Double) -> Double { 23.439 - 0.00000036 * d }

    /// 地方恆星時（度）
    static func lst(_ d: Double) -> Double { norm(280.46061837 + 360.98564736629 * d + lon) }

    static func norm(_ x: Double) -> Double { var v = x.truncatingRemainder(dividingBy: 360); if v < 0 { v += 360 }; return v }

    static func horizon(ra: Double, dec: Double, lst: Double) -> HorizonPos {
        let h = (lst - ra) * rad, dd = dec * rad, p = lat * rad
        let alt = asin(sin(p) * sin(dd) + cos(p) * cos(dd) * cos(h))
        let az = atan2(-cos(dd) * sin(h), sin(dd) * cos(p) - cos(dd) * cos(h) * sin(p))
        return HorizonPos(alt: alt / rad, az: norm(az / rad))
    }

    static func eclToEq(lon l: Double, lat b: Double, eps: Double) -> (ra: Double, dec: Double) {
        let l = l * rad, b = b * rad, e = eps * rad
        let x = cos(b) * cos(l), y = cos(b) * sin(l), z = sin(b)
        let ye = y * cos(e) - z * sin(e), ze = y * sin(e) + z * cos(e)
        return (norm(atan2(ye, x) / rad), atan2(ze, sqrt(x * x + ye * ye)) / rad)
    }

    /// 太陽黃經（度）
    static func sunLon(_ d: Double) -> Double {
        let g = norm(357.529 + 0.98560028 * d) * rad
        return norm(280.459 + 0.98564736 * d + 1.915 * sin(g) + 0.020 * sin(2 * g))
    }

    static func sun(_ d: Double) -> HorizonPos {
        let eq = eclToEq(lon: sunLon(d), lat: 0, eps: obliquity(d))
        return horizon(ra: eq.ra, dec: eq.dec, lst: lst(d))
    }

    /// 月亮：位置、亮的比例、是不是漸盈、相位角（0 = 滿月，180 = 新月）
    struct Moon { var pos: HorizonPos; var lit: Double; var waxing: Bool; var phaseAngle: Double }

    static func moon(_ d: Double) -> Moon {
        let L = 218.316 + 13.176396 * d, M = (134.963 + 13.064993 * d) * rad, F = (93.272 + 13.229350 * d) * rad
        let D = (297.850 + 12.190749 * d) * rad
        let lonM = norm(L + 6.289 * sin(M) + 1.274 * sin(2 * D - M) + 0.658 * sin(2 * D))
        let latM = 5.128 * sin(F)
        let eq = eclToEq(lon: lonM, lat: latM, eps: obliquity(d))
        let elong = norm(lonM - sunLon(d))
        let i = 180 - (elong <= 180 ? elong : 360 - elong)
        return Moon(pos: horizon(ra: eq.ra, dec: eq.dec, lst: lst(d)), lit: (1 + cos(i * rad)) / 2, waxing: elong < 180, phaseAngle: i)
    }

    /// 金星（行星軌道根數，JPL 近似值）
    static func venus(_ d: Double) -> HorizonPos {
        let T = d / 36525
        func helio(a: Double, e: Double, I: Double, L: Double, w: Double, O: Double) -> (Double, Double, Double) {
            let M = norm(L - w) * rad, om = (w - O) * rad, Om = O * rad, inc = I * rad
            var E = M + e * sin(M)
            for _ in 0..<6 { E = E - (E - e * sin(E) - M) / (1 - e * cos(E)) }
            let xp = a * (cos(E) - e), yp = a * sqrt(1 - e * e) * sin(E)
            let x = (cos(om) * cos(Om) - sin(om) * sin(Om) * cos(inc)) * xp + (-sin(om) * cos(Om) - cos(om) * sin(Om) * cos(inc)) * yp
            let y = (cos(om) * sin(Om) + sin(om) * cos(Om) * cos(inc)) * xp + (-sin(om) * sin(Om) + cos(om) * cos(Om) * cos(inc)) * yp
            let z = sin(om) * sin(inc) * xp + cos(om) * sin(inc) * yp
            return (x, y, z)
        }
        let v = helio(a: 0.72333566, e: 0.00677672, I: 3.39467605, L: 181.97909950 + 58517.81538729 * T, w: 131.60246718, O: 76.67984255)
        let e = helio(a: 1.00000261, e: 0.01671123, I: -0.00001531, L: 100.46457166 + 35999.37244981 * T, w: 102.93768193, O: 0)
        let x = v.0 - e.0, y = v.1 - e.1, z = v.2 - e.2
        let lonV = norm(atan2(y, x) / rad), latV = atan2(z, sqrt(x * x + y * y)) / rad
        let eq = eclToEq(lon: lonV, lat: latV, eps: obliquity(d))
        return horizon(ra: eq.ra, dec: eq.dec, lst: lst(d))
    }

    /// 背景星星：赤經、赤緯、亮度（0～1，越大越亮）
    struct Star { let ra: Double; let sinDec: Double; let cosDec: Double; let mag: Double; let seed: Int }

    /// 真正的星空：肉眼看得到的亮星，照真實位置（CampStars.bin，每顆是 赤經、赤緯、星等、色指數，亮的在前面）。
    /// 檔案不在的時候用原本的亂數星星。
    static let stars: [Star] = {
        guard let u = Bundle.main.url(forResource: "CampStars", withExtension: "bin"), let d = try? Data(contentsOf: u), d.count >= 16 else { return Astro.randomStars }
        let v = d.withUnsafeBytes { Array($0.bindMemory(to: Float32.self)) }
        return (0..<min(1600, v.count / 4)).map { i in
            let dec = Double(v[i * 4 + 1]) * Astro.rad, m = Double(v[i * 4 + 2])
            return Star(ra: Double(v[i * 4]), sinDec: sin(dec), cosDec: cos(dec), mag: pow(min(1, max(0, (5.4 - m) / 5.4)), 1.6), seed: i)
        }
    }()

    private static let randomStars: [Star] = (0..<1400).map { i in
        let dec = asin(hash01(i, 1) * 2 - 1)
        return Star(ra: hash01(i, 2) * 360, sinDec: sin(dec), cosDec: cos(dec), mag: pow(hash01(i, 3), 3), seed: i)
    }
}

// MARK: - 天氣

struct WeatherNow: Codable, Equatable {
    var temp: Double?
    var code: Int = 0
    var cloud: Double = 0.2     // 0～1
    var wind: Double = 5        // km/h
    var time: Date = .distantPast

    var rain: Double {          // 0～1 雨有多大
        switch code {
        case 51, 56: return 0.2
        case 53, 57: return 0.3
        case 55: return 0.4
        case 61, 66: return 0.45
        case 63: return 0.7
        case 65, 67: return 1
        case 80: return 0.5
        case 81: return 0.8
        case 82: return 1
        case 95, 96, 99: return 0.9
        default: return 0
        }
    }
    var fog: Double { code == 45 || code == 48 ? 0.7 : 0 }
    var thunder: Bool { code >= 95 }
    var windiness: Double { min(1, max(0, (wind - 8) / 30)) }   // 0～1

    /// 設定裡「預覽天氣」用
    static func preview(_ key: String, real: WeatherNow) -> WeatherNow {
        var w = real
        switch key {
        case "clear": w.code = 0; w.cloud = 0.05; w.wind = 4
        case "cloudy": w.code = 3; w.cloud = 0.85; w.wind = 10
        case "rain": w.code = 63; w.cloud = 1; w.wind = 14
        case "storm": w.code = 95; w.cloud = 1; w.wind = 30
        case "fog": w.code = 45; w.cloud = 0.6; w.wind = 3
        case "wind": w.code = 2; w.cloud = 0.5; w.wind = 40
        default: break
        }
        return w
    }
}

@MainActor
final class WeatherStore: ObservableObject {
    static let shared = WeatherStore()
    @Published var now: WeatherNow
    private var loop: Task<Void, Never>?

    init() {
        if let d = UserDefaults.standard.data(forKey: "homeWeather"), let w = try? JSONDecoder().decode(WeatherNow.self, from: d) { now = w }
        else { now = WeatherNow() }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 20 * 60 * 1_000_000_000)
            }
        }
    }

    func refresh() async {
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            URLQueryItem(name: "latitude", value: String(Astro.lat)),
            URLQueryItem(name: "longitude", value: String(Astro.lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,cloud_cover,wind_speed_10m"),
            URLQueryItem(name: "timezone", value: "Asia/Taipei"),
        ]
        guard let url = c.url, let got = try? await URLSession.shared.data(from: url),
              let j = try? JSONSerialization.jsonObject(with: got.0) as? [String: Any],
              let cur = j["current"] as? [String: Any] else { return }
        var w = WeatherNow()
        w.temp = cur["temperature_2m"] as? Double
        w.code = (cur["weather_code"] as? Int) ?? Int((cur["weather_code"] as? Double) ?? 0)
        w.cloud = ((cur["cloud_cover"] as? Double) ?? 20) / 100
        w.wind = (cur["wind_speed_10m"] as? Double) ?? 5
        w.time = Date()
        now = w
        if let d = try? JSONEncoder().encode(w) { UserDefaults.standard.set(d, forKey: "homeWeather") }
    }
}

// MARK: - 某一刻的整個天空

struct SkyState {
    var date: Date
    var sun: Astro.HorizonPos
    var moon: Astro.Moon
    var venus: Astro.HorizonPos
    var lst: Double
    var weather: WeatherNow
    var season: Double          // 1 = 夏至，-1 = 冬至
    var morning: Bool
    // 三張圖的比例
    var wDay: Double, wDusk: Double, wNight: Double
    var skyTop: RGB, skyMid: RGB, skyHorizon: RGB
    var starAlpha: Double
    /// 金星的光：0 = 白（白天），1 = 橘（晚上）
    var venusWarm: Double

    /// 每一格畫面都會算一次，日曆只建一次
    private static let calendar = Calendar(identifier: .gregorian)

    init(date: Date, weather: WeatherNow) {
        self.date = date
        self.weather = weather
        let d = Astro.days(date)
        sun = Astro.sun(d)
        moon = Astro.moon(d)
        venus = Astro.venus(d)
        lst = Astro.lst(d)
        let doy = Double(Self.calendar.ordinality(of: .day, in: .year, for: date) ?? 172)
        season = cos((doy - 172) / 365.25 * 2 * .pi)
        morning = sun.az < 180
        let h = sun.alt
        wDay = smooth(1, 9, h)
        wNight = 1 - smooth(-11, -4, h)
        wDusk = max(0, 1 - wDay - wNight)

        // 天空顏色（天頂、中間、地平線），照太陽高度慢慢變；清晨和黃昏分開
        typealias K = (h: Double, top: UInt32, mid: UInt32, hor: UInt32)
        let dusk: [K] = [
            (-90, 0x05081a, 0x080c22, 0x0d1430),
            (-15, 0x070b22, 0x0b1230, 0x16204a),
            (-9, 0x0e1438, 0x1d2458, 0x3b3570),
            (-5, 0x1d2152, 0x3a3478, 0x8a4c78),
            (-1.5, 0x2c3170, 0x6a4a8c, 0xe0745a),
            (2.5, 0x3a58a8, 0x8a78b0, 0xf6a25e),
            (8, 0x2f6ad0, 0x6ea2e0, 0xf4c590),
            (20, 0x2163d8, 0x4c92ea, 0x9ccaf2),
            (90, 0x1a5ad6, 0x3f88e6, 0x86bcf0),
        ]
        let dawn: [K] = [
            (-90, 0x05081a, 0x080c22, 0x0d1430),
            (-15, 0x070b22, 0x0b1230, 0x16204a),
            (-9, 0x101840, 0x24306a, 0x4a5488),
            (-5, 0x22306a, 0x4a5a94, 0xa8a8c4),   // 魚肚白
            (-1.5, 0x3a4c90, 0x8a8cbc, 0xf0c8c0),
            (2.5, 0x4a6cba, 0x9ab4dc, 0xfcd8a8),
            (8, 0x3874d4, 0x78aee6, 0xf4dcb4),
            (20, 0x2163d8, 0x4c92ea, 0x9ccaf2),
            (90, 0x1a5ad6, 0x3f88e6, 0x86bcf0),
        ]
        let keys = morning ? dawn : dusk
        var top = RGB(hex: keys[0].top), mid = RGB(hex: keys[0].mid), hor = RGB(hex: keys[0].hor)
        for i in 1..<keys.count where h >= keys[i - 1].h {
            let a = keys[i - 1], b = keys[i]
            let t = h >= b.h ? 1 : (h - a.h) / (b.h - a.h)
            top = RGB(hex: a.top).mix(RGB(hex: b.top), t)
            mid = RGB(hex: a.mid).mix(RGB(hex: b.mid), t)
            hor = RGB(hex: a.hor).mix(RGB(hex: b.hor), t)
        }
        // 冬天的白天淡一點、夏天藍深一點
        let winter = max(0, -season) * wDay, summer = max(0, season) * wDay
        top = top.mix(top.gray.scaled(1.15), 0.12 * winter).mix(top.scaled(0.92), 0.15 * summer)
        mid = mid.mix(mid.gray.scaled(1.1), 0.12 * winter)
        // 陰天、下雨：變灰變暗
        let gloom = min(1, max(0, (weather.cloud - 0.5) * 1.4) + weather.rain * 0.6)
        let dayW = wDay, rainW = weather.rain
        func dull(_ c: RGB) -> RGB { c.mix(c.gray.scaled(0.8 + 0.2 * dayW), 0.75 * gloom).scaled(1 - 0.25 * rainW) }
        skyTop = dull(top); skyMid = dull(mid); skyHorizon = dull(hor)
        starAlpha = (1 - smooth(-14, -5, h)) * (1 - 0.85 * min(1, weather.cloud * 1.1 + weather.rain))
        venusWarm = 1 - smooth(-3, 6, h)
    }
}
