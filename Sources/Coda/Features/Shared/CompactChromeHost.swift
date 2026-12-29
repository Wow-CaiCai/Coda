#if os(iOS)
import SwiftUI

/// Child controls get first refusal. Padding and gaps consume touches here
/// even when SwiftUI's transparent hosting view returns no hit-tested child.
/// `hitInsets` excludes the outer shadow bleed so touches outside the actual
/// chrome frame pass straight through to the content underneath.
private final class ChromeTouchBoundary: UIView {
    var hitInsets: UIEdgeInsets = .zero

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.inset(by: hitInsets).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              self.point(inside: point, with: event) else { return nil }
        return super.hitTest(point, with: event) ?? self
    }
}

/// Hosts wide iPad floating chrome (top-leading, top-trailing, and bottom bar)
/// as native sibling UIHostingControllers on iPadOS 16–25 so touches on floating
/// controls never leak to UIKit scroll views underneath, while the open center
/// top area remains completely transparent to hits.
struct WideChromeHost<Content: View, TopLeading: View, TopTrailing: View, BottomChrome: View>: UIViewControllerRepresentable {
    /// Extra room around each hosted chrome view so `StaticDropShadow` (28pt reach)
    /// and the tab bar lens overlay are never clipped by `UIHostingController`'s bounds.
    private static var shadowBleed: CGFloat { 32 }

    let showsTopChrome: Bool
    let topInset: CGFloat
    let sideInset: CGFloat
    let bottomHeight: CGFloat
    let bottomOffset: CGFloat
    var onPageBackgroundChange: (Color?) -> Void = { _ in }
    var onPageColorSchemeChange: (ColorScheme?) -> Void = { _ in }
    @ViewBuilder var content: () -> Content
    @ViewBuilder var topLeading: () -> TopLeading
    @ViewBuilder var topTrailing: () -> TopTrailing
    @ViewBuilder var bottom: () -> BottomChrome
    @Environment(\.self) private var environment

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        let bleed = Self.shadowBleed
        controller.update(
            content: AnyView(content().environment(\.self, environment)
                .onPreferenceChange(AppPageBackgroundKey.self, perform: onPageBackgroundChange)
                .onPreferenceChange(AppPageColorSchemeKey.self) { chrome in
                    if !chrome.isPending { onPageColorSchemeChange(chrome.scheme) }
                }),
            topLeading: AnyView(topLeading().environment(\.self, environment)
                .padding(bleed)
                .ignoresSafeArea()),
            topTrailing: AnyView(topTrailing().environment(\.self, environment)
                .padding(bleed)
                .ignoresSafeArea()),
            bottom: AnyView(bottom().environment(\.self, environment)
                .padding(.vertical, bleed)
                .ignoresSafeArea()),
            showsTopChrome: showsTopChrome,
            topInset: topInset,
            sideInset: sideInset,
            bottomHeight: bottomHeight,
            bottomOffset: bottomOffset,
            shadowBleed: bleed
        )
    }

    final class Controller: UIViewController {
        private let contentHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topLeadingHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topTrailingHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let bottomHost = UIHostingController(rootView: AnyView(EmptyView()))
        private let topLeadingBoundary = ChromeTouchBoundary()
        private let topTrailingBoundary = ChromeTouchBoundary()
        private let bottomBoundary = ChromeTouchBoundary()
        private var topLeadingTop: NSLayoutConstraint!
        private var topLeadingLeft: NSLayoutConstraint!
        private var topTrailingTop: NSLayoutConstraint!
        private var topTrailingRight: NSLayoutConstraint!
        private var bottomHeight: NSLayoutConstraint!
        private var bottomConstraint: NSLayoutConstraint!

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            attach(contentHost, to: view)

            for host in [topLeadingHost, topTrailingHost] {
                if #available(iOS 16.0, *) {
                    host.sizingOptions = .intrinsicContentSize
                }
            }
            for host in [topLeadingHost, topTrailingHost, bottomHost] {
                if #available(iOS 16.4, *) {
                    host.safeAreaRegions = []
                }
            }

            topLeadingBoundary.backgroundColor = .clear
            topLeadingBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topLeadingBoundary)
            topLeadingTop = topLeadingBoundary.topAnchor.constraint(equalTo: view.topAnchor)
            topLeadingLeft = topLeadingBoundary.leadingAnchor.constraint(equalTo: view.leadingAnchor)
            NSLayoutConstraint.activate([topLeadingTop, topLeadingLeft])
            attach(topLeadingHost, to: topLeadingBoundary)

            topTrailingBoundary.backgroundColor = .clear
            topTrailingBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topTrailingBoundary)
            topTrailingTop = topTrailingBoundary.topAnchor.constraint(equalTo: view.topAnchor)
            topTrailingRight = topTrailingBoundary.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            NSLayoutConstraint.activate([topTrailingTop, topTrailingRight])
            attach(topTrailingHost, to: topTrailingBoundary)

            bottomBoundary.backgroundColor = .clear
            bottomBoundary.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bottomBoundary)
            bottomHeight = bottomBoundary.heightAnchor.constraint(equalToConstant: 0)
            bottomConstraint = bottomBoundary.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            NSLayoutConstraint.activate([
                bottomBoundary.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                bottomBoundary.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                bottomConstraint,
                bottomHeight
            ])
            attach(bottomHost, to: bottomBoundary)
        }

        private func attach(_ child: UIViewController, to container: UIView) {
            addChild(child)
            child.view.backgroundColor = .clear
            child.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                child.view.topAnchor.constraint(equalTo: container.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            child.didMove(toParent: self)
        }

        func update(content: AnyView, topLeading: AnyView, topTrailing: AnyView, bottom: AnyView,
                    showsTopChrome: Bool, topInset: CGFloat, sideInset: CGFloat,
                    bottomHeight: CGFloat, bottomOffset: CGFloat, shadowBleed: CGFloat) {
            loadViewIfNeeded()
            contentHost.rootView = content
            topLeadingHost.rootView = topLeading
            topTrailingHost.rootView = topTrailing
            bottomHost.rootView = bottom
            topLeadingBoundary.isHidden = !showsTopChrome
            topLeadingBoundary.isUserInteractionEnabled = showsTopChrome
            topTrailingBoundary.isHidden = !showsTopChrome
            topTrailingBoundary.isUserInteractionEnabled = showsTopChrome
            let allSidesBleed = UIEdgeInsets(top: shadowBleed, left: shadowBleed, bottom: shadowBleed, right: shadowBleed)
            topLeadingBoundary.hitInsets = allSidesBleed
            topTrailingBoundary.hitInsets = allSidesBleed
            bottomBoundary.hitInsets = UIEdgeInsets(top: shadowBleed, left: 0, bottom: shadowBleed, right: 0)
            topLeadingTop.constant = topInset - shadowBleed
            topLeadingLeft.constant = sideInset - shadowBleed
            topTrailingTop.constant = topInset - shadowBleed
            topTrailingRight.constant = -(sideInset - shadowBleed)
            self.bottomHeight.constant = bottomHeight + shadowBleed * 2
            bottomConstraint.constant = -(bottomOffset - shadowBleed)
            topLeadingHost.view.invalidateIntrinsicContentSize()
            topTrailingHost.view.invalidateIntrinsicContentSize()
            bringChromeToFront()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            bringChromeToFront()
        }

        private func bringChromeToFront() {
            view.bringSubviewToFront(topLeadingBoundary)
            view.bringSubviewToFront(topTrailingBoundary)
            view.bringSubviewToFront(bottomBoundary)
        }
    }
}
#endif
