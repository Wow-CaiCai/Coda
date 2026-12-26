// Adapted from MeloX's PlaylistDetailContent.swift at
// 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI

enum FullBleedScrollBlurStyle: Equatable {
    /// Default for playlists and library pages: static 1:1 covers dissolve
    /// directly into page tint without mirror blur; scroll blur starts at ~40%.
    case standard
    /// Artist page: both static and motion covers fill the full hero height,
    /// dissolve via the same alpha mask, and keep the resting bottom soft blur.
    /// Whole-hero blur starts at ~20% scroll with an ease-in curve.
    case artist
    /// Album page: static 1:1 covers dissolve directly into page tint without
    /// mirror blur and start whole-hero ease-in blur at ~20% scroll; motion
    /// covers dissolve directly into page tint via a combined alpha mask with
    /// resting bottom soft blur, and start whole-hero ease-in blur at ~28%.
    case album
}

/// Shared collection header: search above the hero on both iPhone and iPad,
/// or a fixed centered sidebar column inside `SongCollectionSplitPage`.
struct PlaylistHeader<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    @Environment(\.detailSidebarLayout) private var sidebarLayout
    #if os(iOS)
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    #endif
    private var usesWideDetailHeader: Bool {
        #if os(iOS)
        !phoneLayout.isEnabled || phoneLandscapeChrome
        #else
        !phoneLayout.isEnabled
        #endif
    }
    let artworkURL: String?
    let title: String
    let subtitle: String
    var subtitleDestination: Destination? = nil
    let avatarURL: String?
    let metadataText: String
    @Binding var filter: String
    @Binding var searchFocused: Bool
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    var fullBleedArtwork = false
    var motionCoverURL: URL? = nil
    var showsInlineSearch = true
    var scrollBlurStyle: FullBleedScrollBlurStyle = .standard
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if let sidebarLayout {
            SplitDetailSidebarHeader(
                layout: sidebarLayout,
                artworkURL: artworkURL,
                title: title,
                subtitle: subtitle,
                avatarURL: avatarURL,
                metadataText: metadataText,
                searchText: $filter,
                searchFocused: $searchFocused,
                searchPlaceholder: searchPlaceholder,
                isLoading: isLoading,
                actions: actions
            )
        } else {
            Group {
                if usesWideDetailHeader {
                    IPadDetailHeader(artworkURL: artworkURL, title: title,
                                         subtitle: subtitle, subtitleDestination: subtitleDestination, avatarURL: avatarURL,
                                         metadataText: metadataText, searchText: $filter,
                                         searchFocused: $searchFocused, searchPlaceholder: searchPlaceholder,
                                         isLoading: isLoading, actions: actions)
                } else {
                    VStack(spacing: 0) {
                        if showsInlineSearch {
                        // Search is static page chrome. Keep its actual geometry rather
                        // than presenting it as the first, cover-like skeleton block.
                        PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                              placeholder: searchPlaceholder)
                            .disabled(isLoading)
                            .padding(.horizontal, phoneLayout.contentInset)
                            .padding(.top, Theme.Spacing.small)
                        }

                        PlaylistDetailHero(artworkURL: artworkURL, title: title,
                                               subtitle: subtitle, subtitleDestination: subtitleDestination, avatarURL: avatarURL,
                                               metadataText: metadataText, isLoading: isLoading,
                                               fullBleedArtwork: fullBleedArtwork,
                                               motionCoverURL: motionCoverURL,
                                               bottomPadding: 0,
                                               scrollBlurStyle: scrollBlurStyle,
                                               actions: actions)
                    }
                }
            }
            // The page's stack spacing and the song panel's own inset already separate
            // the header from its rows; pull the rows closer to the actions.
            .padding(.bottom, -Theme.Spacing.small)
        }
    }
}

/// Fixed left info column for wide song-collection pages: search pinned at top
/// (when the page filters its songs), cover artwork, title/metadata, and
/// primary actions centered vertically below.
private struct SplitDetailSidebarHeader<Actions: View>: View {
    let layout: DetailSidebarLayout
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var searchText: Binding<String>? = nil
    var searchFocused: Binding<Bool>? = nil
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    @ViewBuilder var actions: () -> Actions

    @ScaledMetric(relativeTo: .title2) private var titleLineHeight: CGFloat = 26
    @ScaledMetric(relativeTo: .subheadline) private var subtitleLineHeight: CGFloat = 20
    @ScaledMetric(relativeTo: .subheadline) private var metadataLineHeight: CGFloat = 18

    private var leadingInset: CGFloat { Theme.Layout.contentInset }
    private var trailingInset: CGFloat { Theme.Spacing.component }
    private var innerWidth: CGFloat { max(220, layout.width - leadingInset - trailingInset) }
    private var isShortViewport: Bool { layout.availableHeight < 480 }

    private var coverSize: CGFloat {
        let searchChrome = searchText == nil
            ? Theme.Spacing.control * 2
            : Theme.Layout.controlHeight + Theme.Spacing.small + Theme.Spacing.control * 2
        let textAndActionsAllowance: CGFloat = isShortViewport ? 196 : 228
        let heightLimited = max(112, layout.availableHeight - searchChrome - textAndActionsAllowance)
        let widthLimited = min(280, (innerWidth * 0.86).rounded())
        return max(112, min(widthLimited, heightLimited))
    }

    var body: some View {
        let cover = coverSize
        VStack(spacing: 0) {
            if let searchText {
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: Theme.Layout.controlHeight / 2)
                            .frame(height: Theme.Layout.controlHeight)
                    } else {
                        PlaylistSearchBar(text: searchText, isFocused: searchFocused ?? .constant(false),
                                          placeholder: searchPlaceholder)
                    }
                }
                #if os(macOS)
                .padding(.top, Theme.Spacing.small)
                #else
                .pageHeaderTopPadding(Theme.Spacing.small)
                #endif
            }

            Spacer(minLength: Theme.Spacing.control)

            VStack(spacing: 0) {
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: circularArtwork ? cover / 2 : 16)
                    } else if circularArtwork {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(1024), animated: false)
                    } else {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(1024), animated: false) {
                            Theme.LikedMusic.cover
                        }
                    }
                }
                .frame(width: cover, height: cover)
                .clipShape(RoundedRectangle(cornerRadius: circularArtwork ? cover / 2 : 16, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 18, y: 10)
                .accessibilityHidden(true)

                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: min(innerWidth * 0.72, 200), height: titleLineHeight)
                    } else {
                        Text(title)
                            .font(Theme.Typography.detailTitle)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .accessibilityAddTraits(.isHeader)
                            .appMainTitle()
                    }
                }
                .padding(.top, isShortViewport ? Theme.Spacing.control : Theme.Spacing.component)

                HStack(spacing: Theme.Spacing.small) {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 112, height: subtitleLineHeight)
                    } else {
                        if let avatarURL {
                            CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 22, height: 22)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                        }
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .padding(.top, Theme.Spacing.small)

                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 168, height: metadataLineHeight)
                    } else {
                        Text(metadataText)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, Theme.Spacing.tight)

                actions()
                    .padding(.top, isShortViewport ? Theme.Spacing.component : Theme.Spacing.page)
            }
            .frame(maxWidth: .infinity)

            Spacer(minLength: Theme.Spacing.control)
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("musicLibraryHeader")
    }
}

