import SwiftUI

/// The What's new tour (WhatsNewPrompt has when it shows): a cream sheet up from the
/// bottom over the dimmed map, a page per change. Each page has a picture drawn over the
/// treasure map, "What's new" between gold sparkles, what changed, and Next (Done on the
/// last). ‹ goes back, Skip closes it, and so do a swipe down or a tap outside; swiping
/// sideways turns the page. With Reduce Motion nothing moves.
struct WhatsNewSheet: View {
    let tour: WhatsNewTour
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var page: Int
    /// Which side the page that's coming slides in from: 1 from the right, -1 from the left.
    @State private var direction: CGFloat = 1
    /// The sheet's slid up.
    @State private var isIn = false
    @State private var isLeaving = false
    @State private var dragY: CGFloat = 0
    /// Off screen until it's measured.
    @State private var panelHeight: CGFloat = 2_000
    /// The page that's showing has been turned to, rather than opened on.
    @State private var hasTurned = false

    init(tour: WhatsNewTour, startPage: Int = 0, onDismiss: @escaping () -> Void) {
        self.tour = tour
        self.onDismiss = onDismiss
        _page = State(initialValue: min(max(0, startPage), max(0, tour.pages.count - 1)))
    }

    private var isLast: Bool { page == tour.pages.count - 1 }

    var body: some View {
        ZStack(alignment: .bottom) {
            WhatsNewColours.veil
                .ignoresSafeArea()
                .opacity(isIn ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: isIn)
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            panel
                .frame(maxWidth: 500)
                .offset(y: panelOffset)
        }
        .opacity(isLeaving ? 0 : 1)
        .task {
            // A frame for the sheet to be measured, then up it comes.
            guard !reduceMotion else { isIn = true; return }
            try? await Task.sleep(for: .milliseconds(16))
            withAnimation(.timingCurve(0.2, 0.87, 0.31, 1.04, duration: 0.44)) { isIn = true }
        }
    }

    private var panelOffset: CGFloat {
        if isLeaving { return dragY + panelHeight * 0.25 }
        return isIn ? dragY : panelHeight + 60
    }

    private var panel: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(WhatsNewColours.grab)
                .frame(width: 39, height: 5)
                .padding(.top, 10)
                .accessibilityHidden(true)
            navigationRow
                .padding(.horizontal, -6)
                .padding(.bottom, 2)
            // With big text the middle scrolls, so Next or Done is always on screen.
            ViewThatFits(in: .vertical) {
                pageContent
                ScrollViewReader { scroll in
                    ScrollView { pageContent.id("top") }
                        .scrollBounceBehavior(.basedOnSize)
                        // Each page starts at its top.
                        .onChange(of: page) { scroll.scrollTo("top", anchor: .top) }
                }
            }
            Button {
                isLast ? close() : turn(to: page + 1)
            } label: {
                Text(isLast ? "Done" : "Next")
                    .font(.system(.title3, design: .rounded, weight: .bold))
            }
            .buttonStyle(StickerButtonStyle())
            .padding(.top, 10)
            if let url = tour.detailsUrl {
                Button {
                    openURL(url)
                } label: {
                    Text("Full release notes \(Image(systemName: "arrow.up.right"))")
                        .font(.system(.callout, design: .rounded, weight: .semibold))
                        .foregroundStyle(WhatsNewColours.link)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .padding(.bottom, -8)
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 12)
        .foregroundStyle(Color.ink)
        .background(alignment: .top) {
            UnevenRoundedRectangle(topLeadingRadius: 35, topTrailingRadius: 35, style: .continuous)
                .fill(Color.cream)
                .shadow(color: WhatsNewColours.panelShadow, radius: 15, y: 4)
                .ignoresSafeArea(edges: .bottom)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        .contentShape(.rect)
        .gesture(swipe)
        .sensoryFeedback(.selection, trigger: page)
        .environment(\.colorScheme, .light)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }

    /// The picture, the title and what changed.
    private var pageContent: some View {
        VStack(spacing: 0) {
            WhatsNewArtView(art: tour.pages[page].art, seed: UInt64(page + 1),
                            delayS: hasTurned ? 0.11 : 0.31, isAnimated: !reduceMotion)
                .id(page)
                .modifier(SlideIn(trigger: page, direction: direction, isOn: !reduceMotion))
            heading
                .padding(.top, 22)
                .padding(.bottom, 10)
            words
                .modifier(SlideIn(trigger: page, direction: direction, isOn: !reduceMotion))
        }
    }

    private var navigationRow: some View {
        HStack(spacing: 0) {
            Button { turn(to: page - 1) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .bold))
                    .frame(width: 44, height: 44, alignment: .leading)
                    .padding(.leading, 8)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Previous change")
            .opacity(page > 0 ? 1 : 0)
            .disabled(page == 0)
            .accessibilityHidden(page == 0)
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(page + 1) of \(tour.pages.count)")
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(WhatsNewColours.counter)
                .accessibilityLabel("Change \(page + 1) of \(tour.pages.count)")

            Button(action: close) {
                Text("Skip")
                    .font(.system(.callout, design: .rounded, weight: .semibold))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .opacity(isLast ? 0 : 1)
            .disabled(isLast)
            .accessibilityHidden(isLast)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .foregroundStyle(WhatsNewColours.link)
        .frame(height: 44)
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Flourish(isShown: isIn, isAnimated: !reduceMotion)
            Text("What’s new")
                .font(.system(.largeTitle, design: .rounded, weight: .black))
                .tracking(-1.4)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Flourish(isShown: isIn, isAnimated: !reduceMotion)
                .rotationEffect(.degrees(9))
                .scaleEffect(x: -1)
        }
    }

    /// Every page's words laid out underneath the one showing, so the box is always as tall
    /// as the longest and Next stays put.
    private var words: some View {
        ZStack(alignment: .top) {
            ForEach(Array(tour.pages.enumerated()), id: \.offset) { _, other in
                text(other.words).hidden().accessibilityHidden(true)
            }
            text(tour.pages[page].words)
        }
        .frame(maxWidth: .infinity, minHeight: 99, alignment: .top)
    }

    private func text(_ words: String) -> some View {
        Text(words)
            .font(.system(.body, design: .rounded))
            .lineSpacing(3.5)
            .foregroundStyle(WhatsNewColours.words)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { drag in
                let dx = drag.translation.width, dy = drag.translation.height
                guard !reduceMotion, !isLeaving, dy > abs(dx) else { return }
                dragY = dy
            }
            .onEnded { drag in
                let dx = drag.translation.width, dy = drag.translation.height
                if abs(dx) > abs(dy), abs(dx) > 35 {
                    turn(to: page + (dx < 0 ? 1 : -1))
                } else if dy > 44 {
                    close()
                    return
                }
                withAnimation(.snappy(duration: 0.2)) { dragY = 0 }
            }
    }

    private func turn(to index: Int) {
        guard tour.pages.indices.contains(index), !isLeaving else { return }
        direction = index < page ? -1 : 1
        hasTurned = true
        page = index
    }

    /// Slides down and fades, then it's gone and marked seen.
    private func close() {
        guard !isLeaving else { return }
        guard !reduceMotion else { onDismiss(); return }
        withAnimation(.easeIn(duration: 0.17)) { isLeaving = true }
        Task {
            try? await Task.sleep(for: .milliseconds(170))
            onDismiss()
        }
    }
}

/// The new page's picture and words slide in from the side they came from.
private struct SlideIn: ViewModifier {
    let trigger: Int
    let direction: CGFloat
    let isOn: Bool

