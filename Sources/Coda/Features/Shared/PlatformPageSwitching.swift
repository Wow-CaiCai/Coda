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
    @State private var showPopover = false

    @MainActor
    static func isAvailable(for page: PlatformPage) -> Bool {
        PlatformPages.shared.providers(for: page).contains(where: { $0 != page.provider })
    }

    var body: some View {
        let providers = pages.providers(for: page)
        if providers.contains(where: { $0 != page.provider }) {
            Button {
                showPopover.toggle()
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
            .buttonStyle(.plain)
            .tint(.primary)
            .disabled(pages.switchingTo != nil)
            .accessibilityLabel("切换平台")
            .accessibilityValue(page.provider.name)
            .accessibilityIdentifier("pagePlatformToolbarMenu")
            .popover(isPresented: $showPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                popoverContent(providers: providers)
                    .modifier(CompactPlatformPopoverPresentation())
            }
        }
    }

    private func popoverContent(providers: [MusicProvider]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(providers) { provider in
                let isCurrent = provider == page.provider
                let missing = pages.isMissing(page, on: provider)
                let isFollowed = page.kind == .artist && !missing && pages.isArtistFollowed(page, on: provider)
                Button {
                    showPopover = false
                    if !isCurrent {
                        open(provider)
                    }
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        Image(uiImage: PlatformMark.menuImage(for: provider, size: 18))
                            .renderingMode(.template)
                            .foregroundStyle(missing ? Color.primary.opacity(0.35) : Color.primary)
                            .frame(width: 20, alignment: .center)

                        Text(missing ? missingTitle(provider) : provider.name)
                            .font(.system(size: 15.5, weight: isCurrent ? .semibold : .regular))
                            .foregroundStyle(missing ? Color.primary.opacity(0.35) : Color.primary)
                            .lineLimit(1)

                        Spacer(minLength: 14)

                        HStack(spacing: 10) {
                            if isFollowed {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 7, weight: .semibold))
                                    .foregroundStyle(Color.primary.opacity(0.85))
                                    .frame(width: 10, alignment: .center)
                                    .accessibilityLabel("已收藏")
                            }

                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .opacity(isCurrent ? 1 : 0)
                                .frame(width: 12, alignment: .center)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(missing)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
        .padding(.vertical, 12)
        .frame(minWidth: 232)
        .fixedSize(horizontal: true, vertical: true)
        .task(id: page.id) {
            guard page.kind == .artist else { return }
            await pages.refreshArtistFollowStates(for: page)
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

private struct CompactPlatformPopoverPresentation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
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
