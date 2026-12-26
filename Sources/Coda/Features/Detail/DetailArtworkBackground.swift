// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX ArtworkAccentColorProvider.swift and PlaylistDetailContent.swift
// at 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import AVFoundation
#endif

/// Shared bottom-edge color sampling used by both Now Playing motion covers
/// and detail page artwork backgrounds so the same cover always produces the
/// exact same backdrop color.
enum ArtworkBottomEdgeSampler {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    struct Sample: Sendable {
        let red: Double
        let green: Double
        let blue: Double
    }

    /// Averages the bottom 10% strip of `cgImage` in sRGB.
    static func averageBottomStrip(of cgImage: CGImage) -> Sample? {
        guard cgImage.width > 0, cgImage.height > 0 else { return nil }
        let strip = CGRect(
            x: 0,
            y: cgImage.height * 9 / 10,
            width: cgImage.width,
            height: max(1, cgImage.height / 10)
        )
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let edge = cgImage.cropping(to: strip),
              let bitmapContext = CGContext(
                  data: &pixel,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        bitmapContext.interpolationQuality = .medium
        bitmapContext.draw(edge, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Sample(
            red: Double(pixel[0]) / 255.0,
            green: Double(pixel[1]) / 255.0,
            blue: Double(pixel[2]) / 255.0
        )
    }

    /// Scales an sRGB sample down to linear relative luminance <= 0.16 (5:1 contrast
    /// for white text). Darker colors stay as they are.
    static func readableDarkRGB(_ sample: Sample) -> Sample {
        let linearR = pow(sample.red, 2.2)
        let linearG = pow(sample.green, 2.2)
        let linearB = pow(sample.blue, 2.2)
        let luminance = 0.2126 * linearR + 0.7152 * linearG + 0.0722 * linearB
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1.0 / 2.2) : 1.0
        return Sample(
            red: sample.red * scale,
            green: sample.green * scale,
            blue: sample.blue * scale
        )
    }

    #if os(iOS)
    /// Extracts a representative frame from a motion cover video (0.5s, falling back
    /// to 1.5s if near-black, then loose-tolerance 0.5s).
    static func extractRepresentativeFrame(from url: URL) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 320)

        let primaryTime = CMTime(value: 1, timescale: 2) // 0.5s
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var frame = try? await generator.image(at: primaryTime).image

        if (frame == nil || (frame.map(isNearBlackFrame) ?? false)), !Task.isCancelled {
            if let later = try? await generator.image(at: CMTime(value: 3, timescale: 2)).image,
               !Task.isCancelled {
                frame = later
            }
        }
        if frame == nil, !Task.isCancelled {
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            frame = try? await generator.image(at: primaryTime).image
        }
        guard !Task.isCancelled else { return nil }
        return frame
    }

    private static func isNearBlackFrame(_ cgImage: CGImage) -> Bool {
        guard cgImage.width > 0, cgImage.height > 0 else { return false }
        let gridSize = 8
        var pixels = [UInt8](repeating: 0, count: gridSize * gridSize * 4)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let bitmapContext = CGContext(
            data: &pixels,
            width: gridSize,
            height: gridSize,
            bitsPerComponent: 8,
            bytesPerRow: gridSize * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }
        bitmapContext.interpolationQuality = .high
        bitmapContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: gridSize, height: gridSize))
        let count = gridSize * gridSize
        var totalLum = 0.0
        for i in 0..<count {
            let base = i * 4
            let pr = Double(pixels[base]) / 255.0
            let pg = Double(pixels[base + 1]) / 255.0
            let pb = Double(pixels[base + 2]) / 255.0
            totalLum += pr * 0.2126 + pg * 0.7152 + pb * 0.0722
        }
        return (totalLum / Double(count)) < 0.04
    }
    #endif
}

