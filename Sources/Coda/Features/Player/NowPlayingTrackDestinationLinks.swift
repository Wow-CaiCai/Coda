import SwiftUI

/// Links the current track artists without requiring another navigation stack.
/// Single-artist tracks open the artist page directly; multi-artist tracks open
/// a menu to choose which artist to view, avoiding mis-taps on adjacent names.
struct NowPlayingTrackDestinationLinks<LabelContent: View>: View {
    let track: Track
    let font: Font
    let color: Color
    let onOpenDestination: (Destination) -> Void
    private let customLabel: (() -> LabelContent)?

    private var artists: [ArtistRef] {
        Self.validArtists(for: track)
    }

    private var displayArtistNames: String {
        Self.displayArtistNames(for: track)
    }

    init(
        track: Track,
        font: Font,
        color: Color,
        onOpenDestination: @escaping (Destination) -> Void,
        @ViewBuilder label: @escaping () -> LabelContent
    ) {
        self.track = track
        self.font = font
        self.color = color
        self.onOpenDestination = onOpenDestination
        self.customLabel = label
    }

    var body: some View {
        Group {
            if let customLabel {
                wrappedBody(customLabel())
            } else {
                inlineBody
            }
        }
        .font(font)
        .lineLimit(1)
    }

    @ViewBuilder
    private func wrappedBody(_ content: LabelContent) -> some View {
        if artists.isEmpty {
            content
                .foregroundStyle(color)
        } else if artists.count == 1, let artist = artists.first {
            content
                .foregroundStyle(color)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .overlay {
                    Button {
                        LocalImportedMusic.shared.openArtist(artist, for: track, open: onOpenDestination)
                    } label: {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
        } else {
            // Keep `Menu` in an overlay rather than hosting `MarqueeStripHost`
            // inside `Menu`'s label so Core Animation scrolling and AppKit/UIKit
            // representable rendering are never disrupted by menu chrome.
            content
                .foregroundStyle(color)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .overlay {
                    artistMenu {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                }
        }
    }

    @ViewBuilder
    private var inlineBody: some View {
        if artists.isEmpty {
            Text(displayArtistNames)
                .foregroundStyle(color)
        } else if artists.count == 1, let artist = artists.first {
            Button {
                LocalImportedMusic.shared.openArtist(artist, for: track, open: onOpenDestination)
            } label: {
                Text(artist.name)
                    .foregroundStyle(color)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开歌手：\(artist.name)")
        } else {
            artistMenu {
                Text(displayArtistNames)
                    .foregroundStyle(color)
                    .contentShape(Rectangle())
            }
        }
    }

    private func artistMenu<MenuLabel: View>(@ViewBuilder label: () -> MenuLabel) -> some View {
        Menu {
            Section("查看歌手") {
                ForEach(Array(artists.enumerated()), id: \.offset) { _, artist in
                    Button {
                        LocalImportedMusic.shared.openArtist(artist, for: track, open: onOpenDestination)
                    } label: {
                        #if os(iOS)
                        Label(artist.name, systemImage: "music.mic")
                        #else
                        Text(artist.name)
                        #endif
                    }
                }
            }
        } label: {
            label()
        }
        #if os(macOS)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        #else
        .menuOrder(.fixed)
        .tint(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel("查看歌手：\(displayArtistNames)")
    }

    static func validArtists(for track: Track) -> [ArtistRef] {
        LocalImportedMusic.navigableArtists(for: track)
    }

    static func displayArtistNames(for track: Track) -> String {
        let valid = validArtists(for: track)
        if valid.isEmpty {
            return track.artistNames
        }
        return valid.map(\.name).joined(separator: " / ")
    }
}

extension NowPlayingTrackDestinationLinks where LabelContent == EmptyView {
    init(
        track: Track,
        font: Font,
        color: Color,
        onOpenDestination: @escaping (Destination) -> Void
    ) {
        self.track = track
        self.font = font
        self.color = color
        self.onOpenDestination = onOpenDestination
        self.customLabel = nil
    }
}
