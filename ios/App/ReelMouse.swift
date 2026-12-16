// 叫舊 OPPO（上面跑「Vesper 滑鼠」App）在 IG Reels 滑一支。
// OPPO 假裝成 iPhone 的藍牙滑鼠（要開輔助觸控）；這裡透過藍牙 BLE 送指令給它，不走網路。
// 需要在 Xcode 的 Info 加 NSBluetoothAlwaysUsageDescription，Background Modes 勾 Uses Bluetooth LE accessories。
// UUID 要和 android/app/src/main/java/tw/vesper/reelmouse/Protocol.kt 一樣。
import AppIntents
import CoreBluetooth
import SwiftUI
import UIKit

enum ReelMouseError: LocalizedError {
    case bluetoothOff, unauthorized, unsupported, timeout
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothOff: return "iPhone 的藍牙沒開"
        case .unauthorized: return "Vesper 沒有藍牙權限：設定 → Vesper → 打開「藍牙」"
        case .unsupported: return "這支 iPhone 不能用藍牙 BLE"
        case .timeout: return "找不到 OPPO：確認「Vesper 滑鼠」開著、兩支手機靠近一點"
        case .failed(let m): return m
        }
    }
}

final class ReelMouse: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    static let shared = ReelMouse()

    static let serviceUUID = CBUUID(string: "6F0A0001-7C3E-4B8E-9D2A-5E1F3C4B2A10")
    static let commandUUID = CBUUID(string: "6F0A0002-7C3E-4B8E-9D2A-5E1F3C4B2A10")
    static let statusUUID = CBUUID(string: "6F0A0003-7C3E-4B8E-9D2A-5E1F3C4B2A10")

    // 所有藍牙狀態都只在這條佇列上動
    private let queue = DispatchQueue(label: "vesper.reelmouse")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var commandChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private var connecting = false

    private struct Job {
        let id: Int
        let data: Data
        let done: (Error?) -> Void
        var tries = 0
    }
    private var jobs: [Job] = []
    private var inFlight: Job?
    private var nextId = 0

    // MARK: App 內可以直接呼叫的入口

    func next() async throws { try await send("next") }
    func prev() async throws { try await send("prev") }
    func center() async throws { try await send("center") }

    /// 送一個指令（next / prev / center）。OPPO 收到才回來；OPPO 說做不到時會丟出它的原因。
    func send(_ command: String, timeout: TimeInterval = 8) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.nextId += 1
                let id = self.nextId
                var finished = false
                self.jobs.append(Job(id: id, data: Data(command.utf8), done: { err in
                    guard !finished else { return }
                    finished = true
                    if let err { c.resume(throwing: err) } else { c.resume() }
                }))
                self.queue.asyncAfter(deadline: .now() + timeout) { self.expire(id) }
                self.pump()
            }
        }
    }

    // MARK: 流程

    private func pump() {
        guard !jobs.isEmpty, inFlight == nil else { return }
        guard let central else {
            central = CBCentralManager(delegate: self, queue: queue,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: true])
            return   // 等 centralManagerDidUpdateState
        }
        switch central.state {
        case .poweredOn: break
        case .unknown, .resetting: return
        case .poweredOff: return failAll(.bluetoothOff)
        case .unauthorized: return failAll(.unauthorized)
        default: return failAll(.unsupported)
        }
        if let p = peripheral, p.state == .connected, let ch = commandChar {
            var job = jobs.removeFirst()
            job.tries += 1
            inFlight = job
            p.writeValue(job.data, for: ch, type: .withResponse)
            return
        }
        connect()
    }

    private func connect() {
        guard let central, !connecting else { return }
        connecting = true
        // 已經連著（例如上一次還沒斷）就直接用
        if let p = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]).first {
            attach(p)
            central.connect(p)
            return
        }
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
    }

    private func attach(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
    }

    private func dropConnection() {
        peripheral = nil
        commandChar = nil
        statusChar = nil
        connecting = false
    }

    private func failAll(_ error: ReelMouseError) {
        let all = jobs
        jobs.removeAll()
        for j in all { j.done(error) }
    }

    private func finishInFlight(_ error: Error?) {
        guard let job = inFlight else { return }
        inFlight = nil
        job.done(error)
        pump()
    }

    private func expire(_ id: Int) {
        if let k = jobs.firstIndex(where: { $0.id == id }) {
            let job = jobs.remove(at: k)
            job.done(ReelMouseError.timeout)
        } else if inFlight?.id == id {
            finishInFlight(ReelMouseError.timeout)
        }
        // 沒有要送的了：停止找 OPPO
        if jobs.isEmpty, inFlight == nil, connecting {
            central?.stopScan()
            if let p = peripheral, p.state != .connected { central?.cancelPeripheralConnection(p) }
            dropConnection()
        }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { dropConnection() }
        pump()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        central.stopScan()
        attach(peripheral)
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        dropConnection()
        retryAfterDisconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        dropConnection()
        retryAfterDisconnect()
    }

    /// 斷線時正在送的那個再試一次
    private func retryAfterDisconnect() {
        if let job = inFlight {
            inFlight = nil
            if job.tries < 2 { jobs.insert(job, at: 0) }
            else { job.done(ReelMouseError.failed("和 OPPO 的藍牙一直斷線")) }
        }
        pump()
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let s = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.commandUUID, Self.statusUUID], for: s)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        commandChar = service.characteristics?.first(where: { $0.uuid == Self.commandUUID })
        statusChar = service.characteristics?.first(where: { $0.uuid == Self.statusUUID })
        guard commandChar != nil else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        if let s = statusChar { peripheral.setNotifyValue(true, for: s) }
        connecting = false
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let job = inFlight else { return }
        if let error { return finishInFlight(ReelMouseError.failed("送不到 OPPO：\(error.localizedDescription)")) }
        // OPPO 收到後會在 status 回報 ok／err；等一下下，沒等到就當成功
        guard statusChar?.isNotifying == true else { return finishInFlight(nil) }
        queue.asyncAfter(deadline: .now() + 0.8) {
            if self.inFlight?.id == job.id { self.finishInFlight(nil) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.statusUUID, inFlight != nil,
              let data = characteristic.value, let text = String(data: data, encoding: .utf8) else { return }
        if text.hasPrefix("err:") {
            finishInFlight(ReelMouseError.failed("OPPO 說：" + text.dropFirst(4)))
        } else {
            finishInFlight(nil)
        }
    }
}