/// The same search surface above phone heroes and iPad detail headers.
struct PlaylistSearchBar: View {
    @ScaledMetric(relativeTo: .body) private var controlHeight = Theme.Layout.controlHeight
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String = String(localized: "在歌单中搜索")

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
            PlaylistInlineSearchField(text: $text, isFocused: $isFocused,
                                      placeholder: placeholder)
            #if os(macOS)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
            #endif
        }
        .padding(.horizontal, Theme.Spacing.component)
        // A UIKit text field can accept extra vertical space from the
        // scroll header. Give the capsule a concrete control height.
        .frame(height: controlHeight)
        .compatGlass(interactive: true, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playlistSearchBar")
    }
}

#if os(iOS)
private struct FullBleedPullDownReader<Content: View>: View {
    @ObservedObject var tracker: ScrollTopPullDown
    @ViewBuilder var content: (CGFloat) -> Content

    var body: some View {
        content(tracker.offset)
    }
}
#endif

/// Collection header with the author avatar and actions.
struct PlaylistDetailHero<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    #if os(iOS)
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    #endif
    private var usesWideDetailHeader: Bool {
        #if os(iOS)
        !phoneLayout.isEnabled || phoneLandscapeChrome
        #else
        !phoneLayout.isEnabled
        #endif
    }
    let artworkURL: String?
    let title: String
    let subtitle: String
    var subtitleDestination: Destination? = nil
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var isLoading = false
    var fullBleedArtwork = false
    var motionCoverURL: URL? = nil
    var titleLogoURL: URL? = nil
    var titleFont: Font = Theme.Typography.detailTitle
    var titleSkeletonHeight: CGFloat? = nil
    var bottomPadding: CGFloat = Theme.Spacing.small
    var showsSubtitle = true
    var showsMetadata = true
    var isOccluded = false
    var scrollBlurStyle: FullBleedScrollBlurStyle = .standard
    @ViewBuilder var actions: () -> Actions

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.detailPaletteReady) private var paletteReady
    @Environment(\.detailPageTint) private var detailPageTint
    #if os(iOS)
    @Environment(\.scrollTopPullDown) private var scrollTopPullDown
    #endif
    @State private var availableWidth: CGFloat = 320
    #if os(iOS)
    @State private var motionVideoReady = false
    @State private var heroOnScreen = true
    @State private var nowPlayingPresented = PlayerService.shared.showNowPlaying
    #endif
    @ScaledMetric(relativeTo: .title2) private var titleLineHeight: CGFloat = 26
    @ScaledMetric(relativeTo: .title3) private var subtitleLineHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var metadataLineHeight: CGFloat = 18
    @Environment(\.detailSidebarLayout) private var sidebarLayout

    /// Matches `DetailArtworkBackground`'s exact page tint so the hero bottom
    /// blends seamlessly without offscreen `.mask` + `.compositingGroup()` passes.
    private var resolvedHeroTint: Color {
        detailPageTint ?? Theme.LikedMusic.background(colorScheme)
    }

    var body: some View {
        if let sidebarLayout {
            SplitDetailSidebarHeader(layout: sidebarLayout, artworkURL: artworkURL, title: title,
                                     subtitle: subtitle, avatarURL: showsAvatar ? avatarURL : nil,
                                     metadataText: metadataText, circularArtwork: circularArtwork,
                                     isLoading: isLoading, actions: actions)
        } else if usesWideDetailHeader {
            IPadDetailHeader(artworkURL: artworkURL, title: title,
                                 subtitle: subtitle, subtitleDestination: subtitleDestination, avatarURL: avatarURL,
                                 metadataText: metadataText, circularArtwork: circularArtwork,
                                 showsAvatar: showsAvatar, showsSubtitle: showsSubtitle, isLoading: isLoading, actions: actions)
        } else if fullBleedArtwork {
            fullBleedPhoneHero
        } else {
            phoneHero
        }
    }

    private var fullBleedPhoneHero: some View {
        let showsMotion: Bool = {
            #if os(iOS)
            return motionCoverURL != nil && motionVideoReady
            #else
            return false
            #endif
        }()
        let heroHeight = max(availableWidth * 1.26, 480)
        return ZStack(alignment: .bottom) {
            #if os(iOS)
            if let scrollTopPullDown {
                FullBleedPullDownReader(tracker: scrollTopPullDown) { scrollPullDown in
                    fullBleedBackdropGeometry(
                        heroHeight: heroHeight,
                        showsMotion: showsMotion,
                        scrollPullDown: scrollPullDown
                    )
                }
            } else {
                fullBleedBackdropGeometry(
                    heroHeight: heroHeight,
                    showsMotion: showsMotion,
                    scrollPullDown: 0
                )
            }
            #else
            fullBleedBackdropGeometry(
                heroHeight: heroHeight,
                showsMotion: showsMotion,
                scrollPullDown: 0
            )
            #endif

            VStack(spacing: 0) {
                heroTitleBlock
                if showsSubtitle && (isLoading || showsAvatar || !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    heroSubtitleBlock
                }
                if showsMetadata {
                    heroMetadataBlock
                }
                actions()
                    .padding(.top, Theme.Spacing.component)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, bottomPadding)
        }
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .preference(key: TopScrollBlurHeroHeightKey.self, value: heroHeight)
        .onAppear { heroOnScreen = true }
        .onDisappear { heroOnScreen = false }
        .onChange(of: motionCoverURL) { _ in
            motionVideoReady = false
        }
        .onReceive(PlayerService.shared.$showNowPlaying) { presented in
            if nowPlayingPresented != presented { nowPlayingPresented = presented }
        }
        #endif
    }

    private func fullBleedBackdropGeometry(
        heroHeight: CGFloat,
        showsMotion: Bool,
        scrollPullDown: CGFloat
    ) -> some View {
        GeometryReader { geo in
            let coverWidth = max(geo.size.width, 1)
            let coverHeight = max(geo.size.height, 1)
            let minY = geo.frame(in: .global).minY
            // Pin the top edge during pull-down overscroll and active UIRefreshControl
            // refresh (when GeometryReader's minY alone drops by the refresh inset).
            let pullDown = max(max(0, minY), scrollPullDown)
            let displayHeight = coverHeight + pullDown
            let scrollUp = pullDown > 0 ? 0 : max(0, -minY)
            let blurProgress = scrollBlurProgress(
                scrollUp: scrollUp,
                coverHeight: coverHeight,
                showsMotion: showsMotion
            )
            Group {
                if isLoading {
                    SkeletonView(cornerRadius: 0)
                        .frame(width: coverWidth, height: displayHeight)
                        .mask {
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: 0.70),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                } else {
                    let isVisibleOnScreen: Bool = {
                        #if os(iOS)
                        return heroOnScreen && !nowPlayingPresented && geo.frame(in: .global).maxY > 0
                        #else
                        return false
                        #endif
                    }()
                    let isMotionPlaying = isVisibleOnScreen && !isOccluded
                    fullBleedCover(
                        width: coverWidth,
                        height: displayHeight,
                        pullDown: pullDown,
                        playingMotion: isMotionPlaying,
                        blurActive: isVisibleOnScreen,
                        blurProgress: blurProgress
                    )
                }
            }
            .frame(width: coverWidth, height: displayHeight, alignment: .top)
            .clipped()
            .offset(y: -pullDown)
            // Hidden until the palette is sampled, then fades in with the page color.
            .opacity(paletteReady == false ? 0 : 1)
            .onAppear {
                if geo.size.width > 0 { availableWidth = geo.size.width }
            }
            .onChange(of: geo.size.width) { newWidth in
                if newWidth > 0 { availableWidth = newWidth }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: heroHeight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func fullBleedCover(
        width: CGFloat,
        height: CGFloat,
        pullDown: CGFloat = 0,
        playingMotion: Bool = false,
        blurActive: Bool = true,
        blurProgress: CGFloat = 0
    ) -> some View {
        let imageURL = artworkURL?.resizedImageURL(1536)
        let pageTint = resolvedHeroTint
        let showsMotion: Bool = {
            #if os(iOS)
            return motionCoverURL != nil && motionVideoReady
            #else
            return false
            #endif
        }()
        let fillsHeroHeight = scrollBlurStyle == .artist
        let staticHeight = fillsHeroHeight ? height : (width + pullDown)
        let staticMaskStops = fillsHeroHeight
            ? FullBleedHeroMaskStops.artistMotionDissolve
            : FullBleedHeroMaskStops.cleanTintDissolve

        return ZStack(alignment: .top) {
            // Layer 2A: Static cover dissolving into the page background.
            // Artist pages scale it to fill the full hero height with the same
            // mask and bottom progressive blur curtain as motion covers.
            ZStack(alignment: .top) {
                CachedAsyncImage(url: imageURL, animated: false) { Color.clear }
                    .frame(width: width, height: staticHeight)
                    .clipped()
                    .mask(alignment: .top) {
                        LinearGradient(
                            stops: staticMaskStops,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(width: width, height: staticHeight)
                    }

                #if os(iOS)
                if fillsHeroHeight && !showsMotion {
                    HeroProgressiveBlurView(
                        maxBlurRadius: 5,
                        rampStart: 0.0,
                        rampEnd: 0.90,
                        isActive: blurActive
                    )
                    .frame(width: width, height: height * 0.40)
                    .offset(y: height * 0.60)
                    .frame(width: width, height: height, alignment: .top)
                    .clipped()
                    .allowsHitTesting(false)
                }
                #endif
            }
            .frame(width: width, height: staticHeight, alignment: .top)
            .opacity(showsMotion ? 0 : 1)
            .animation(.easeInOut(duration: 0.35), value: showsMotion)

            // Layer 2B: Motion video fills the full hero height (`resizeAspectFill`) and
            // dissolves directly into `DetailArtworkBackground` via pure alpha stops (no
            // `pageTint` gradient overlay, which would snap instead of animating in sync
            // with `DetailArtworkBackground` and leave a hard seam during transitions).
            #if os(iOS)
            if let motionCoverURL {
                let bottomCurtainHeight = height * 0.40
                let bottomCurtainOffset = height * 0.60
                ZStack(alignment: .top) {
                    LoopingVideo(url: motionCoverURL, playing: playingMotion, onReady: {
                        motionVideoReady = true
                    })
                    .id(motionCoverURL)
                    .frame(width: width, height: height)
                    .clipped()
                    .mask {
                        LinearGradient(
                            stops: scrollBlurStyle == .album
                                ? FullBleedHeroMaskStops.albumMotionDissolve
                                : FullBleedHeroMaskStops.artistMotionDissolve,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }

                    if motionVideoReady && (scrollBlurStyle == .artist || scrollBlurStyle == .album) {
                        HeroProgressiveBlurView(
                            maxBlurRadius: 5,
                            rampStart: 0.0,
                            rampEnd: 0.90,
                            isActive: blurActive
                        )
                        .frame(width: width, height: bottomCurtainHeight)
                        .offset(y: bottomCurtainOffset)
                        .frame(width: width, height: height, alignment: .top)
                        .clipped()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .frame(width: width, height: height, alignment: .top)
                .opacity(motionVideoReady ? 1 : 0)
                .animation(.easeInOut(duration: 0.35), value: motionVideoReady)
            }

            // Layer 2C: Whole-hero blur that activates once scrolling nearly passes
            // half the cover, gradually increasing blur intensity across the entire frame.
            let maxScrollBlurRadius: CGFloat = 25
            let scrollBlurRadius = blurProgress * maxScrollBlurRadius
            HeroUniformBlurView(
                blurRadius: scrollBlurRadius,
                maxBlurRadius: maxScrollBlurRadius,
                isActive: blurActive && scrollBlurRadius > 0.05
            )
            .frame(width: width, height: height)
            .clipped()
            .allowsHitTesting(false)
            #endif

            // Subtle whole-hero tint lift on scroll. Kept mounted (opacity 0 at rest)
            // so `pageTint` animates in lockstep with `DetailArtworkBackground`, and
            // masked to clear before the hero bottom edge so it never forms a seam.
            pageTint
                .opacity(blurProgress > 0 ? blurProgress * (colorScheme == .dark ? 0.24 : 0.18) : 0)
                .frame(width: width, height: height)
                .mask {
                    LinearGradient(
                        stops: FullBleedHeroMaskStops.scrollTintMask,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .allowsHitTesting(false)
        }
        .frame(width: width, height: height, alignment: .top)
    }

    private func scrollBlurProgress(
        scrollUp: CGFloat,
        coverHeight: CGFloat,
        showsMotion: Bool
    ) -> CGFloat {
        switch scrollBlurStyle {
        case .standard:
            let blurStart = coverHeight * 0.40
            let blurRange = max(coverHeight * 0.46, 1)
            return min(1, max(0, (scrollUp - blurStart) / blurRange))
        case .artist:
            let blurStart = coverHeight * 0.20
            let blurRange = max(coverHeight * 0.56, 1)
            let linear = min(1, max(0, (scrollUp - blurStart) / blurRange))
            return pow(linear, 1.6)
        case .album:
            if showsMotion {
                let blurStart = coverHeight * 0.28
                let blurRange = max(coverHeight * 0.50, 1)
                let linear = min(1, max(0, (scrollUp - blurStart) / blurRange))
                return pow(linear, 1.6)
            } else {
                let blurStart = coverHeight * 0.20
                let blurRange = max(coverHeight * 0.56, 1)
                let linear = min(1, max(0, (scrollUp - blurStart) / blurRange))
                return pow(linear, 1.6)
            }
        }
    }

    private var heroTitleBlock: some View {
        Group {
            if isLoading {
                SkeletonView(cornerRadius: 6)
                    .frame(width: min(availableWidth - 48, 220), height: titleSkeletonHeight ?? titleLineHeight)
            } else if fullBleedArtwork, let titleLogoURL {
                ArtistTitleLogoView(url: titleLogoURL,
                                    fallbackTitle: title,
                                    fallbackTitleFont: titleFont,
                                    maxWidth: min(max(availableWidth * 0.78, 220), 320))
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(title)
                    .font(titleFont)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .padding(.top, Theme.Spacing.page)
        .padding(.horizontal, phoneLayout.contentInset)
    }

    @ViewBuilder
    private var heroSubtitleBlock: some View {
        let row = HStack(spacing: Theme.Spacing.small) {
            if showsAvatar {
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 12)
                    } else {
                        CachedAsyncImage(url: avatarURL?.resizedImageURL(80), animated: false) {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: 24, height: 24)
                .clipShape(Circle())
                .accessibilityHidden(true)
            }
            if isLoading {
                SkeletonView(cornerRadius: 4).frame(width: 112, height: subtitleLineHeight)
            } else {
                Text(subtitle)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .detailVibrantSecondary()
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())

        Group {
            if !isLoading, let subtitleDestination {
                NavigationLink(value: subtitleDestination) { row }
                    .buttonStyle(.plain)
            } else {
                row
            }
        }
        .padding(.top, Theme.Spacing.small)
        .padding(.horizontal, phoneLayout.contentInset)
    }

    private var heroMetadataBlock: some View {
        Group {
            if isLoading {
                SkeletonView(cornerRadius: 4).frame(width: 180, height: metadataLineHeight)
            } else {
                Text(metadataText)
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.secondary)
                    .detailVibrantSecondary()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.top, Theme.Spacing.small)
        .padding(.horizontal, phoneLayout.contentInset)
    }

    private var phoneHero: some View {
        VStack(spacing: 0) {
            artwork
                .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
                .accessibilityHidden(true)

            heroTitleBlock
            if showsSubtitle {
                heroSubtitleBlock
            }
            if showsMetadata {
                heroMetadataBlock
            }

            actions()
                .padding(.top, Theme.Spacing.component)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.section)
        .padding(.bottom, bottomPadding)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }

    private var artwork: some View {
        let size = min(availableWidth * 0.68, 300)
        return Group {
            if isLoading {
                // Size the skeleton itself, independently of an empty image's proposal.
                SkeletonView(cornerRadius: circularArtwork ? size / 2 : 12)
            } else {
                CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
            }
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: circularArtwork ? size / 2 : 12,
                                        style: .continuous))
    }
}

/// One tablet layout for every collection/profile hero. Page callers supply
/// content and actions; search placement and bottom alignment live here.
private struct IPadDetailHeader<Actions: View>: View {
    let artworkURL: String?
    let title: String
    let subtitle: String
    var subtitleDestination: Destination? = nil
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var showsSubtitle = true
    var searchText: Binding<String>? = nil
    var searchFocused: Binding<Bool>? = nil
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    var fullBleedArtwork = false
    var showsInlineSearch = true
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        MusicLibraryHeaderLayout(title: title, icon: nil, coverURL: artworkURL,
                                 circularCover: circularArtwork, isLoading: isLoading, usesPlaylistActions: true,
                                 searchText: searchText, searchFocused: searchFocused,
                                 searchPlaceholder: searchPlaceholder) {
            EmptyView()
        } metadata: {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                if showsSubtitle {
                    let subtitleRow = HStack(spacing: Theme.Spacing.small) {
                        if showsAvatar, let avatarURL {
                            CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false)
                                .frame(width: 24, height: 24)
                                .clipShape(Circle())
                                .accessibilityHidden(true)
                        }
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .lineLimit(2)
                    }
                    .contentShape(Rectangle())

                    if !isLoading, let subtitleDestination {
                        NavigationLink(value: subtitleDestination) { subtitleRow }
                            .buttonStyle(.plain)
                    } else {
                        subtitleRow
                    }
                }
                Text(metadataText)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            actions()
        }
    }
}

private enum FullBleedHeroMaskStops {
    /// Direct dissolve into the solid page tint without a mirrored blurred backdrop.
    static let cleanTintDissolve: [Gradient.Stop] = [
        .init(color: .black, location: 0.0),
        .init(color: .black, location: 0.58),
        .init(color: .black.opacity(0.82), location: 0.70),
        .init(color: .black.opacity(0.28), location: 0.85),
        .init(color: .clear, location: 0.97)
    ]

    /// Artist motion cover dissolve: folds the resting bottom readability scrim
    /// and seamless fade into a pure alpha curve reaching clear by 97% so the
    /// live animated `DetailArtworkBackground` shows through with zero edge.
    static let artistMotionDissolve: [Gradient.Stop] = [
        .init(color: .black, location: 0.0),
        .init(color: .black, location: 0.60),
        .init(color: .black.opacity(0.89), location: 0.70),
        .init(color: .black.opacity(0.75), location: 0.78),
        .init(color: .black.opacity(0.52), location: 0.84),
        .init(color: .black.opacity(0.28), location: 0.89),
        .init(color: .black.opacity(0.10), location: 0.93),
        .init(color: .clear, location: 0.97)
    ]

    /// Album motion cover dissolve: matches the album fade while leaving a clean
    /// transparent buffer at the bottom for the progressive blur curtain.
    static let albumMotionDissolve: [Gradient.Stop] = [
        .init(color: .black, location: 0.0),
        .init(color: .black, location: 0.58),
        .init(color: .black.opacity(0.78), location: 0.68),
        .init(color: .black.opacity(0.42), location: 0.78),
        .init(color: .black.opacity(0.14), location: 0.86),
        .init(color: .black.opacity(0.03), location: 0.92),
        .init(color: .clear, location: 0.96)
    ]

    /// Keeps scroll-blur tint lift clear of the hero's bottom clip edge.
    static let scrollTintMask: [Gradient.Stop] = [
        .init(color: .black, location: 0.0),
        .init(color: .black, location: 0.80),
        .init(color: .clear, location: 0.97)
    ]
}

private enum PlaylistActionMetrics {
    static let height = Theme.Layout.detailActionHeight
}

/// Three-button action row with playlist subscription.
struct PlaylistPrimaryActions<More: View>: View {
    var phoneLayout = PhonePageLayout()
    #if os(iOS)
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    #endif
    private var usesWideDetailHeader: Bool {
        #if os(iOS)
        !phoneLayout.isEnabled || phoneLandscapeChrome
        #else
        !phoneLayout.isEnabled
        #endif
    }
    let isSaved: Bool
    let canSave: Bool
    let canPlay: Bool
    let isSaving: Bool
    let onToggleSaved: () -> Void
    let onPlayAll: () -> Void
    var onShufflePlay: (() -> Void)? = nil
    var leadingIcon: String? = nil
    var primaryTitle: LocalizedStringKey = "播放"
    var primaryIcon: String? = "play.fill"
    var showsSaveButton = true
    var showsSaveInTrailingSlot = false
    var movesLeadingMenuToTrailingOnPhone = false
    var saveAccessibilityLabel: String? = nil
    var saveAccessibilityIdentifier = "playlistSubscribe"
    var horizontalPadding: CGFloat? = nil
    /// A menu left of the play button (or right of it on phone when `movesLeadingMenuToTrailingOnPhone` is true).
    var leadingMenu: AnyView? = nil
    @ViewBuilder var more: () -> More

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.detailPageTint) private var detailPageTint

    private var usesPhoneTrailingLeadingMenu: Bool {
        #if os(iOS)
        return !usesWideDetailHeader && movesLeadingMenuToTrailingOnPhone && leadingMenu != nil
        #else
        return false
        #endif
    }

    private var usesPhoneShuffleSlot: Bool {
        #if os(iOS)
        return !usesWideDetailHeader && (leadingMenu == nil || movesLeadingMenuToTrailingOnPhone) && onShufflePlay != nil
        #else
        return false
        #endif
    }

    private var saveButton: some View {
        Button(action: onToggleSaved) {
            Group {
                if let leadingIcon {
                    Image(systemName: leadingIcon)
                } else {
                    CollectionStarIcon(isSelected: isSaved)
                }
            }
                .font(.title2.weight(.semibold))
                .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                .compatGlass(interactive: true, in: Circle())
                // The legacy glass background does not participate in hit testing.
                // Make the entire visible control tappable, including empty icon space.
                .contentShape(Circle())
        }
        .disabled(!canSave)
        .opacity(canSave ? 1 : 0.45)
        .accessibilityLabel(saveAccessibilityLabel
            ?? (isSaved ? String(localized: "取消收藏歌单") : String(localized: "收藏歌单")))
        .accessibilityIdentifier(saveAccessibilityIdentifier)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if usesPhoneShuffleSlot, let onShufflePlay {
                Button(action: onShufflePlay) {
                    Image(systemName: "shuffle")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                        .compatGlass(interactive: true, in: Circle())
                        .contentShape(Circle())
                }
                .disabled(!canPlay)
                .accessibilityLabel("随机播放")
                .accessibilityIdentifier("playlistShufflePlay")
            } else if showsSaveButton {
                saveButton
            }

            if !usesPhoneTrailingLeadingMenu {
                leadingMenu
                    #if os(macOS)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    #endif
            }

            Button(action: onPlayAll) {
                Group {
                    if let primaryIcon {
                        Label(primaryTitle, systemImage: primaryIcon)
                    } else {
                        Text(primaryTitle)
                    }
                }
                    .font(Theme.Typography.cardTitle)
                    .frame(minWidth: 116, maxWidth: .infinity)
                    .frame(height: PlaylistActionMetrics.height)
                    .foregroundStyle(detailPageTint ?? (colorScheme == .dark ? .black : .white))
                    .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
            }
            .disabled(!canPlay)

            if usesPhoneTrailingLeadingMenu {
                leadingMenu
                    #if os(macOS)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    #endif
            } else if usesPhoneShuffleSlot && showsSaveInTrailingSlot {
                saveButton
            } else {
                more()
                    .tint(.primary)
                    #if os(macOS)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    #endif
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .frame(maxWidth: 328)
        .padding(.horizontal, horizontalPadding ?? (usesWideDetailHeader ? 0 : phoneLayout.contentInset))
    }
}

struct PlaylistMoreLabel: View {
    var icon = "ellipsis"

    var body: some View {
        Image(systemName: icon)
            .font(.title2.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
            #if os(macOS)
            // Let Menu own mouse tracking across the whole visible control.
            // An interactive glass label can capture clicks before NSMenu does.
            .compatGlass(in: Circle())
            .contentShape(Rectangle())
            #else
            .compatGlass(interactive: true, in: Circle())
            // The legacy glass (iOS 16–25) ignores hit testing, leaving only the
            // glyph tappable; a finger then snaps to the larger play button.
            .contentShape(Circle())
            #endif
    }
}

/// The shown history's platform, with the mark covers carry; nil is this device.
struct HistorySourceMenu: View {
    @Binding var selection: MusicProvider?
    let providers: [MusicProvider]
    /// What nil stands for: this device's history, or every platform's cloud.
    var allTitle = String(localized: "本地")
    var allIcon = "clock.fill"
    var buttonAllIcon: String? = nil
    var title = String(localized: "记录来源")
    var accessibilityID = "recentsSourceMenu"

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                #if os(iOS)
                Label(allTitle, systemImage: allIcon).tag(MusicProvider?.none)
                ForEach(providers) { provider in
                    PlatformMenuLabel(provider: provider).tag(MusicProvider?.some(provider))
                }
                #else
                Text(allTitle).tag(MusicProvider?.none)
                ForEach(providers) { Text($0.name).tag(MusicProvider?.some($0)) }
                #endif
            }
            .pickerStyle(.inline)
        } label: {
            icon
                .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                #if os(macOS)
                .compatGlass(in: Circle())
                .contentShape(Rectangle())
                #else
                .compatGlass(interactive: true, in: Circle())
                .contentShape(Circle())
                #endif
        }
        #if os(iOS)
        .tint(.primary)
        #endif
        .accessibilityLabel(title)
        .accessibilityValue(selection?.name ?? allTitle)
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder
    private var icon: some View {
        if let selection {
            PlatformMark(provider: selection, size: 24)
        } else {
            Image(systemName: buttonAllIcon ?? allIcon).font(.title2.weight(.semibold))
        }
    }
}

struct MusicLibraryActionSkeleton: View {
    var phoneLayout = PhonePageLayout()
    #if os(iOS)
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    #endif
    private var usesWideDetailHeader: Bool {
        #if os(iOS)
        !phoneLayout.isEnabled || phoneLandscapeChrome
        #else
        !phoneLayout.isEnabled
        #endif
    }
    var showsSaveButton = true
    var artistStyle = false

    var body: some View {
        #if os(iOS)
        if artistStyle && !usesWideDetailHeader {
            HStack(alignment: .center, spacing: 24) {
                SkeletonView(cornerRadius: 24).frame(width: 48, height: 48)
                SkeletonView(cornerRadius: 36).frame(width: 72, height: 72)
                SkeletonView(cornerRadius: 24).frame(width: 48, height: 48)
            }
            .padding(.horizontal, phoneLayout.contentInset)
        } else {
            standardSkeleton
        }
        #else
        standardSkeleton
        #endif
    }

    private var standardSkeleton: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if showsSaveButton || !usesWideDetailHeader { SkeletonView(cornerRadius: 28).frame(width: 56, height: 56) }
            SkeletonView(cornerRadius: 28).frame(minWidth: 116, maxWidth: .infinity).frame(height: 56)
            SkeletonView(cornerRadius: 28).frame(width: 56, height: 56)
        }
        .frame(maxWidth: 328)
        .padding(.horizontal, usesWideDetailHeader ? 0 : phoneLayout.contentInset)
    }
}

private struct ArtistTitleLogoView: View {
    let url: URL
    let fallbackTitle: String
    var fallbackTitleFont: Font = Theme.Typography.detailTitle
    let maxWidth: CGFloat
    @State private var loaded: (url: URL, image: PlatformImage)?

    private static let minMaxHeight: CGFloat = 86
    private static let portraitMaxHeight: CGFloat = 140
    /// Target visual area (pt^2) matched to Apple Music's artist wordmark scale,
    /// keeping wide signatures bold while letting vertical logos grow upward.
    private static let targetArea: CGFloat = 28000

    private var currentImage: PlatformImage? {
        if let loaded, loaded.url == url { return loaded.image }
        return ImageCache.shared.cachedImage(for: url)
    }

    /// Computes a dynamic height cap from the image's aspect ratio (zero pixel
    /// scanning), keeping wide wordmarks compact while letting vertical logos
    /// grow upward from the bottom edge.
    private func resolvedMaxHeight(for image: PlatformImage) -> CGFloat {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return Self.minMaxHeight }
        let aspect = max(size.width / size.height, 0.2)
        let balanced = (Self.targetArea / aspect).squareRoot()
        return min(Self.portraitMaxHeight, max(Self.minMaxHeight, balanced.rounded()))
    }

    var body: some View {
        Group {
            if let image = currentImage {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: maxWidth, maxHeight: resolvedMaxHeight(for: image), alignment: .bottom)
            } else {
                Text(fallbackTitle)
                    .font(fallbackTitleFont)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .bottom)
        .task(id: url) {
            if let cached = ImageCache.shared.cachedImage(for: url) {
                loaded = (url, cached)
                return
            }
            guard let image = await ImageCache.shared.image(for: url),
                  !Task.isCancelled else { return }
            loaded = (url, image)
        }
    }
}

#if os(iOS)
/// Presents a floating glass search bar below the navigation bar when triggered
/// from the top-right `...` menu, avoiding `.searchable`'s top scroll-view gap.
struct DetailSearchOverlayModifier: ViewModifier {
    let enabled: Bool
    @Binding var isPresented: Bool
    @Binding var text: String
    let prompt: String

    @State private var searchFocused = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if enabled && isPresented {
                    HStack(spacing: Theme.Spacing.tight) {
                        PlaylistSearchBar(text: $text, isFocused: $searchFocused, placeholder: prompt)
                        Button("取消") {
                            text = ""
                            searchFocused = false
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                isPresented = false
                            }
                        }
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .frame(height: Theme.Layout.controlHeight)
                        .compatGlass(interactive: true, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, Theme.Spacing.phonePage)
                    .padding(.vertical, Theme.Spacing.small)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            searchFocused = true
                        }
                    }
                }
            }
            .onChange(of: enabled) { active in
                if !active && isPresented {
                    isPresented = false
                    searchFocused = false
                }
            }
    }
}

