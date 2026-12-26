import SwiftUI

/// Controls which scroll axes `trackpadScrollAdjust` accepts.
enum TrackpadScrollMode {
    /// Accepts both horizontal and vertical two-finger scroll / mouse wheel.
    case any
    /// Accepts horizontal scroll anywhere in the view, and vertical scroll
    /// only within the bottom `CGFloat` points (e.g. a slim scrubber rail
    /// inside a taller capsule bar).
    case horizontalWithBottomVerticalZone(CGFloat)
}

#if os(macOS)
import AppKit

/// Tracks macOS two-finger trackpad scroll / mouse wheel events that fall inside
/// the attached view's bounds without intercepting clicks or drag gestures.
private struct ScrollWheelAdjustModifier: ViewModifier {
    let mode: TrackpadScrollMode
    let isEnabled: Bool
    let onDelta: (CGFloat) -> Bool
    let onEnded: (() -> Void)?

    func body(content: Content) -> some View {
        content.background(
            ScrollWheelMonitorView(mode: mode, isEnabled: isEnabled, onDelta: onDelta, onEnded: onEnded)
        )
    }
}

private struct ScrollWheelMonitorView: NSViewRepresentable {
    let mode: TrackpadScrollMode
    let isEnabled: Bool
    let onDelta: (CGFloat) -> Bool
    let onEnded: (() -> Void)?

    func makeNSView(context: Context) -> MonitorNSView {
        let view = MonitorNSView()
        view.mode = mode
        view.isEnabled = isEnabled
        view.onDelta = onDelta
        view.onEnded = onEnded
        return view
    }

    func updateNSView(_ view: MonitorNSView, context: Context) {
        view.mode = mode
        view.setEnabled(isEnabled)
        view.onDelta = onDelta
        view.onEnded = onEnded
    }

    final class MonitorNSView: NSView {
        var mode: TrackpadScrollMode = .any
        var isEnabled = true
        var onDelta: ((CGFloat) -> Bool)?
        var onEnded: (() -> Void)?
        private var monitor: Any?
        private var isTrackingGesture = false
        private var trackingHorizontal = false
        private var swallowMomentum = false
        private var idleCommitWork: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func setEnabled(_ enabled: Bool) {
            isEnabled = enabled
            if !enabled {
                idleCommitWork?.cancel()
                idleCommitWork = nil
                isTrackingGesture = false
                trackingHorizontal = false
                swallowMomentum = false
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitor()
            } else {
                removeMonitor()
            }
        }

        deinit {
            removeMonitor()
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      self.isEnabled,
                      let window = self.window,
                      event.window === window,
                      !self.isHiddenOrHasHiddenAncestor,
                      let onDelta = self.onDelta else {
                    return event
                }

                // Always finish an in-flight gesture if fingers lift even after
                // drifting slightly outside bounds.
                if self.isTrackingGesture, event.phase == .ended || event.phase == .cancelled {
                    self.isTrackingGesture = false
                    self.swallowMomentum = (event.phase == .ended)
                    self.idleCommitWork?.cancel()
                    self.idleCommitWork = nil
                    self.onEnded?()
                    return nil
                }

                if event.phase == .began {
                    self.swallowMomentum = false
                }

                // Ignore inertia momentum only for gestures we actually handled so
                // vertical scrolling of underlying views is never interrupted.
                if !event.momentumPhase.isEmpty {
                    if self.swallowMomentum {
                        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                            self.swallowMomentum = false
                        }
                        return nil
                    }
                    return event
                }

                let localPoint = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(localPoint) else {
                    return event
                }

                if event.phase == .ended || event.phase == .cancelled {
                    return event
                }

                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                let usesHorizontal: Bool
                if self.isTrackingGesture {
                    usesHorizontal = self.trackingHorizontal
                } else {
                    switch self.mode {
                    case .any:
                        usesHorizontal = abs(dx) > abs(dy)
                    case .horizontalWithBottomVerticalZone(let bottomHeight):
                        if localPoint.y <= bottomHeight {
                            usesHorizontal = abs(dx) > abs(dy)
                        } else {
                            guard abs(dx) > abs(dy) else { return event }
                            usesHorizontal = true
                        }
                    }
                }
                let raw = usesHorizontal ? dx : dy
                guard raw != 0 else {
                    return self.isTrackingGesture ? nil : event
                }

                // Normalize direction so swiping right/up increases the value
                // regardless of whether Natural Scrolling is enabled.
                let naturalSign: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
                let directional: CGFloat = usesHorizontal ? (-raw * naturalSign) : (raw * naturalSign)

                let step: CGFloat
                if event.hasPreciseScrollingDeltas {
                    step = directional / 420.0
                } else {
                    step = directional > 0 ? 0.02 : -0.02
                }

                guard onDelta(step) else { return event }

                if event.phase != [] {
                    if !self.isTrackingGesture {
                        self.trackingHorizontal = usesHorizontal
                    }
                    self.isTrackingGesture = true
                } else if self.onEnded != nil {
                    // Discrete mouse wheel has no phase; commit shortly after it stops.
                    self.idleCommitWork?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        self?.onEnded?()
                    }
                    self.idleCommitWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
                }
                return nil
            }
        }

        private func removeMonitor() {
            idleCommitWork?.cancel()
            idleCommitWork = nil
            isTrackingGesture = false
            swallowMomentum = false
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
#endif

extension View {
    /// Adjusts a slider control using two-finger trackpad scroll or mouse wheel on macOS.
    /// `delta` is a normalized signed fraction (positive = increase, negative = decrease).
    @ViewBuilder
    func trackpadScrollAdjust(mode: TrackpadScrollMode = .any,
                              isEnabled: Bool = true,
                              onDelta: @escaping (CGFloat) -> Bool,
                              onEnded: (() -> Void)? = nil) -> some View {
        #if os(macOS)
        modifier(ScrollWheelAdjustModifier(mode: mode, isEnabled: isEnabled, onDelta: onDelta, onEnded: onEnded))
        #else
        self
        #endif
    }
}