// MARK: 沒滑過去就再滑一次（要開著螢幕直播）

extension ReelMouse {
    /// 畫面變化低於這個值就當作沒滑過去（0～1，每個點平均亮度差）。可以從 App 的「滑 Reels」區塊看實際數字來調
    static var unchangedBelow: Double {
        get { UserDefaults.standard.object(forKey: "reelUnchangedBelow") as? Double ?? 0.06 }
        set { UserDefaults.standard.set(newValue, forKey: "reelUnchangedBelow") }
    }

    /// 最近一次比對的結果，給 App 畫面顯示
    static var lastCheck: String {
        get { UserDefaults.standard.string(forKey: "reelLastCheck") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "reelLastCheck") }
    }

    /// 送 next / prev。直播開著時，比對滑之前和之後的畫面，幾乎沒變就再送一次（最多一次）。
    /// 直播沒開、或等不到新畫面，就跟以前一樣只送一次。回傳有沒有重滑。
    @discardableResult
    func swipeWithRetry(_ command: String) async throws -> Bool {
        guard command == "next" || command == "prev", ScreenWatch.isLive,
              let before = Self.latestFrame() else {
            try await send(command)
            return false
        }
        try await send(command)
        let sentAt = Date().timeIntervalSince1970
        // OPPO 收到就回應，滑完加上 Reels 換片的動畫大約 1 秒；擴充每 2 秒抽一張，所以最多等 3.5 秒
        var after: (Data, Double)?
        while Date().timeIntervalSince1970 - sentAt < 3.5 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let f = Self.latestFrame(), f.1 > before.1, f.1 >= sentAt + 1.0 { after = f; break }
        }
        guard let after, let diff = Self.difference(before.0, after.0) else {
            Self.lastCheck = "沒等到新畫面，沒有比對"
            return false
        }
        let limit = Self.unchangedBelow
        if diff < limit {
            Self.lastCheck = String(format: "畫面變化 %.3f（低於 %.3f），再滑了一次", diff, limit)
            try await send(command)
            return true
        }
        Self.lastCheck = String(format: "畫面變化 %.3f（低於 %.3f 才會再滑）", diff, limit)
        return false
    }

    /// 最新一張畫面：(JPEG, 抽到的時間)
    static func latestFrame() -> (Data, Double)? {
        guard let d = ScreenShared.dir, let f = ScreenShared.frames().last,
              let data = try? Data(contentsOf: d.appendingPathComponent(f.file)) else { return nil }
        return (data, f.t)
    }

    /// 兩張畫面縮成 24×48 灰階，算每個點平均差多少（0～1）
    static func difference(_ a: Data, _ b: Data) -> Double? {
        guard let x = tiny(a), let y = tiny(b), x.count == y.count, !x.isEmpty else { return nil }
        var sum = 0
        for i in 0..<x.count { sum += abs(Int(x[i]) - Int(y[i])) }
        return Double(sum) / Double(x.count) / 255
    }

    private static func tiny(_ jpeg: Data) -> [UInt8]? {
        guard let img = UIImage(data: jpeg)?.cgImage else { return nil }
        let w = 24, h = 48
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? px : nil
    }
}

