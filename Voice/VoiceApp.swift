import AppIntents
import SwiftUI

@main
struct VoiceApp: App {
    @StateObject private var voice = VoiceController.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(voice)
                .environment(\.layoutDirection, .rightToLeft)
                .preferredColorScheme(.dark)
        }
    }
}

/// Talk, for Back Tap, Siri and Shortcuts. A running session listens at once without leaving
/// the app in front. Otherwise the app has to open, because iOS lets an app start recording
/// only while it is in front.
struct TalkIntent: AppIntent {
    static let title: LocalizedStringResource = "تكلم مع آمر"
    static let description = IntentDescription("ابدأ الكلام، أو خلص الجملة، أو وقف الشغل وابدأ أمر جديد.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @MainActor
    func perform() async throws -> some IntentResult {
        let voice = VoiceController.shared
        if !voice.isRunning {
            try await continueInForeground(alwaysConfirm: false)
            await voice.start()
        }
        voice.talk()
        return .result()
    }
}

struct VoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkIntent(), phrases: ["Talk to \(.applicationName)"], shortTitle: "تكلم", systemImageName: "waveform")
    }
}