/// Live progressive blur curtain for motion-cover heroes: uses Core Animation's
/// `variableBlur` backdrop filter (with the material tint layer hidden) when
/// available, and transparently falls back to a public two-tier blur otherwise.
private struct HeroProgressiveBlurView: UIViewRepresentable {
    var maxBlurRadius: CGFloat = 28
    /// Normalized vertical range (`0...1`) over which blur ramps from 0 to `maxBlurRadius`.
    var rampStart: CGFloat = 0.0
    var rampEnd: CGFloat = 0.285
    /// Set to `false` when off-screen or occluded so Core Animation skips backdrop capture.
    var isActive: Bool = true
    /// Set to `false` if building strictly with public UIKit APIs.
    var allowsVariableBlurFilter: Bool = true

    func makeUIView(context: Context) -> ProgressiveBlurHostView {
        ProgressiveBlurHostView(
            maxBlurRadius: maxBlurRadius,
            rampStart: rampStart,
            rampEnd: rampEnd,
            isActive: isActive,
            allowsVariableBlurFilter: allowsVariableBlurFilter
        )
    }

    func updateUIView(_ uiView: ProgressiveBlurHostView, context: Context) {
        uiView.configure(
            maxBlurRadius: maxBlurRadius,
            rampStart: rampStart,
            rampEnd: rampEnd,
            isActive: isActive,
            allowsVariableBlurFilter: allowsVariableBlurFilter
        )
    }

