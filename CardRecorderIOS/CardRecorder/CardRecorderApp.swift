import SwiftUI

@main
struct CardRecorderApp: App {
    @StateObject private var viewModel = RecorderViewModel()
    @StateObject private var pipController = PiPCardOverlayController()

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel, pipController: pipController)
        }
    }
}
