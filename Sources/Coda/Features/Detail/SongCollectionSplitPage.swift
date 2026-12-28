import SwiftUI

/// Measured geometry passed to a collection header when it occupies the fixed
/// left column of `SongCollectionSplitPage` on wide windows (Mac & iPad).
struct DetailSidebarLayout: Equatable {
    let width: CGFloat
    let availableHeight: CGFloat
}

private struct DetailSidebarLayoutKey: EnvironmentKey {
    static let defaultValue: DetailSidebarLayout? = nil
}

extension EnvironmentValues {
    var detailSidebarLayout: DetailSidebarLayout? {
        get { self[DetailSidebarLayoutKey.self] }
        set { self[DetailSidebarLayoutKey.self] = newValue }
    }
}

/// Shared two-column default layout for playlist, album, and library song pages.
///
/// - On wide windows (Mac & iPad, `!phoneLayout.isEnabled`): fixed left info
///   column (search bar at top, artwork/metadata/actions centered vertically)
///   beside an independently scrolling song list on the right whose column count
///   adapts automatically to the right pane's own width.
/// - On compact windows & iPhone (`phoneLayout.isEnabled`): preserves the
///   single vertical scroll layout with the hero above the tracks.
struct SongCollectionSplitPage<Sidebar: View, Content: View>: View {
    var phoneLayout = PhonePageLayout()
    private let callerFile: StaticString
    private let callerLine: UInt
    var alphabetIndex: AlphabetIndexData? = nil
    @ViewBuilder var sidebar: () -> Sidebar
    @ViewBuilder var content: () -> Content
    @StateObject private var alphabetTracker = AlphabetIndexScrollTracker()
    @ObservedObject private var playerChrome = PlayerChromeState.shared

    init(alphabetIndex: AlphabetIndexData? = nil,
         file: StaticString = #fileID, line: UInt = #line,
         @ViewBuilder sidebar: @escaping () -> Sidebar,
         @ViewBuilder content: @escaping () -> Content) {
        self.alphabetIndex = alphabetIndex
        self.callerFile = file
        self.callerLine = line
        self.sidebar = sidebar
        self.content = content
    }

    /// Sidebar width scales gently with the window while staying wide enough for
    /// the three-button action bar (min ~252pt inner) and leaving room on the
    /// right for single- or two-column song rows.
    static func sidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        guard totalWidth.isFinite, totalWidth > 0 else { return 340 }
        let proportional = (totalWidth * 0.32).rounded()
        let preferred = min(384, max(312, proportional))
        // Keep the right list usable even during narrow resize transition frames.
        return min(preferred, max(280, (totalWidth * 0.45).rounded()))
    }

    private var activeAlphabetIndex: AlphabetIndexData? {
        guard let alphabetIndex, alphabetIndex.isEnabled else { return nil }
        return alphabetIndex
    }

    private var scrollActivityHandler: (@MainActor () -> Void)? {
        guard activeAlphabetIndex != nil else { return nil }
        let tracker = alphabetTracker
        return {
            tracker.noteScrollActivity()
        }
    }

    var body: some View {
        Group {
            if phoneLayout.isEnabled {
                phoneBody
            } else {
                splitBody
            }
        }
        .onChange(of: activeAlphabetIndex?.letters) { letters in
            if letters == nil {
                alphabetTracker.hideImmediately()
            }
        }
    }

    private var phoneBody: some View {
        ScrollViewReader { proxy in
            ScenePreservingScrollView(
                onUserScrollActivity: scrollActivityHandler,
                file: callerFile,
                line: callerLine
            ) {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    sidebar()
                    content()
                    PlayerClearanceSpacer()
                }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .overlay(alignment: .bottomTrailing) {
                if let activeAlphabetIndex {
                    AlphabetIndexBar(
                        letters: activeAlphabetIndex.letters,
                        tracker: alphabetTracker
                    ) { letter in
                        scrollToLetter(letter, in: activeAlphabetIndex, proxy: proxy)
                    }
                    .padding(.trailing, 14)
                    .padding(.top, 140)
                    .padding(.bottom, phoneAlphabetBottomPadding)
                }
            }
        }
    }

    private var splitBody: some View {
        GeometryReader { geometry in
            let leftWidth = Self.sidebarWidth(for: geometry.size.width)
            let rightWidth = max(1, geometry.size.width - leftWidth)
            #if os(macOS)
            let bottomClearance = LandscapeChromeBar.clearance
            #else
            // iPad wide windows already reserve bottom bar clearance via
            // IPadPlayerContentInset.
            let bottomClearance: CGFloat = 0
            #endif
            let sidebarHeight = max(200, geometry.size.height - bottomClearance)

            HStack(alignment: .top, spacing: 0) {
                sidebar()
                    .environment(\.detailSidebarLayout,
                                 DetailSidebarLayout(width: leftWidth, availableHeight: sidebarHeight))
                    .frame(width: leftWidth, height: sidebarHeight, alignment: .top)
                    .padding(.bottom, bottomClearance)

                ScrollViewReader { proxy in
                    ScenePreservingScrollView(
                        onUserScrollActivity: scrollActivityHandler,
                        file: callerFile,
                        line: callerLine
                    ) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                            content()
                            PlayerClearanceSpacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    #if os(iOS)
                    .scrollDismissesKeyboard(.interactively)
                    #endif
                    .overlay(alignment: .bottomTrailing) {
                        if let activeAlphabetIndex {
                            AlphabetIndexBar(
                                letters: activeAlphabetIndex.letters,
                                tracker: alphabetTracker
                            ) { letter in
                                scrollToLetter(letter, in: activeAlphabetIndex, proxy: proxy)
                            }
                            .padding(.trailing, splitAlphabetTrailingPadding)
                            .padding(.top, 72)
                            .padding(.bottom, max(20, bottomClearance + 20))
                        }
                    }
                }
                .environment(\.musicLibraryContentWidth, rightWidth)
                .frame(width: rightWidth, height: geometry.size.height, alignment: .top)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }

    private var phoneAlphabetBottomPadding: CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            return 20
        } else if #available(iOS 26.0, *) {
            return 18
        } else {
            return playerChrome.hasCurrentTrack
                ? Theme.Layout.FloatingChrome.fullChromeClearance
                : Theme.Layout.FloatingChrome.tabBarClearance
        }
        #else
        return LandscapeChromeBar.clearance + 20
        #endif
    }

    private var splitAlphabetTrailingPadding: CGFloat {
        #if os(macOS)
        return 18
        #else
        return 16
        #endif
    }

    private func scrollToLetter(_ letter: String, in index: AlphabetIndexData, proxy: ScrollViewProxy) {
        let anchor: UnitPoint = phoneLayout.isEnabled ? UnitPoint(x: 0.5, y: 0.12) : .top
        if index.usesSectionHeaders {
            proxy.scrollTo(AlphabetScrollAnchor.section(letter), anchor: anchor)
        } else if let rowID = index.firstRowTargets[letter] {
            proxy.scrollTo(rowID, anchor: anchor)
        }
    }
}