    static func dismantleUIView(_ uiView: ProgressiveBlurHostView, coordinator: Void) {
        uiView.dismantle()
    }
}

private final class ProgressiveBlurHostView: UIView {
    private var maxBlurRadius: CGFloat
    private var rampStart: CGFloat
    private var rampEnd: CGFloat
    private var allowsVariableBlurFilter: Bool

    private var variableEffectView: VariableBlurVisualEffectView?
    private var fallbackContainer: UIView?
    private var fallbackAnimators: [UIViewPropertyAnimator] = []

    init(
        maxBlurRadius: CGFloat,
        rampStart: CGFloat,
        rampEnd: CGFloat,
        isActive: Bool,
        allowsVariableBlurFilter: Bool
    ) {
        self.maxBlurRadius = maxBlurRadius
        self.rampStart = rampStart
        self.rampEnd = rampEnd
        self.allowsVariableBlurFilter = allowsVariableBlurFilter
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isHidden = !isActive
        setupEffect()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        maxBlurRadius: CGFloat,
        rampStart: CGFloat,
        rampEnd: CGFloat,
        isActive: Bool,
        allowsVariableBlurFilter: Bool
    ) {
        if isHidden != !isActive {
            isHidden = !isActive
        }
        let modeChanged = self.allowsVariableBlurFilter != allowsVariableBlurFilter
        guard modeChanged
            || self.maxBlurRadius != maxBlurRadius
            || self.rampStart != rampStart
            || self.rampEnd != rampEnd else { return }
        self.maxBlurRadius = maxBlurRadius
        self.rampStart = rampStart
        self.rampEnd = rampEnd
        self.allowsVariableBlurFilter = allowsVariableBlurFilter
        if modeChanged {
            dismantle()
            setupEffect()
        } else {
            variableEffectView?.updateParameters(
                maxBlurRadius: maxBlurRadius,
                rampStart: rampStart,
                rampEnd: rampEnd
            )
        }
    }

