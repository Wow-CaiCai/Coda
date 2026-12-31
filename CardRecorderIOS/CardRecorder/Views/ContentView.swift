import SwiftUI

struct ContentView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var pipController: PiPCardOverlayController

    var body: some View {
        TabView {
            RecorderDashboardView(viewModel: viewModel, pipController: pipController)
                .tabItem {
                    Label("记牌", systemImage: "rectangle.grid.3x2.fill")
                }

            RegionCalibrationView(viewModel: viewModel)
                .tabItem {
                    Label("校准", systemImage: "viewfinder")
                }

            TemplateManagerView(viewModel: viewModel)
                .tabItem {
                    Label("模板", systemImage: "square.on.square.dashed")
                }

            SettingsView(viewModel: viewModel)
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
        }
        .onAppear {
            pipController.update(state: viewModel.state)
        }
        .onChange(of: viewModel.state) { newState in
            pipController.update(state: newState)
        }
    }
}