// Keep async results reference-backed and scalar-aligned. SIMD3<Double> in
// the SwiftUI task result triggers a task-allocation abort on device runtimes.
final class DetailArtworkAssets: @unchecked Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let darkRed: Double
    let darkGreen: Double
    let darkBlue: Double
    let isDark: Bool

    init(red: Double, green: Double, blue: Double,
         darkRed: Double, darkGreen: Double, darkBlue: Double,
         isDark: Bool) {
        self.red = red
        self.green = green
        self.blue = blue
        self.darkRed = darkRed
        self.darkGreen = darkGreen
        self.darkBlue = darkBlue
        self.isDark = isDark
    }

    static func fallback(dark: Bool) -> DetailArtworkAssets {
        let value = dark ? 0.11 : 0.95
        return DetailArtworkAssets(red: value, green: value, blue: value,
                                   darkRed: 0.11, darkGreen: 0.11, darkBlue: 0.11,
                                   isDark: dark)
    }

    func effectiveDark(for systemScheme: ColorScheme) -> Bool {
        systemScheme == .dark || isDark
    }

    func background(for systemScheme: ColorScheme) -> Color {
        if systemScheme == .dark && !isDark {
            return Color(.sRGB, red: darkRed, green: darkGreen, blue: darkBlue, opacity: 1)
        }
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}