    private struct Values {
        var x: CGFloat = 0
        var opacity: Double = 1
    }

    func body(content: Content) -> some View {
        if isOn {
            content.keyframeAnimator(initialValue: Values(), trigger: trigger) { content, values in
                content.offset(x: values.x).opacity(values.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.x) {
                    MoveKeyframe(direction * 32)
                    CubicKeyframe(0, duration: 0.24)
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.24)
                }
            }
        } else {
            content
        }
    }
}

/// Two gold sparkles beside the title, a big one and a small one, which pop in as the
/// sheet comes up.
private struct Flourish: View {
    let isShown: Bool
    let isAnimated: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            star(width: 24).offset(y: 8.6)
            star(width: 13).offset(x: 21, y: -2.7)
        }
        .frame(width: 35, height: 34, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private func star(width: CGFloat) -> some View {
        ZStack {
            SparkleStar().fill(WhatsNewColours.gold)
            SparkleStar().stroke(WhatsNewColours.goldEdge, style: StrokeStyle(lineWidth: 1.5 * width / 32, lineJoin: .round))
        }
        .frame(width: width, height: width * 36 / 32)
        .scaleEffect(isShown ? 1 : 0.2)
        .opacity(isShown ? 1 : 0)
        .animation(isAnimated ? .spring(duration: 0.42, bounce: 0.5).delay(0.26) : nil, value: isShown)
    }
}

/// A four-pointed sparkle with curved sides, drawn in a 32 by 36 box.
struct SparkleStar: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 16, y: 1))
        path.addQuadCurve(to: CGPoint(x: 31, y: 18), control: CGPoint(x: 18, y: 15))
        path.addQuadCurve(to: CGPoint(x: 16, y: 35), control: CGPoint(x: 18, y: 20))
        path.addQuadCurve(to: CGPoint(x: 1, y: 18), control: CGPoint(x: 14, y: 21))
        path.addQuadCurve(to: CGPoint(x: 16, y: 1), control: CGPoint(x: 14, y: 15))
        path.closeSubpath()
        return path.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 32, y: rect.height / 36))
    }
}

enum WhatsNewColours {
    static let veil = Color(red: 17 / 255, green: 24 / 255, blue: 25 / 255).opacity(0.46)
    static let grab = Color(red: 0.839, green: 0.792, blue: 0.733)
    /// Skip, ‹ and the release notes link: a deeper burnt orange that reads on cream.
    static let link = Color(red: 0.631, green: 0.235, blue: 0.153)
    static let counter = Color(red: 0.439, green: 0.361, blue: 0.294)
    static let words = Color(red: 0.4, green: 0.337, blue: 0.286)
    static let gold = Color(red: 1, green: 0.765, blue: 0.267)
    static let goldEdge = Color(red: 0.796, green: 0.471, blue: 0.133)
    static let panelShadow = Color(red: 0.08, green: 0.063, blue: 0.024).opacity(0.26)
}
