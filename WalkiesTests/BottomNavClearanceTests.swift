import SwiftUI
import Testing
import UIKit
@testable import Walkies

/// Every scrollable tab page (and pushed walk detail) clears the floating tab bar and its
/// raised orange hex when scrolled to the bottom.
@Suite(.serialized)
@MainActor
struct BottomNavClearanceTests {
    @Test func scrollableTabsClearFloatingTabBar() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first else {
            Issue.record("No host window available")
            return
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("WalkiesBottomNavTest-\(UUID().uuidString)")
        let store = Store(root: tempDir)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let account = Account()
        let sync = SyncEngine(model: model, account: account)
        let navigation = AppNavigation()

        let host = UIHostingController(
            rootView: ContentView(navigation: navigation)
                .environment(model)
                .environment(account)
                .environment(sync)
                .environment(ReviewPrompt(defaults: UserDefaults(suiteName: "BottomNavClearanceTests")!))
                .environment(WhatsNewPrompt(defaults: UserDefaults(suiteName: "BottomNavClearanceTests")!) { _ in nil })
        )
        let previousRoot = window.rootViewController
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = previousRoot
            try? FileManager.default.removeItem(at: tempDir)
        }

        let expectedDockTopFromBottom = dockTopFromBottom(for: window)
        let tabs: [(AppNavigation.Tab, String)] = [
            (.secrets, "Secrets"),
            (.progress, "Progress"),
            (.walks, "Walks"),
            (.settings, "Settings"),
        ]

        for (tab, name) in tabs {
            navigation.tab = tab
            await settleLayout(of: host.view)

            let scrollViews = verticalScrollViews(in: host.view, window: window)
            #expect(!scrollViews.isEmpty, "Expected a vertical scroll view on \(name)")

            for scrollView in scrollViews {
                let clearance = effectiveBottomClearance(of: scrollView, in: window)
                #expect(
                    clearance >= expectedDockTopFromBottom,
                    "\(name) only clears \(clearance) pt from screen bottom, but the dock reaches \(expectedDockTopFromBottom) pt"
                )
            }
        }
    }

    @Test func walkDetailClearsFloatingTabBar() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first else {
            Issue.record("No host window available")
            return
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("WalkiesWalkDetailNavTest-\(UUID().uuidString)")
        let store = Store(root: tempDir)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let navigation = AppNavigation()
        let walk = Walk(
            startedAt: Date().addingTimeInterval(-1800),
            endedAt: Date(),
            points: [],
            steps: 3100,
            distance: 2400,
            newTiles: 12,
            automatic: false
        )

        let expectedDockTopFromBottom = dockTopFromBottom(for: window)
        let room = max(0, expectedDockTopFromBottom + 8 - window.safeAreaInsets.bottom)

        let host = UIHostingController(
            rootView: NavigationStack {
                WalkDetailView(walk: walk)
            }
            .environment(\.tabBarClearance, room)
            .environment(model)
            .environment(navigation)
        )
        let previousRoot = window.rootViewController
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = previousRoot
            try? FileManager.default.removeItem(at: tempDir)
        }

        await settleLayout(of: host.view)

        let scrollViews = verticalScrollViews(in: host.view, window: window)
        #expect(!scrollViews.isEmpty, "Expected a vertical scroll view on WalkDetailView")

        for scrollView in scrollViews {
            let clearance = effectiveBottomClearance(of: scrollView, in: window)
            #expect(clearance >= expectedDockTopFromBottom)
        }
    }

    private func dockTopFromBottom(for window: UIWindow) -> CGFloat {
        let bottom = window.safeAreaInsets.bottom
        let gap: CGFloat = bottom > 0 ? max(12, bottom - 8) : 12
        return gap + FloatingTabBar.height
    }

    private func effectiveBottomClearance(of scrollView: UIScrollView, in window: UIWindow) -> CGFloat {
        let frameInWindow = scrollView.convert(scrollView.bounds, to: window)
        return (window.bounds.height - frameInWindow.maxY) + scrollView.adjustedContentInset.bottom
    }

    private func settleLayout(of view: UIView) async {
        for _ in 0..<5 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    private func verticalScrollViews(in root: UIView, window: UIWindow) -> [UIScrollView] {
        var result: [UIScrollView] = []
        if let scrollView = root as? UIScrollView,
           !scrollView.isHidden,
           scrollView.alpha > 0.01,
           scrollView.convert(scrollView.bounds, to: window).height > 200 {
            result.append(scrollView)
        }
        for subview in root.subviews {
            result.append(contentsOf: verticalScrollViews(in: subview, window: window))
        }
        return result
    }
}
