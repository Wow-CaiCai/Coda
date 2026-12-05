import SwiftUI
import WidgetKit

/// Entry point of the CodaLyricsWidget extension. It ships no home-screen
/// widgets, only the lyrics Live Activity (Dynamic Island + lock screen).
@main
struct CodaLyricsWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodaLyricsLiveActivity()
    }
}
