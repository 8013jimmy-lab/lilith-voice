// 給「捷徑」用的動作：輸入文字，回傳Isla 念的聲音檔
import AppIntents
import UIKit
import UniformTypeIdentifiers

struct SpeakIntent: AppIntent {
    static let title: LocalizedStringResource = "Isla 說話"
    static let description = IntentDescription("在手機上用 Isla 的聲音念出文字，回傳聲音檔。")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 Isla 的聲音念 \(\.$text)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw VoiceError.badOutput("捷徑給的文字是空的（「文字」欄選錯變數了嗎？）") }
        // 捷徑通常在背景呼叫：這時不能用 GPU
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let r = try await Isla.shared.speak(clean, background: !active)
        return .result(value: IntentFile(fileURL: r.url, filename: "isla.wav", type: .wav))
    }
}

struct IslaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SpeakIntent(), phrases: ["用 \(.applicationName) 說話"],
                    shortTitle: "Isla 說話", systemImageName: "waveform")
    }
}