// MARK: 給「捷徑」用的動作

/// 捷徑裡：Vesper 回的 action 是 swipe 時，把 command 丟進來（next / prev，也接受「下一支」「上一支」）
struct ReelSwipeIntent: AppIntent {
    static let title: LocalizedStringResource = "Vesper 滑 Reels"
    static let description = IntentDescription("叫舊 OPPO 假裝藍牙滑鼠，在 IG Reels 往上滑（下一支）或往下滑（上一支）。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "動作", description: "next（下一支）、prev（上一支）、center（游標歸位）、throw（寶可夢丟球）、ok（按確定）或 close（按 X）", default: "next")
    var command: String

    static var parameterSummary: some ParameterSummary {
        Summary("叫 OPPO 滑 Reels：\(\.$command)")
    }

    func perform() async throws -> some IntentResult {
        let cmd = Self.normalize(command)
        if cmd == "next" || cmd == "prev" {
            try await ReelMouse.shared.swipeWithRetry(cmd)   // 開著直播時，沒滑過去會再滑一次
        } else {
            try await ReelMouse.shared.send(cmd)
        }
        return .result()
    }

    static func normalize(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("throw:") { return t }
        if t.hasPrefix("tap:") || t.hasPrefix("point:") { return t }
        if t == "ok" || t.contains("確定") || t.contains("確認") { return "ok" }
        if t == "close" || t == "x" || t.contains("關") || t.contains("逃") { return "close" }
        if t.contains("throw") || t.contains("丟") || t.contains("球") { return "throw" }
        if t.contains("prev") || t.contains("上") || t.contains("back") { return "prev" }
        if t.contains("center") || t.contains("home") || t.contains("歸位") { return "center" }
        return "next"
    }
}

// MARK: App 畫面上的測試按鈕

struct ReelMouseSection: View {
    @State private var status = "OPPO 上的「Vesper 滑鼠」要開著"
    @State private var busy = false
    @State private var check = ReelMouse.lastCheck

    var body: some View {
        Section("滑 Reels（舊 OPPO）") {
            HStack {
                Button("⬆︎ 下一支") { run("next", "下一支") }.buttonStyle(.bordered)
                Button("⬇︎ 上一支") { run("prev", "上一支") }.buttonStyle(.bordered)
                Button("歸位") { run("center", "游標歸位") }.buttonStyle(.bordered)
            }
            .disabled(busy)
            Text(status).font(.footnote).foregroundStyle(.secondary)
            if !check.isEmpty {
                Text("沒滑過去自動重滑（要開著直播）：" + check).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func run(_ cmd: String, _ label: String) {
        busy = true
        status = "送出中…"
        Task { @MainActor in
            do {
                if cmd == "next" || cmd == "prev" {
                    let retried = try await ReelMouse.shared.swipeWithRetry(cmd)
                    status = "好了：\(label)" + (retried ? "（沒滑過去，再滑了一次）" : "")
                } else {
                    try await ReelMouse.shared.send(cmd)
                    status = "好了：\(label)"
                }
                check = ReelMouse.lastCheck
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }
}
