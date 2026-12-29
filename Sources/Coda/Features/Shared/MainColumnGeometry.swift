import SwiftUI

/// Only horizontal geometry affects the floating player and ambient chrome.
/// MainWindow stores this reference in State without subscribing to it; small
/// chrome views observe it so split-view animation does not rebuild navigation.
@MainActor
final class MainColumnGeometry: ObservableObject {
    struct Layout: Equatable {
        var width: CGFloat = 0
        var leadingInset: CGFloat = 0

        init(frame: CGRect = .zero) {
            width = frame.width
            leadingInset = frame.minX
        }
    }

    @Published private(set) var layout = Layout()

    func update(_ next: Layout, animation: Animation? = nil) {
        guard next != layout else { return }
        withAnimation(animation) { layout = next }
    }
}

/// Preserve the last usable viewport through scene deactivation. UIKit's
/// snapshot/reattachment layouts must not resize scroll views and clamp their
/// native offsets. This stores geometry only; it never scrolls a page.
struct SceneViewportSize {
    private(set) var lastActiveSize: CGSize?

    func resolved(_ proposed: CGSize, active: Bool) -> CGSize {
        if active, Self.isUsable(proposed) { return proposed }
        return lastActiveSize ?? (Self.isUsable(proposed) ? proposed : .zero)
    }

    mutating func record(_ proposed: CGSize, active: Bool) {
        guard active, Self.isUsable(proposed) else { return }
        lastActiveSize = proposed
    }

    private static func isUsable(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }
}

private struct MainColumnGeometryKey: EnvironmentKey {
    static let defaultValue: MainColumnGeometry? = nil
}

extension EnvironmentValues {
    var mainColumnGeometry: MainColumnGeometry? {
        get { self[MainColumnGeometryKey.self] }
        set { self[MainColumnGeometryKey.self] = newValue }
    }
}

#if os(iOS)
/// The native split controller expresses sidebar clearance through safe areas.
/// Legacy iPad chrome is laid out directly by MainWindow instead.
struct IPadDetailColumnContent<Content: View>: View {
    @ObservedObject var geometry: MainColumnGeometry
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .environment(\.musicLibraryContentWidth,
                         geometry.layout.width > 0 ? geometry.layout.width : .infinity)
    }
}
#endif