actor DetailArtworkProvider {
    static let shared = DetailArtworkProvider()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private final class Box: NSObject {
        let assets: DetailArtworkAssets
        init(_ assets: DetailArtworkAssets) { self.assets = assets }
    }
    private final class BlurBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
    #if os(iOS)
    /// Carries the sampled palette together with the video's orientation flag
    /// (used by `PlaylistDetailHero` for hero aspect height, never to filter palette sampling).
    final class VideoAssets: NSObject, @unchecked Sendable {
        let assets: DetailArtworkAssets
        let isPortrait: Bool
        init(assets: DetailArtworkAssets, isPortrait: Bool) {
            self.assets = assets
            self.isPortrait = isPortrait
        }
    }
    #endif
    private nonisolated(unsafe) let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 80
        cache.totalCostLimit = 12 * 1_024 * 1_024
        return cache
    }()
    private nonisolated(unsafe) let blurCache: NSCache<NSString, BlurBox> = {
        let cache = NSCache<NSString, BlurBox>()
        cache.countLimit = 60
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()
    #if os(iOS)
    private nonisolated(unsafe) let videoCache: NSCache<NSURL, VideoAssets> = {
        let cache = NSCache<NSURL, VideoAssets>()
        cache.countLimit = 40
        cache.totalCostLimit = 12 * 1_024 * 1_024
        return cache
    }()
    #endif

    private var inflight: [URL: Task<DetailArtworkAssets?, Never>] = [:]
    private var inflightBlur: [NSString: Task<CGImage?, Never>] = [:]
    #if os(iOS)
    private var inflightVideo: [URL: Task<VideoAssets?, Never>] = [:]
    #endif

    /// Normalizes artwork URLs across pages (scheme + sampling size) so the same
    /// cover always resolves to a single cache entry and identical palette.
    private nonisolated static func canonicalArtworkURL(for url: URL) -> URL {
        let resized = url.absoluteString.resizedImageURL(160) ?? url
        if var components = URLComponents(url: resized, resolvingAgainstBaseURL: false),
           components.scheme == "http" {
            components.scheme = "https"
            return components.url ?? resized
        }
        return resized
    }

    nonisolated func cachedAssets(for url: URL) -> DetailArtworkAssets? {
        let key = Self.canonicalArtworkURL(for: url)
        return cache.object(forKey: key as NSURL)?.assets
    }

    #if os(iOS)
    nonisolated func cachedVideoAssets(for url: URL) -> VideoAssets? {
        videoCache.object(forKey: url as NSURL)
    }

    func videoAssets(for url: URL) async -> VideoAssets? {
        if let cached = videoCache.object(forKey: url as NSURL) { return cached }
        if let existing = inflightVideo[url] { return await existing.value }
        let task = Task<VideoAssets?, Never> {
            await computeVideoAssets(for: url)
        }
        inflightVideo[url] = task
        let result = await task.value
        inflightVideo[url] = nil
        return result
    }

    private func computeVideoAssets(for url: URL) async -> VideoAssets? {
        guard let selectedFrame = await ArtworkBottomEdgeSampler.extractRepresentativeFrame(from: url),
              !Task.isCancelled,
              let built = buildMotionCoverAssets(from: selectedFrame) else {
            return nil
        }
        let isPortrait = Double(selectedFrame.height) / Double(max(1, selectedFrame.width)) > 1.05
        let result = VideoAssets(assets: built, isPortrait: isPortrait)
        videoCache.setObject(result, forKey: url as NSURL, cost: 0)
        return result
    }

    /// Samples the video's bottom 10% edge and darkens it to relative luminance <= 0.16
    /// (5:1 contrast for white text), matching `NowPlayingMotionCover`'s `MotionCover.load`.
    private func buildMotionCoverAssets(from cgImage: CGImage) -> DetailArtworkAssets? {
        guard let sample = ArtworkBottomEdgeSampler.averageBottomStrip(of: cgImage) else {
            return nil
        }
        let dark = ArtworkBottomEdgeSampler.readableDarkRGB(sample)
        return DetailArtworkAssets(
            red: dark.red,
            green: dark.green,
            blue: dark.blue,
            darkRed: dark.red,
            darkGreen: dark.green,
            darkBlue: dark.blue,
            isDark: true
        )
    }
    #endif

    private nonisolated static func blurCacheKey(url: URL, pixelLimit: Int, radius: Float) -> NSString {
        "\(url.absoluteString)#blur=\(pixelLimit):\(Int((radius * 10).rounded()))" as NSString
    }

    nonisolated func cachedBlurredArtwork(for url: URL, pixelLimit: Int = 256, radius: Float = 16) -> CGImage? {
        blurCache.object(forKey: Self.blurCacheKey(url: url, pixelLimit: pixelLimit, radius: radius))?.image
    }

    private func loadCIImage(for url: URL, pixelLimit: Int) async -> CIImage? {
        let resizedURL = url.absoluteString.resizedImageURL(pixelLimit) ?? url
        guard let cachedPlatformImage = await ImageCache.shared.image(for: resizedURL),
              !Task.isCancelled,
              let cgImage = cachedPlatformImage.cgImageRef else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    func blurredArtwork(for url: URL, sourceImage: CGImage? = nil, pixelLimit: Int = 256, radius: Float = 16) async -> CGImage? {
        let key = Self.blurCacheKey(url: url, pixelLimit: pixelLimit, radius: radius)
        if let cached = blurCache.object(forKey: key) { return cached.image }
        if let existing = inflightBlur[key] { return await existing.value }
        let task = Task<CGImage?, Never> {
            await computeBlurredArtwork(for: url, sourceImage: sourceImage, key: key, pixelLimit: pixelLimit, radius: radius)
        }
        inflightBlur[key] = task
        let result = await task.value
        inflightBlur[key] = nil
        return result
    }

    private func computeBlurredArtwork(for url: URL, sourceImage: CGImage?, key: NSString, pixelLimit: Int, radius: Float) async -> CGImage? {
        let initialImage: CIImage?
        if let sourceImage {
            initialImage = CIImage(cgImage: sourceImage)
        } else {
            initialImage = await loadCIImage(for: url, pixelLimit: pixelLimit)
        }
        guard var image = initialImage,
              !Task.isCancelled else { return nil }
        let limit = CGFloat(pixelLimit)
        let dimension = max(image.extent.width, image.extent.height)
        if dimension > limit {
            let scale = CIFilter.lanczosScaleTransform()
            scale.inputImage = image
            scale.scale = Float(limit / dimension)
            scale.aspectRatio = 1
            image = scale.outputImage ?? image
        }
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = image.clampedToExtent()
        blur.radius = radius
        guard let output = blur.outputImage?.cropped(to: extent),
              let cgImage = context.createCGImage(output, from: extent, format: .RGBA8, colorSpace: colorSpace)
        else { return nil }
        blurCache.setObject(BlurBox(cgImage), forKey: key, cost: cgImage.width * cgImage.height * 4)
        return cgImage
    }

    func assets(for url: URL) async -> DetailArtworkAssets? {
        let key = Self.canonicalArtworkURL(for: url)
        if let cached = cache.object(forKey: key as NSURL) { return cached.assets }
        if let existing = inflight[key] { return await existing.value }
        let task = Task<DetailArtworkAssets?, Never> {
            await computeAssets(for: url, key: key)
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    private func computeAssets(for url: URL, key: URL) async -> DetailArtworkAssets? {
        let requestURL = url.absoluteString.resizedImageURL(160) ?? url
        guard let platformImage = await ImageCache.shared.image(for: requestURL),
              !Task.isCancelled,
              let cgImage = platformImage.cgImageRef,
              let assets = buildAssets(from: cgImage) else {
            return nil
        }
        cache.setObject(Box(assets), forKey: key as NSURL, cost: 0)
        return assets
    }

    private func buildAssets(from cgImage: CGImage) -> DetailArtworkAssets? {
        guard let sample = ArtworkBottomEdgeSampler.averageBottomStrip(of: cgImage) else {
            return nil
        }
        let srgbLuminance = sample.red * 0.2126 + sample.green * 0.7152 + sample.blue * 0.0722
        let isDark = srgbLuminance < 0.52
        let dark = ArtworkBottomEdgeSampler.readableDarkRGB(sample)
        let lightSourceWeight = 0.25
        let lightNeutral = 0.96 * 0.75
        let lightRed = sample.red * lightSourceWeight + lightNeutral
        let lightGreen = sample.green * lightSourceWeight + lightNeutral
        let lightBlue = sample.blue * lightSourceWeight + lightNeutral

        return DetailArtworkAssets(
            red: isDark ? dark.red : lightRed,
            green: isDark ? dark.green : lightGreen,
            blue: isDark ? dark.blue : lightBlue,
            darkRed: dark.red,
            darkGreen: dark.green,
            darkBlue: dark.blue,
            isDark: isDark
        )
    }
}

private struct DetailPaletteReadyKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// `nil` when the page has no artwork background; otherwise whether the
    /// sampled palette is ready. The hero stays hidden until it is, then fades in
    /// together with the page color in one animation.
    var detailPaletteReady: Bool? {
        get { self[DetailPaletteReadyKey.self] }
        set { self[DetailPaletteReadyKey.self] = newValue }
    }
}

private struct DetailPageTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

private struct DetailMotionCoverPortraitKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Solid artwork-sampled page color, so the hero dissolve and status-bar
    /// blur tint match the page background exactly.
    var detailPageTint: Color? {
        get { self[DetailPageTintKey.self] }
        set { self[DetailPageTintKey.self] = newValue }
    }

    /// Whether the active detail page's sampled motion cover is portrait,
    /// shared from `DetailArtworkBackground` so `PlaylistDetailHero` avoids
    /// duplicating the `videoAssets` task.
    var detailMotionCoverIsPortrait: Bool {
        get { self[DetailMotionCoverPortraitKey.self] }
        set { self[DetailMotionCoverPortraitKey.self] = newValue }
    }
}

struct DetailArtworkBackground: ViewModifier {
    let artworkURL: String?
    var enabled = true
    var motionCoverURL: URL? = nil
    /// Artist pages and white-wordmark motion heroes can lock to the precomputed
    /// dark palette (`darkRed/Green/Blue`) so bright intro frames never flip the
    /// backdrop to light and wash out white titles or controls.
    var prefersDarkPalette = false
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assets: DetailArtworkAssets?
    @State private var foregroundScheme: ColorScheme?
    @State private var samplingFailed = false
    #if os(iOS)
    @State private var activeMotionCoverURL: URL?
    @State private var motionCoverIsPortrait = false
    #endif

    private var effectiveScheme: ColorScheme {
        prefersDarkPalette ? .dark : systemScheme
    }

    private var validArtworkURL: URL? {
        artworkURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    private var hasArtworkSource: Bool {
        #if os(iOS)
        return validArtworkURL != nil || motionCoverURL != nil
        #else
        return validArtworkURL != nil
        #endif
    }

    private var palette: DetailArtworkAssets {
        if let assets { return assets }
        #if os(iOS)
        if let motionURL = motionCoverURL,
           let cachedVideo = DetailArtworkProvider.shared.cachedVideoAssets(for: motionURL) {
            return cachedVideo.assets
        }
        #endif
        if let url = validArtworkURL,
           let cached = DetailArtworkProvider.shared.cachedAssets(for: url) {
            return cached
        }
        return .fallback(dark: effectiveScheme == .dark)
    }

    private var paletteReady: Bool {
        if assets != nil { return true }
        #if os(iOS)
        if let motionURL = motionCoverURL,
           DetailArtworkProvider.shared.cachedVideoAssets(for: motionURL) != nil {
            return true
        }
        #endif
        if let url = validArtworkURL,
           DetailArtworkProvider.shared.cachedAssets(for: url) != nil {
            return true
        }
        return false
    }

    /// True only while an actual artwork source is actively being sampled,
    /// so pages with missing or failed covers never leave chrome frozen.
    private var isPalettePending: Bool {
        usesArtworkBackground && !paletteReady && hasArtworkSource && !samplingFailed
    }

    var phoneLayout = PhonePageLayout()
    private var usesArtworkBackground: Bool {
        enabled && phoneLayout.isEnabled
    }

    private var resolvedForegroundScheme: ColorScheme {
        if effectiveScheme == .dark { return .dark }
        if let foregroundScheme { return foregroundScheme }
        #if os(iOS)
        if let motionURL = motionCoverURL,
           let cachedVideo = DetailArtworkProvider.shared.cachedVideoAssets(for: motionURL) {
            return cachedVideo.assets.isDark ? .dark : .light
        }
        #endif
        if let url = validArtworkURL,
           let cached = DetailArtworkProvider.shared.cachedAssets(for: url) {
            return cached.isDark ? .dark : .light
        }
        return systemScheme
    }

    /// Only publish a concrete tint once the palette is ready (or when already in
    /// Dark Mode / locked dark palette), so `PlayerClearanceSpacer` and chrome
    /// never paint a white fallback slab underneath the tab bar while sampling.
    private var publishedPageTint: Color? {
        guard usesArtworkBackground, paletteReady || effectiveScheme == .dark else { return nil }
        return palette.background(for: effectiveScheme)
    }

    private var resolvedMotionCoverIsPortrait: Bool {
        #if os(iOS)
        guard let motionURL = motionCoverURL else { return false }
        if activeMotionCoverURL == motionURL { return motionCoverIsPortrait }
        return DetailArtworkProvider.shared.cachedVideoAssets(for: motionURL)?.isPortrait ?? false
        #else
        return false
        #endif
    }

    func body(content: Content) -> some View {
        content
            .background {
                if usesArtworkBackground {
                    // Direct full-bleed solid fill (no GeometryReader) so push transitions
                    // immediately cover the entire screen including bottom tab bar safe area.
                    palette.background(for: effectiveScheme)
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                } else {
                    Theme.LikedMusic.background(systemScheme)
                        .ignoresSafeArea()
                }
            }
            .preference(key: AppPageBackgroundKey.self,
                        value: publishedPageTint)
            // Atomic scheme + pending flag so navigation and tab bar chrome never
            // observe a transient split update while sampling finishes.
            .preference(key: AppPageColorSchemeKey.self,
                        value: AppPageChromeScheme(
                            scheme: usesArtworkBackground && !isPalettePending ? resolvedForegroundScheme : nil,
                            isPending: isPalettePending
                        ))
            .environment(\.detailPageTint, publishedPageTint)
            .environment(\.detailPaletteReady, usesArtworkBackground ? paletteReady : nil)
            .environment(\.detailMotionCoverIsPortrait, resolvedMotionCoverIsPortrait)
            .modifier(TranslucentSecondaryInk(
                enabled: usesArtworkBackground,
                isDark: resolvedForegroundScheme == .dark))
            .environment(\.colorScheme, usesArtworkBackground ? resolvedForegroundScheme : systemScheme)
            #if os(iOS)
            .modifier(LegacyBarColorScheme(
                scheme: usesArtworkBackground ? resolvedForegroundScheme : systemScheme,
                deferUpdate: isPalettePending
            ))
            #endif
            .task(id: "\(artworkURL ?? ""):\(usesArtworkBackground)") {
                guard usesArtworkBackground else { return }
                let provider = DetailArtworkProvider.shared
                #if os(iOS)
                if activeMotionCoverURL != nil { return }
                if let motionURL = motionCoverURL,
                   provider.cachedVideoAssets(for: motionURL) != nil {
                    return
                }
                #endif
                guard let url = validArtworkURL else { return }
                let cached = provider.cachedAssets(for: url)
                if cached == nil, samplingFailed { samplingFailed = false }
                let loaded: DetailArtworkAssets?
                if let cached { loaded = cached }
                else { loaded = await provider.assets(for: url) }
                guard !Task.isCancelled else { return }
                guard let loaded else {
                    if assets == nil { samplingFailed = true }
                    return
                }
                #if os(iOS)
                if activeMotionCoverURL != nil { return }
                if let motionURL = motionCoverURL,
                   provider.cachedVideoAssets(for: motionURL) != nil {
                    return
                }
                #endif
                samplingFailed = false
                applyLoadedAssets(loaded, cached: cached != nil)
            }
            #if os(iOS)
            .task(id: "\(motionCoverURL?.absoluteString ?? ""):\(usesArtworkBackground)") {
                guard usesArtworkBackground, let url = motionCoverURL else {
                    activeMotionCoverURL = nil
                    motionCoverIsPortrait = false
                    return
                }
                let provider = DetailArtworkProvider.shared
                let cachedVideo = provider.cachedVideoAssets(for: url)
                let result: DetailArtworkProvider.VideoAssets?
                if let cachedVideo { result = cachedVideo }
                else { result = await provider.videoAssets(for: url) }
                // All motion covers (square, landscape, portrait) drive the palette
                // once video frames are ready, overriding the initial static cover.
                guard !Task.isCancelled, let result else {
                    if !Task.isCancelled {
                        activeMotionCoverURL = nil
                        motionCoverIsPortrait = false
                        if assets == nil && validArtworkURL == nil { samplingFailed = true }
                    }
                    return
                }
                samplingFailed = false
                activeMotionCoverURL = url
                motionCoverIsPortrait = result.isPortrait
                applyLoadedAssets(result.assets, cached: cachedVideo != nil)
            }
            #endif
    }

    private func applyLoadedAssets(_ loaded: DetailArtworkAssets, cached: Bool) {
        let targetScheme: ColorScheme = loaded.isDark ? .dark : .light
        if assets === loaded {
            if foregroundScheme != targetScheme {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { foregroundScheme = targetScheme }
            }
            return
        }
        let alreadyShowingCached = assets == nil && cached
        // Tight threshold (0.012) so dark video re-sampling (RGB compressed to 0...0.17)
        // always cross-fades cleanly instead of being treated as unchanged.
        let matchesCurrentColor = assets.map { existing in
            abs(existing.red - loaded.red) < 0.012
                && abs(existing.green - loaded.green) < 0.012
                && abs(existing.blue - loaded.blue) < 0.012
                && existing.isDark == loaded.isDark
        } ?? false
        // Initial fallback -> sampled transition settles swiftly (0.18s) to avoid
        // a prolonged light-to-dark flash; subsequent static -> video transitions
        // stay gentle (0.45s).
        let duration = assets == nil ? 0.18 : 0.45
        let animation: Animation? = reduceMotion || alreadyShowingCached || matchesCurrentColor
            ? nil : .timingCurve(0.25, 0, 0.2, 1, duration: duration)
        if alreadyShowingCached || matchesCurrentColor {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                assets = loaded
                foregroundScheme = targetScheme
            }
        } else {
            withAnimation(animation) {
                assets = loaded
                foregroundScheme = targetScheme
            }
        }
    }
}

/// On artwork-tinted pages, `.secondary` / `.tertiary` resolve to translucent
/// pure white or black instead of the system's bluish gray.
private struct TranslucentSecondaryInk: ViewModifier {
    let enabled: Bool
    let isDark: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            let ink: Color = isDark ? .white : .black
            content.foregroundStyle(ink, ink.opacity(0.56), ink.opacity(0.38))
        } else {
            content
        }
    }
}