    func dismantle() {
        for animator in fallbackAnimators {
            animator.stopAnimation(true)
        }
        fallbackAnimators.removeAll()
        fallbackContainer?.removeFromSuperview()
        fallbackContainer = nil
        variableEffectView?.removeFromSuperview()
        variableEffectView = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let container = fallbackContainer {
            for subview in container.subviews {
                subview.layer.mask?.frame = subview.bounds
            }
        }
    }

    private func setupEffect() {
        if allowsVariableBlurFilter, installVariableBlur() {
            return
        }
        installPublicSteppedFallback()
    }

    private func installVariableBlur() -> Bool {
        let effectView = VariableBlurVisualEffectView(
            maxBlurRadius: maxBlurRadius,
            rampStart: rampStart,
            rampEnd: rampEnd
        )
        effectView.frame = bounds
        effectView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        effectView.isUserInteractionEnabled = false
        guard effectView.installOrVerifyFilter(forceRebuild: true) else {
            return false
        }
        addSubview(effectView)
        self.variableEffectView = effectView
        return true
    }

    /// Public API fallback: two-tier stepped blur that significantly reduces the
    /// double-vision ghosting of a single alpha-masked blur layer.
    private func installPublicSteppedFallback() {
        let container = UIView(frame: bounds)
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.isUserInteractionEnabled = false
        addSubview(container)
        self.fallbackContainer = container

        let mid = (rampStart + rampEnd) * 0.5
        addSteppedTier(in: container, intensity: 0.28, start: rampStart, end: mid)
        addSteppedTier(in: container, intensity: 0.78, start: max(0, mid - 0.03), end: rampEnd)
    }

