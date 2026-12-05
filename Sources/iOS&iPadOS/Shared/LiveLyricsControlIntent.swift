// Compiled into BOTH the CodaIOS app target and the CodaLyricsWidget
// extension (see ios/project.yml). Apple requires a LiveActivityIntent to be a
// member of both: the widget needs the type to build `Button(intent:)`, and
// the system runs `perform()` in the app's process, where the app-target copy
// (built with CODA_APP_TARGET) forwards the command to the player.
import AppIntents
import Foundation
#if CODA_APP_TARGET
import CodaCore
#endif

/// A transport / like button tapped in the lyrics Live Activity
/// (Dynamic Island expanded view or lock-screen banner). iOS 17+.
@available(iOS 17.0, *)
struct LiveLyricsControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "控制 Coda 播放"
    /// Internal plumbing for the Live Activity buttons, not a Shortcuts action.
    static let isDiscoverable = false

    /// Raw value of `LiveLyricsCommand`: "playPause", "next", "previous" or "like".
    @Parameter(title: "命令")
    var command: String

    init() {}

    init(command: String) {
        self.command = command
    }

    func perform() async throws -> some IntentResult {
        #if CODA_APP_TARGET
        // App process: hand the command to the player on the main actor.
        await LiveLyricsActivityController.perform(rawCommand: command)
        #endif
        // Widget process copy: never executed for a LiveActivityIntent, which
        // the system routes to the app; it only has to exist for the button.
        return .result()
    }
}