/// Applies `.plusLighter` on dark artwork backdrops and `.plusDarker` on light
/// artwork backdrops so secondary text (subtitles, artist names, metadata,
/// durations) blends cleanly with the sampled page tint.
private struct DetailVibrantSecondaryModifier: ViewModifier {
    let enabled: Bool
    @Environment(\.detailPageTint) private var detailPageTint
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled && detailPageTint != nil {
            content.blendMode(colorScheme == .dark ? .plusLighter : .plusDarker)
        } else {
            content
        }
    }
}

extension View {
    func detailVibrantSecondary(_ enabled: Bool = true) -> some View {
        modifier(DetailVibrantSecondaryModifier(enabled: enabled))
    }
}

/// Renders a downscaled, once-baked CoreImage Gaussian blur so hero mirrors and
/// full-screen backdrops never pay a live multi-pass GPU blur on every scroll frame.
struct PreblurredArtworkView: View {
    let artworkURL: String?
    var pixelLimit: Int
    var radius: Float
    /// When non-nil, renders the blurred cover stacked with a vertical mirror
    /// of the same decoded `CGImage` at `side x side` each, avoiding duplicate
    /// view state and task scheduling.
    var mirroredSquareSide: CGFloat? = nil
    /// Optional already-decoded image to blur directly in memory (avoiding a
    /// second network/cache fetch) and to show as an immediate fallback so
    /// container background colors never flash through before the bake finishes.
    var sourceImage: PlatformImage? = nil
    @State private var loaded: (key: String, image: CGImage)?