    private func addSteppedTier(in container: UIView, intensity: CGFloat, start: CGFloat, end: CGFloat) {
        let blurView = UIVisualEffectView(effect: nil)
        blurView.frame = container.bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blurView.isUserInteractionEnabled = false
        container.addSubview(blurView)

        let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) {
            blurView.effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }
        animator.pausesOnCompletion = true
        animator.fractionComplete = intensity
        fallbackAnimators.append(animator)

        let fadeOutStart = max(Double(end), 0.86)
        let maskLayer = CAGradientLayer()
        maskLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor
        ]
        maskLayer.locations = [
            NSNumber(value: Double(start)),
            NSNumber(value: min(Double(end), fadeOutStart)),
            NSNumber(value: min(fadeOutStart, 0.94)),
            1.0
        ]
        maskLayer.frame = container.bounds
        blurView.layer.mask = maskLayer
    }
}

/// `UIVisualEffectView` subclass that re-applies the `variableBlur` backdrop filter
/// *after* UIKit's own `didMoveToWindow`, `layoutSubviews`, and trait-change updates,
/// preventing UIKit from resetting `backdropLayer.filters` back to uniform gaussian
/// blur + saturation (which otherwise produces a hard horizontal seam at the curtain top).
private final class VariableBlurVisualEffectView: UIVisualEffectView {
    private var maxBlurRadius: CGFloat
    private var rampStart: CGFloat
    private var rampEnd: CGFloat
    private var installedFilter: NSObject?
    private var traitRegistration: Any?

