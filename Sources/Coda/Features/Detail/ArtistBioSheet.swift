#if os(iOS)
import SwiftUI

/// Holds sheet presentation state for `ArtistBioSheet` without publishing changes
/// to `ArtistDetailView` (so tapping the bio button never triggers a full detail
/// page re-diff or interrupts hero rendering).
@MainActor
final class ArtistBioPresentation: ObservableObject {
    struct Request: Identifiable {
        let id = UUID()
        let artistID: Int
        let artist: ArtistSummary
        let provider: MusicProvider
        let fallbackSongCount: Int
    }

    @MainActor
    final class State: ObservableObject {
        @Published var request: Request?
    }

    let state = State()

    func present(artistID: Int, artist: ArtistSummary, provider: MusicProvider, fallbackSongCount: Int) {
        state.request = Request(
            artistID: artistID,
            artist: artist,
            provider: provider,
            fallbackSongCount: fallbackSongCount
        )
    }
}

/// Minimal observer view that presents `ArtistBioSheet` in isolation.
struct ArtistBioSheetHost: View {
    @ObservedObject private var state: ArtistBioPresentation.State

    init(presentation: ArtistBioPresentation) {
        _state = ObservedObject(wrappedValue: presentation.state)
    }

    var body: some View {
        Color.clear
            .sheet(item: $state.request) { req in
                ArtistBioSheet(
                    artistID: req.artistID,
                    artist: req.artist,
                    provider: req.provider,
                    fallbackSongCount: req.fallbackSongCount
                )
            }
    }
}

/// Dedicated artist biography sheet using the artist's static portrait and
/// auto-extracted dominant backdrop color, with categorized platform metadata.
struct ArtistBioSheet: View {
    let artistID: Int
    let artist: ArtistSummary
    let provider: MusicProvider
    let fallbackSongCount: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var bio: ArtistBio
    @State private var isLoadingRemote = false
    @State private var sampledAssets: DetailArtworkAssets?
    @State private var sheetWidth: CGFloat = 390

    @MainActor
    init(artistID: Int, artist: ArtistSummary, provider: MusicProvider, fallbackSongCount: Int = 0) {
        self.artistID = artistID
        self.artist = artist
        self.provider = provider
        self.fallbackSongCount = fallbackSongCount
        let initial = ArtistBioLoader.shared.cached(artistID: artistID, provider: provider)
            ?? ArtistBioLoader.seed(from: artist, fallbackSongCount: fallbackSongCount)
        _bio = State(initialValue: initial)
    }

    private var artworkURL: URL? {
        artist.picUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    private var resolvedAssets: DetailArtworkAssets {
        if let sampledAssets { return sampledAssets }
        if let url = artworkURL, let cached = DetailArtworkProvider.shared.cachedAssets(for: url) {
            return cached
        }
        return .fallback(dark: systemScheme == .dark)
    }

    private var resolvedScheme: ColorScheme {
        resolvedAssets.effectiveDark(for: systemScheme) ? .dark : .light
    }

    private var backdropColor: Color {
        resolvedAssets.background(for: systemScheme)
    }

    private var primaryInk: Color {
        resolvedScheme == .dark ? .white : .black
    }

    private var heroHeight: CGFloat {
        min(max(sheetWidth * 1.06, 330), 460)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            backdropColor
                .ignoresSafeArea()

            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    staticHeroHeader
                    contentBody
                }
            }
            .coordinateSpace(name: "artistBioScroll")
            .ignoresSafeArea(edges: .top)

            closeButton
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { if geo.size.width > 0 { sheetWidth = geo.size.width } }
                    .onChange(of: geo.size.width) { newWidth in
                        if newWidth > 0 { sheetWidth = newWidth }
                    }
            }
        }
        .foregroundStyle(primaryInk, primaryInk.opacity(0.60), primaryInk.opacity(0.38))
        .environment(\.detailPageTint, backdropColor)
        .environment(\.colorScheme, resolvedScheme)
        .task(id: artist.picUrl ?? "") {
            await sampleStaticArtwork()
        }
        .task(id: "\(provider.rawValue):\(artistID)") {
            await loadFullBio()
        }
    }

    private var staticHeroHeader: some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let height = max(geo.size.height, 1)
                let minY = geo.frame(in: .named("artistBioScroll")).minY
                let pullDown = max(0, minY)
                let displayHeight = height + pullDown

                ZStack(alignment: .top) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(1536), animated: false) {
                        backdropColor
                    }
                    .frame(width: width, height: displayHeight)
                    .clipped()

                    // Single-pass solid-tint gradient dissolve into `backdropColor`
                    // (avoids an extra offscreen alpha `.mask` pass during scrolling).
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .clear, location: 0.48),
                            .init(color: backdropColor.opacity(0.28), location: 0.62),
                            .init(color: backdropColor.opacity(0.68), location: 0.76),
                            .init(color: backdropColor.opacity(0.92), location: 0.88),
                            .init(color: backdropColor, location: 0.98),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(width: width, height: displayHeight)
                }
                .frame(width: width, height: displayHeight, alignment: .top)
                .offset(y: -pullDown)
            }
            .frame(height: heroHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            Text(artist.name)
                .font(.system(size: 36, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity)
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 26) {
            if !bio.facts.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(bio.facts) { fact in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(fact.label)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .detailVibrantSecondary()
                            Text(fact.value)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if !bio.sections.isEmpty {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(bio.sections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(section.title)
                                .font(.title3.bold())
                                .foregroundStyle(.primary)
                            Text(section.body)
                                .font(.subheadline)
                                .foregroundStyle(primaryInk.opacity(0.68))
                                .detailVibrantSecondary()
                                .lineSpacing(4.5)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            } else if !isLoadingRemote {
                Text("暂无歌手简介")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .detailVibrantSecondary()
            }

            if isLoadingRemote {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(primaryInk)
                    Text("正在加载更多简介信息…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .detailVibrantSecondary()
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 44)
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .compatGlass(interactive: true, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(.top, 16)
        .padding(.leading, 16)
        .accessibilityLabel("关闭")
        .accessibilityIdentifier("artistBioClose")
    }

    private func sampleStaticArtwork() async {
        guard let url = artworkURL else { return }
        if let cached = DetailArtworkProvider.shared.cachedAssets(for: url) {
            sampledAssets = cached
            return
        }
        guard let loaded = await DetailArtworkProvider.shared.assets(for: url),
              !Task.isCancelled else { return }
        if reduceMotion {
            sampledAssets = loaded
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                sampledAssets = loaded
            }
        }
    }

    private func loadFullBio() async {
        if let cached = ArtistBioLoader.shared.cached(artistID: artistID, provider: provider) {
            bio = cached
            isLoadingRemote = false
            return
        }
        isLoadingRemote = true
        defer { isLoadingRemote = false }
        let loaded = await ArtistBioLoader.shared.load(
            artistID: artistID,
            artist: artist,
            provider: provider,
            fallbackSongCount: fallbackSongCount
        )
        guard !Task.isCancelled else { return }
        if reduceMotion {
            bio = loaded
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                bio = loaded
            }
        }
    }
}
#endif