    init(artworkURL: String?, pixelLimit: Int = 256, radius: Float = 16,
         mirroredSquareSide: CGFloat? = nil, sourceImage: PlatformImage? = nil) {
        self.artworkURL = artworkURL
        self.pixelLimit = pixelLimit
        self.radius = radius
        self.mirroredSquareSide = mirroredSquareSide
        self.sourceImage = sourceImage
    }

    private var url: URL? {
        artworkURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    private var requestKey: String {
        "\(artworkURL ?? "")|\(pixelLimit)|\(radius)"
    }

    private var currentImage: CGImage? {
        if let loaded, loaded.key == requestKey { return loaded.image }
        guard let url else { return nil }
        return DetailArtworkProvider.shared.cachedBlurredArtwork(for: url, pixelLimit: pixelLimit, radius: radius)
    }

    var body: some View {
        Group {
            if let cgImage = currentImage {
                if let side = mirroredSquareSide {
                    let image = Image(decorative: cgImage, scale: 1).resizable()
                    VStack(spacing: 0) {
                        image
                            .aspectRatio(contentMode: .fill)
                            .frame(width: side, height: side)
                            .clipped()
                        image
                            .aspectRatio(contentMode: .fill)
                            .frame(width: side, height: side)
                            .clipped()
                            .scaleEffect(x: 1, y: -1)
                    }
                } else {
                    Image(decorative: cgImage, scale: 1)
                        .resizable()
                }
            } else if let sourceImage {
                Image(platformImage: sourceImage)
                    .resizable()
                    .blur(radius: CGFloat(radius), opaque: true)
            } else {
                Color.clear
            }
        }
        .task(id: requestKey) {
            guard let url else {
                loaded = nil
                return
            }
            let key = requestKey
            if let cached = DetailArtworkProvider.shared.cachedBlurredArtwork(for: url, pixelLimit: pixelLimit, radius: radius) {
                loaded = (key, cached)
                return
            }
            guard let image = await DetailArtworkProvider.shared.blurredArtwork(
                for: url, sourceImage: sourceImage?.cgImageRef, pixelLimit: pixelLimit, radius: radius
            ), !Task.isCancelled else { return }
            loaded = (key, image)
        }
    }
}

#if os(iOS)
/// Keeps the navigation bar (back/more/done buttons & title) in sync with the
/// artwork's light/dark verdict on all iOS versions. Before iOS 26 we also tint
/// `.tabBar`; from iOS 26 on we omit `.tabBar` so Liquid Glass and
/// `.tabBarMinimizeBehavior(.onScrollDown)` continue working normally.
/// Uses an optional scheme argument (never `if/else`) so toggling `deferUpdate`
/// preserves SwiftUI structural identity of the entire detail page.
private struct LegacyBarColorScheme: ViewModifier {
    let scheme: ColorScheme
    var deferUpdate: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        let applied: ColorScheme? = deferUpdate ? nil : scheme
        if #available(iOS 26.0, *) {
            content.toolbarColorScheme(applied, for: .navigationBar)
        } else {
            content.toolbarColorScheme(applied, for: .navigationBar, .tabBar)
        }
    }
}
#endif