    private static var maskCache: [String: CGImage] = [:]

    init(maxBlurRadius: CGFloat, rampStart: CGFloat, rampEnd: CGFloat) {
        self.maxBlurRadius = maxBlurRadius
        self.rampStart = rampStart
        self.rampEnd = rampEnd
        super.init(effect: UIBlurEffect(style: .regular))
        // Lock interface style so light->dark palette transitions on the page
        // never trigger UIKit's `_updateEffects` material rebuild mid-crossfade.
        overrideUserInterfaceStyle = .dark
        if #available(iOS 17.0, *) {
            traitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: VariableBlurVisualEffectView, _) in
                self.reapplyAfterUIKitUpdate()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateParameters(maxBlurRadius: CGFloat, rampStart: CGFloat, rampEnd: CGFloat) {
        self.maxBlurRadius = maxBlurRadius
        self.rampStart = rampStart
        self.rampEnd = rampEnd
        installOrVerifyFilter(forceRebuild: true)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        reapplyAfterUIKitUpdate()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        installOrVerifyFilter(forceRebuild: false)
    }

    @available(iOS, deprecated: 17.0)
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) {
            reapplyAfterUIKitUpdate()
        }
    }

    private func reapplyAfterUIKitUpdate() {
        installOrVerifyFilter(forceRebuild: false)
        // UIKit may defer `_updateEffects` until the end of the current runloop turn
        // after window attachment or a light/dark trait flip.
        DispatchQueue.main.async { [weak self] in
            self?.installOrVerifyFilter(forceRebuild: false)
        }
    }

    @discardableResult
    func installOrVerifyFilter(forceRebuild: Bool) -> Bool {
        var backdropLayer: CALayer?
        for subview in subviews {
            let viewTypeName = String(describing: type(of: subview))
            let layerTypeName = String(describing: type(of: subview.layer))
            if viewTypeName.contains("Backdrop") || layerTypeName.contains("Backdrop") {
                backdropLayer = subview.layer
            } else if !subview.isHidden {
                // Hide UIKit's milky material tint overlay so live video hues stay vibrant.
                subview.isHidden = true
            }
        }
        guard let backdropLayer else { return false }

        if forceRebuild || installedFilter == nil {
            guard let filter = Self.makeVariableBlurFilter(
                radius: maxBlurRadius,
                rampStart: rampStart,
                rampEnd: rampEnd
            ) else {
                return false
            }
            installedFilter = filter
        }
        guard let filter = installedFilter else { return false }

        let currentFilters = backdropLayer.filters
        let isAlreadyInstalled = currentFilters?.count == 1
            && (currentFilters?.first as AnyObject?) === filter
        if !isAlreadyInstalled || forceRebuild {
            backdropLayer.filters = [filter]
            // Capture the backdrop at 1x logical point resolution (9x fewer pixels than 3x
            // screen scale) because the top crisp area is already outside this curtain.
            backdropLayer.setValue(CGFloat(1.0), forKey: "scale")
        }
        return true
    }

    private static func makeVariableBlurFilter(
        radius: CGFloat,
        rampStart: CGFloat,
        rampEnd: CGFloat
    ) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard filterClass.responds(to: selector),
              let filter = filterClass.perform(selector, with: "variableBlur")?.takeUnretainedValue() as? NSObject,
              let maskImage = cachedRampMask(start: rampStart, end: rampEnd) else {
            return nil
        }
        filter.setValue(maskImage, forKey: "inputMaskImage")
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        return filter
    }

    /// Generates and caches a 1×256 Perlin smootherstep gradient mask (~1 KB).
    private static func cachedRampMask(start: CGFloat, end: CGFloat) -> CGImage? {
        let key = "\(Int((start * 1000).rounded()))_\(Int((end * 1000).rounded()))"
        if let cached = maskCache[key] { return cached }

        let height = 256
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: height), format: format).image { ctx in
            let cg = ctx.cgContext
            for y in 0..<height {
                let t = CGFloat(y) / CGFloat(height - 1)
                let u = min(1, max(0, (t - start) / max(end - start, 0.0001)))
                let alpha = u * u * u * (u * (u * 6 - 15) + 10)
                cg.setFillColor(red: 0, green: 0, blue: 0, alpha: alpha)
                cg.fill(CGRect(x: 0, y: y, width: 1, height: 1))
            }
        }
        guard let cgImage = image.cgImage else { return nil }
        maskCache[key] = cgImage
        return cgImage
    }
}

/// Whole-hero uniform live blur driven by scroll progress after passing nearly half the cover.
/// Inactive (`isHidden = true`) at rest for zero backdrop overdraw; uses Core Animation's
/// `gaussianBlur` backdrop filter at 1x scale when available, with a public `UIBlurEffect` fallback.
private struct HeroUniformBlurView: UIViewRepresentable {
    var blurRadius: CGFloat
    var maxBlurRadius: CGFloat = 25
    var isActive: Bool = false

    func makeUIView(context: Context) -> UniformBlurHostView {
        UniformBlurHostView(
            blurRadius: blurRadius,
            maxBlurRadius: maxBlurRadius,
            isActive: isActive
        )
    }

    func updateUIView(_ uiView: UniformBlurHostView, context: Context) {
        uiView.configure(
            blurRadius: blurRadius,
            maxBlurRadius: maxBlurRadius,
            isActive: isActive
        )
    }

    static func dismantleUIView(_ uiView: UniformBlurHostView, coordinator: Void) {
        uiView.dismantle()
    }
}

private final class UniformBlurHostView: UIView {
    private var blurRadius: CGFloat
    private var maxBlurRadius: CGFloat
    private var effectView: UniformBlurVisualEffectView?
    private var fallbackBlurView: UIVisualEffectView?
    private var fallbackAnimator: UIViewPropertyAnimator?

    private var fallbackFraction: CGFloat {
        guard maxBlurRadius > 0 else { return 0 }
        return min(1, max(0, blurRadius / maxBlurRadius)) * 0.85
    }