/// Shared navigation chrome, full-bleed top-edge glass behavior, Cover Flow
/// registration, artwork backdrop, and phone search overlay for song-collection pages.
struct SongCollectionPageChrome: ViewModifier {
    let title: String
    let artworkURL: String?
    let usesPhoneHeader: Bool
    var delaysTopScrollBlur: Bool? = nil
    var ignoresTopSafeArea: Bool? = nil
    let isLoading: Bool
    let coverFlowTracks: [Track]
    var isCoverFlowLoading: Bool? = nil
    var playSource: PlaySource = .none
    var playContext: PlayContext? = nil
    var navigationTitleEnabled: Bool = true
    var inlineNavigationTitle: Bool = true
    var searchOverlayEnabled: Bool? = nil
    @Binding var showSearch: Bool
    @Binding var filter: String
    var searchPrompt: String = String(localized: "搜索歌曲")

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .environment(\.hidesTopScrollEdgeGlass, usesPhoneHeader)
            .environment(\.delaysTopScrollBlurUntilHeroExits, delaysTopScrollBlur ?? usesPhoneHeader)
            .ignoresSafeArea(edges: (ignoresTopSafeArea ?? usesPhoneHeader) ? .top : [])
            #endif
            .loadingCrossfade(isLoading)
            .phoneCoverFlow(
                title: title,
                tracks: coverFlowTracks,
                isLoading: isCoverFlowLoading ?? isLoading,
                cover: nil,
                source: playSource,
                context: playContext
            )
            // Applied to the content (not inside `.background`) so the artwork's
            // light/dark verdict also drives the foreground color scheme.
            .musicLibraryArtworkBackground(artworkURL)
            .musicLibraryNavigationTitle(title, enabled: navigationTitleEnabled)
            #if os(iOS)
            .navigationBarTitleDisplayMode(inlineNavigationTitle ? .inline : .large)
            .scrollDismissesKeyboard(.interactively)
            .modifier(DetailSearchOverlayModifier(
                enabled: searchOverlayEnabled ?? usesPhoneHeader,
                isPresented: $showSearch,
                text: $filter,
                prompt: searchPrompt
            ))
            #endif
    }
}
