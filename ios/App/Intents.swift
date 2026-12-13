// 給「捷徑」用的動作：輸入文字，回傳莉莉絲念的聲音檔
import AppIntents
import UniformTypeIdentifiers

struct SpeakIntent: AppIntent {
    static var title: LocalizedStringResource = "莉莉絲說話"
    static var description = IntentDescription("在手機上用莉莉絲的聲音念出文字，回傳聲音檔。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "文字")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("用莉莉絲的聲音念 \(\.$text)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let r = try await Lilith.shared.speak(text)
        return .result(value: IntentFile(fileURL: r.url, filename: "lilith.wav", type: .wav))
    }
}

struct LilithShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SpeakIntent(), phrases: ["用 \(.applicationName) 說話"],
                    shortTitle: "莉莉絲說話", systemImageName: "waveform")
    }
}