    init(blurRadius: CGFloat, maxBlurRadius: CGFloat, isActive: Bool) {
        self.blurRadius = blurRadius
        self.maxBlurRadius = maxBlurRadius
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isHidden = !isActive
        setupEffect()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(blurRadius: CGFloat, maxBlurRadius: CGFloat, isActive: Bool) {
        let wasHidden = isHidden
        if isHidden != !isActive {
            isHidden = !isActive
        }
        self.blurRadius = blurRadius
        self.maxBlurRadius = maxBlurRadius

        if let effectView {
            effectView.updateBlurRadius(blurRadius, forceVerify: wasHidden && isActive)
        } else {
            fallbackAnimator?.fractionComplete = fallbackFraction
        }
    }

    func dismantle() {
        fallbackAnimator?.stopAnimation(true)
        fallbackAnimator = nil
        fallbackBlurView?.removeFromSuperview()
        fallbackBlurView = nil
        effectView?.removeFromSuperview()
        effectView = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fallbackBlurView?.layer.mask?.frame = fallbackBlurView?.bounds ?? .zero
    }

    private func setupEffect() {
        let view = UniformBlurVisualEffectView(blurRadius: blurRadius)
        view.frame = bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isUserInteractionEnabled = false
        if view.installOrVerifyFilter(forceRebuild: true) {
            addSubview(view)
            self.effectView = view
            return
        }
        installPublicFallback()
    }

    private func installPublicFallback() {
        let blurView = UIVisualEffectView(effect: nil)
        blurView.frame = bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blurView.isUserInteractionEnabled = false
        let maskLayer = CAGradientLayer()
        maskLayer.colors = [
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor
        ]
        maskLayer.locations = [0.0, 0.72, 0.96]
        maskLayer.frame = bounds
        blurView.layer.mask = maskLayer
        addSubview(blurView)

        let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) {
            blurView.effect = UIBlurEffect(style: .regular)
        }
        animator.pausesOnCompletion = true
        animator.fractionComplete = fallbackFraction
        self.fallbackBlurView = blurView
        self.fallbackAnimator = animator
    }
}

private final class UniformBlurVisualEffectView: UIVisualEffectView {
    private var blurRadius: CGFloat
    private var installedFilter: NSObject?
    private var traitRegistration: Any?

    init(blurRadius: CGFloat) {
        self.blurRadius = blurRadius
        super.init(effect: UIBlurEffect(style: .regular))
        // Lock interface style so light->dark palette transitions on the page
        // never trigger UIKit's `_updateEffects` material rebuild mid-crossfade.
        overrideUserInterfaceStyle = .dark
        if #available(iOS 17.0, *) {
            traitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: UniformBlurVisualEffectView, _) in
                self.reapplyAfterUIKitUpdate()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateBlurRadius(_ radius: CGFloat, forceVerify: Bool) {
        let changed = abs(blurRadius - radius) > 0.01
        blurRadius = radius
        guard changed || forceVerify else { return }
        if !forceVerify,
           let backdropLayer = findBackdropLayer(),
           let filter = installedFilter,
           backdropLayer.filters?.count == 1,
           (backdropLayer.filters?.first as AnyObject?) === filter {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.setValue(radius, forKeyPath: "filters.scrollBlur.inputRadius")
            CATransaction.commit()
        } else {
            reapplyAfterUIKitUpdate()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        reapplyAfterUIKitUpdate()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        installOrVerifyFilter(forceRebuild: false)
    }

    @available(iOS, deprecated: 17.0)
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) {
            reapplyAfterUIKitUpdate()
        }
    }

    private func reapplyAfterUIKitUpdate() {
        installOrVerifyFilter(forceRebuild: false)
        DispatchQueue.main.async { [weak self] in
            self?.installOrVerifyFilter(forceRebuild: false)
        }
    }

    private func findBackdropLayer() -> CALayer? {
        var backdropLayer: CALayer?
        for subview in subviews {
            let viewTypeName = String(describing: type(of: subview))
            let layerTypeName = String(describing: type(of: subview.layer))
            if viewTypeName.contains("Backdrop") || layerTypeName.contains("Backdrop") {
                backdropLayer = subview.layer
            } else if !subview.isHidden {
                subview.isHidden = true
            }
        }
        return backdropLayer
    }

    @discardableResult
    func installOrVerifyFilter(forceRebuild: Bool) -> Bool {
        guard let backdropLayer = findBackdropLayer() else { return false }

        if forceRebuild || installedFilter == nil {
            guard let filter = Self.makeGaussianBlurFilter(radius: blurRadius) else {
                return false
            }
            installedFilter = filter
        }
        guard let filter = installedFilter else { return false }

        let currentFilters = backdropLayer.filters
        let isAlreadyInstalled = currentFilters?.count == 1
            && (currentFilters?.first as AnyObject?) === filter
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !isAlreadyInstalled || forceRebuild {
            filter.setValue(blurRadius, forKey: "inputRadius")
            backdropLayer.filters = [filter]
            backdropLayer.setValue(CGFloat(1.0), forKey: "scale")
        } else {
            backdropLayer.setValue(blurRadius, forKeyPath: "filters.scrollBlur.inputRadius")
        }
        CATransaction.commit()
        return true
    }

    private static var bottomFadeMask: CGImage? = makeBottomFadeMask(fadeStart: 0.72, fadeEnd: 0.96)

    private static func makeGaussianBlurFilter(radius: CGFloat) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard filterClass.responds(to: selector) else { return nil }

        // Prefer `variableBlur` with a smooth bottom fade-out mask so the large
        // scroll blur radius (up to 25pt) tapers to 0 before the hero bottom edge
        // instead of bleeding bright cover pixels into the clip boundary.
        if let maskImage = bottomFadeMask,
           let filter = filterClass.perform(selector, with: "variableBlur")?.takeUnretainedValue() as? NSObject {
            filter.setValue("scrollBlur", forKey: "name")
            filter.setValue(maskImage, forKey: "inputMaskImage")
            filter.setValue(radius, forKey: "inputRadius")
            filter.setValue(true, forKey: "inputNormalizeEdges")
            return filter
        }

        guard let filter = filterClass.perform(selector, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        filter.setValue("scrollBlur", forKey: "name")
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        return filter
    }

    /// Generates a 1×256 mask that stays opaque from top through `fadeStart` and
    /// tapers via Perlin smootherstep to 0 by `fadeEnd`.
    private static func makeBottomFadeMask(fadeStart: CGFloat, fadeEnd: CGFloat) -> CGImage? {
        let height = 256
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: height), format: format).image { ctx in
            let cg = ctx.cgContext
            for y in 0..<height {
                let t = CGFloat(y) / CGFloat(height - 1)
                let u = min(1, max(0, (t - fadeStart) / max(fadeEnd - fadeStart, 0.0001)))
                let smoother = u * u * u * (u * (u * 6 - 15) + 10)
                let alpha = 1 - smoother
                cg.setFillColor(red: 0, green: 0, blue: 0, alpha: alpha)
                cg.fill(CGRect(x: 0, y: y, width: 1, height: 1))
            }
        }
        return image.cgImage
    }
}
#endif
