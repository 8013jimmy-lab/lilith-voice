// 螢幕廣播擴充（Broadcast Upload Extension）：從控制中心開始廣播後，
// 每 2 秒抽一張畫面（長邊 640、JPEG），加上最近 15 秒的影片聲音，放進 App Group 給 Vesper App 用。
// 不上傳任何東西；他問 Vesper 時，App 才把最近幾張送去給她看。
// 擴充的記憶體上限約 50MB：同步處理、一次只留一張，忙的時候直接跳過。
import AVFoundation
import CoreImage
import ImageIO
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private var lastFrame = Date.distantPast
    private var slot = 0

    // 聲音：轉成 16kHz 單聲道 Int16，存在環狀緩衝
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private var inKey = ""
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var ring = [Int16](repeating: 0, count: ScreenShared.audioSeconds * 16000)
    private var ringPos = 0
    private var ringFilled = 0
    private var lastAudioWrite = Date.distantPast

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ScreenShared.setLive(true)
    }

    override func broadcastFinished() {
        ScreenShared.setLive(false)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video: autoreleasepool { handleVideo(sampleBuffer) }
        case .audioApp: autoreleasepool { handleAudio(sampleBuffer) }
        default: break   // 麥克風不收
        }
    }

    // MARK: 畫面

    private func handleVideo(_ sb: CMSampleBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastFrame) >= ScreenShared.frameInterval,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lastFrame = now
        var img = CIImage(cvPixelBuffer: pb)
        // 手機橫拿時 ReplayKit 會附上方向
        if let n = CMGetAttachment(sb, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let o = CGImagePropertyOrientation(rawValue: n.uint32Value), o != .up {
            img = img.oriented(o)
        }
        let e = img.extent
        let scale = min(1, ScreenShared.maxSide / max(e.width, e.height))
        if scale < 1 { img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
        let q = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.6]
        guard let jpeg = ci.jpegRepresentation(of: img, colorSpace: sRGB, options: q) else { return }
        ScreenShared.saveFrame(jpeg, slot: slot)
        slot += 1
    }

    // MARK: 聲音

    private func handleAudio(_ sb: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        var asbd = asbdPtr.pointee
        let key = "\(asbd.mSampleRate)-\(asbd.mChannelsPerFrame)-\(asbd.mFormatFlags)-\(asbd.mBitsPerChannel)"
        if key != inKey {
            inKey = key
            inFormat = AVAudioFormat(streamDescription: &asbd)
            converter = inFormat.flatMap { AVAudioConverter(from: $0, to: outFormat) }
        }
        guard let inFmt = inFormat, let conv = converter else { return }
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(n)) else { return }
        inBuf.frameLength = AVAudioFrameCount(n)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: inBuf.mutableAudioBufferList) == noErr else { return }
        let cap = AVAudioFrameCount(Double(n) * 16000 / inFmt.sampleRate + 64)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        guard err == nil, let ch = outBuf.int16ChannelData else { return }
        let m = Int(outBuf.frameLength)
        for i in 0..<m {
            ring[ringPos] = ch[0][i]
            ringPos = (ringPos + 1) % ring.count
        }
        ringFilled = min(ring.count, ringFilled + m)

        let now = Date()
        if now.timeIntervalSince(lastAudioWrite) >= 2 {
            lastAudioWrite = now
            // 環狀 → 由舊到新
            let start = ringFilled < ring.count ? 0 : ringPos
            var ordered = [Int16]()
            ordered.reserveCapacity(ringFilled)
            for k in 0..<ringFilled { ordered.append(ring[(start + k) % ring.count]) }
            ScreenShared.saveAudio(ordered.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }
}
