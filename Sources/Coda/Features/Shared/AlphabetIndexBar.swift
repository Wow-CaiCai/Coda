import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Tracks scroll activity and scrubbing state to auto-show/hide `AlphabetIndexBar`.
@MainActor
final class AlphabetIndexScrollTracker: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var isScrubbing = false
    @Published private(set) var activeLetter: String?

    private var hideTask: Task<Void, Never>?
    private let hideDelay: Duration = .milliseconds(1500)

    deinit {
        hideTask?.cancel()
    }

    func noteScrollActivity() {
        if !isVisible {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isVisible = true
            }
        }
        if !isScrubbing {
            scheduleHide()
        }
    }

    func beginScrubbing(letter: String) {
        hideTask?.cancel()
        hideTask = nil
        if !isVisible {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                isVisible = true
            }
        }
        isScrubbing = true
        activeLetter = letter
    }

    func endScrubbing() {
        isScrubbing = false
        withAnimation(.easeOut(duration: 0.18)) {
            activeLetter = nil
        }
        scheduleHide()
    }

    func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        isScrubbing = false
        activeLetter = nil
        if isVisible {
            isVisible = false
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: self?.hideDelay ?? .milliseconds(1500))
            guard !Task.isCancelled, let self, !self.isScrubbing else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.isVisible = false
            }
        }
    }
}

/// Floating Coda glass A–Z side index capsule that appears while scrolling and
/// auto-hides after scrolling stops.
struct AlphabetIndexBar: View {
    let letters: [String]
    @ObservedObject var tracker: AlphabetIndexScrollTracker
    let onSelect: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeIndex: Int?
    #if os(iOS)
    @State private var feedback = UISelectionFeedbackGenerator()
    #endif

    private let capsuleWidth: CGFloat = 22
    private let hitWidth: CGFloat = 34
    private let capsuleVerticalPadding: CGFloat = 7
    private let coordinateSpaceName = "alphabetIndexCapsule"

    var body: some View {
        GeometryReader { geometry in
            let maxCapsuleHeight = max(96, geometry.size.height - 16)
            let rawItemHeight = (maxCapsuleHeight - capsuleVerticalPadding * 2) / CGFloat(max(1, letters.count))
            let itemHeight = min(15.5, max(10.5, rawItemHeight))
            let fontSize: CGFloat = itemHeight >= 14 ? 10.5 : (itemHeight >= 12 ? 9.5 : 8.5)
            let capsuleHeight = CGFloat(letters.count) * itemHeight + capsuleVerticalPadding * 2
            let capsuleTopY = max(0, geometry.size.height - capsuleHeight)

            VStack(spacing: 0) {
                ForEach(Array(letters.enumerated()), id: \.element) { _, letter in
                    let isSelected = tracker.activeLetter == letter
                    Text(letter)
                        .font(.system(size: fontSize, weight: isSelected ? .bold : .semibold, design: .rounded))
                        .foregroundStyle(isSelected ? Theme.accent : Color.primary.opacity(colorScheme == .dark ? 0.78 : 0.72))
                        .frame(width: capsuleWidth, height: itemHeight)
                        .scaleEffect(isSelected ? 1.18 : 1.0)
                }
            }
            .padding(.vertical, capsuleVerticalPadding)
            .frame(width: capsuleWidth)
            .compatGlass(interactive: true, in: Capsule())
            .modifier(AlphabetGlassShadow(isBubble: false))
            .frame(width: hitWidth, height: capsuleHeight, alignment: .trailing)
            .contentShape(Rectangle())
            .coordinateSpace(name: coordinateSpaceName)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpaceName))
                    .onChanged { value in
                        handleScrub(y: value.location.y, itemHeight: itemHeight)
                    }
                    .onEnded { _ in
                        activeIndex = nil
                        tracker.endScrubbing()
                    }
            )
            .frame(width: hitWidth, height: geometry.size.height, alignment: .bottomTrailing)
            .overlay(alignment: .topTrailing) {
                if tracker.isScrubbing, let letter = tracker.activeLetter, let index = activeIndex {
                    let letterCenterY = capsuleTopY
                        + capsuleVerticalPadding
                        + (CGFloat(index) + 0.5) * itemHeight
                    let clampedY = min(max(32, letterCenterY), max(32, geometry.size.height - 32))

                    Text(letter)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .compatGlass(in: Circle())
                        .modifier(AlphabetGlassShadow(isBubble: true))
                        .offset(x: -(hitWidth + 12), y: clampedY - 24)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 0.78).combined(with: .opacity))
                }
            }
        }
        .frame(width: hitWidth)
        .opacity(tracker.isVisible ? 1 : 0)
        .offset(x: tracker.isVisible ? 0 : 12)
        .allowsHitTesting(tracker.isVisible)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: tracker.isVisible)
        .animation(.easeOut(duration: 0.14), value: tracker.isScrubbing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("字母索引")
        .accessibilityIdentifier("alphabetIndexBar")
    }

    private func handleScrub(y: CGFloat, itemHeight: CGFloat) {
        guard !letters.isEmpty, itemHeight > 0 else { return }
        let raw = Int(floor((y - capsuleVerticalPadding) / itemHeight))
        let clamped = min(max(0, raw), letters.count - 1)
        let letter = letters[clamped]
        if activeIndex != clamped || tracker.activeLetter != letter {
            activeIndex = clamped
            #if os(iOS)
            if !tracker.isScrubbing {
                feedback.prepare()
            }
            feedback.selectionChanged()
            #endif
            tracker.beginScrubbing(letter: letter)
            onSelect(letter)
        }
    }
}

/// Native Liquid Glass on OS 26+ already provides its own subtle elevation;
/// adding a heavy drop shadow on top doubles it. Keep a whisper-soft shadow
/// only on legacy glass surfaces.
private struct AlphabetGlassShadow: ViewModifier {
    let isBubble: Bool
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
        } else {
            legacyShadow(content)
        }
        #else
        legacyShadow(content)
        #endif
    }

    private func legacyShadow(_ content: Content) -> some View {
        let dark = colorScheme == .dark
        let opacity: Double = isBubble ? (dark ? 0.14 : 0.06) : (dark ? 0.10 : 0.04)
        let radius: CGFloat = isBubble ? 5 : 3
        let y: CGFloat = isBubble ? 2 : 1
        return content.shadow(color: .black.opacity(opacity), radius: radius, y: y)
    }
}
