import SwiftUI

private struct ReplaceDestinationKey: EnvironmentKey {
    static let defaultValue: (Destination) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Shows another destination in place of the current page, without a new history entry.
    var replaceDestination: (Destination) -> Void {
        get { self[ReplaceDestinationKey.self] }
        set { self[ReplaceDestinationKey.self] = newValue }
    }
}

/// A pushed page that can become the same page of another platform.
struct ReplaceableDestination<Content: View>: View {
    let destination: Destination
    @ViewBuilder let content: (Destination) -> Content
    @State private var replacement: Destination?

    var body: some View {
        let shown = replacement ?? destination
        content(shown)
            .id(shown)
            .environment(\.replaceDestination) { replacement = $0 }
    }
}

/// Moves an album or artist page to another platform; no account is needed to find it there.
struct PlatformPageMenu: View {
    let page: PlatformPage
    let replace: (Destination) -> Void
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var pages = PlatformPages.shared

    var body: some View {
        let providers = pages.providers(for: page)
        if providers.contains(where: { $0 != page.provider }) {
            Menu {
                ForEach(providers) { provider in
                    let missing = pages.isMissing(page, on: provider)
                    Button { open(provider) } label: {
                        #if os(iOS)
                        PlatformMenuLabel(
                            provider: provider,
                            title: missing ? missingTitle(provider) : (provider == page.provider ? "\(provider.name)（当前）" : provider.name)
                        )
                        #else
                        if provider == page.provider {
                            Label(provider.name, systemImage: "checkmark")
                        } else {
                            Text(missing ? missingTitle(provider) : provider.name)
                        }
                        #endif
                    }
                    .disabled(missing)
                }
            } label: {
                Label(pages.switchingTo == nil ? "切换平台" : "切换平台（切换中…）", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(pages.switchingTo != nil)
            .accessibilityIdentifier("pagePlatformMenu")
        }
    }

    private func missingTitle(_ provider: MusicProvider) -> String {
        page.kind == .album ? String(localized: "\(provider.name)（暂无此专辑）") : String(localized: "\(provider.name)（暂无此歌手）")
    }

    private func open(_ provider: MusicProvider) {
        Task {
            guard let id = await pages.switchPage(page, to: provider) else { return }
            replace(page.kind == .album ? .album(id) : .artist(id))
        }
    }
}

#if os(iOS)
/// Standalone navigation-bar platform switcher displaying the active platform's mark.
/// Hidden automatically when only a single platform is available for the page.
struct PlatformSwitchToolbarMenu: View {
    let page: PlatformPage
    let replace: (Destination) -> Void
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var pages = PlatformPages.shared

    @MainActor
    static func isAvailable(for page: PlatformPage) -> Bool {
        PlatformPages.shared.providers(for: page).contains(where: { $0 != page.provider })
    }

    var body: some View {
        let providers = pages.providers(for: page)
        if providers.contains(where: { $0 != page.provider }) {
            Menu {
                ForEach(providers) { provider in
                    let missing = pages.isMissing(page, on: provider)
                    Button { open(provider) } label: {
                        PlatformMenuLabel(
                            provider: provider,
                            title: missing ? missingTitle(provider) : (provider == page.provider ? "\(provider.name)（当前）" : provider.name)
                        )
                    }
                    .disabled(missing)
                }
            } label: {
                Group {
                    if pages.switchingTo != nil {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(uiImage: PlatformMark.menuImage(for: page.provider, size: 19))
                            .renderingMode(.template)
                    }
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
            }
            .tint(.primary)
            .disabled(pages.switchingTo != nil)
            .accessibilityLabel("切换平台")
            .accessibilityValue(page.provider.name)
            .accessibilityIdentifier("pagePlatformToolbarMenu")
        }
    }

    private func missingTitle(_ provider: MusicProvider) -> String {
        page.kind == .album ? String(localized: "\(provider.name)（暂无此专辑）") : String(localized: "\(provider.name)（暂无此歌手）")
    }

    private func open(_ provider: MusicProvider) {
        Task {
            guard let id = await pages.switchPage(page, to: provider) else { return }
            replace(page.kind == .album ? .album(id) : .artist(id))
        }
    }
}
#endif

extension View {
    /// Finds the page on the other platforms once it has stayed open for a moment.
    func preparesPlatforms(of page: PlatformPage) -> some View {
        task(id: page.id) {
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            await PlatformPages.shared.prepare(page)
        }
    }
}
