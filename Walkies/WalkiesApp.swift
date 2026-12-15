import ChefKit
import SwiftUI
import UIKit
import UserNotifications

/// Owns the model, so it exists even when iOS relaunches the app in the background
/// for always-on tracking and no window ever appears. That can be before the phone's
/// first unlock since it started, when saved files and the Keychain can't be read yet,
/// so they wait for it.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private lazy var startup: AppStartup = AppStartup(
        savedDataReadable: { FirstUnlock.happened() },
        openFence: { [weak self] in self?.model.tracker.openFence() },
        observeUnlock: { callback in
            let observer = NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { callback() } }
            return { NotificationCenter.default.removeObserver(observer) }
        },
        loadSaved: { [weak self] in
            guard let self else { return }
            self.account.loadSession()
            self.model.loadSaved()
            self.sync.reload()
        },
        start: { [weak self] in self?.start() }
    )
    lazy var model: AppModel = {
        #if DEBUG
        // App Store screenshots: a made-up explorer, never the saved data.
        if ScreenshotMode.isOn { return AppModel(store: ScreenshotMode.makeStore(), servicesEnabled: false, alwaysOn: false) }
        #endif
        return AppModel(waitForUnlock: startup.waitForUnlock)
    }()
    lazy var account = Account(waitForUnlock: startup.waitForUnlock)
    lazy var sync = SyncEngine(model: model, account: account)
    /// When to ask for an App Store rating, and the review card on the map.
    lazy var reviewPrompt: ReviewPrompt = {
        let prompt = ReviewPrompt()
        #if DEBUG
        // For screenshots: `-forceReviewCard`, or `-WalkiesScreen review`.
        prompt.forceCard = LaunchArguments.has("-forceReviewCard") || ScreenshotMode.screen == .review
        #endif
        return prompt
    }()

    /// The What's new tour, and when it comes up.
    lazy var whatsNew: WhatsNewPrompt = {
        let account = account
        let prompt = WhatsNewPrompt { sinceMs in
            // Public on the server, so it answers signed out too.
            let client = await account.client() ?? ConvexClient()
            return try? await client.query("chef:whatsNew", ["since": sinceMs]) as [ChefShippedRequest]
        }
        #if DEBUG
        // For screenshots: `-forceWhatsNew`, `-whatsNewPage 3`, `-fakeChefShipped`.
        prompt.isForced = LaunchArguments.has("-forceWhatsNew")
        prompt.startPage = max(0, (LaunchArguments.value(after: "-whatsNewPage").flatMap(Int.init) ?? 1) - 1)
        prompt.hasFakeChefRequest = LaunchArguments.has("-fakeChefShipped")
        prompt.isAutomaticOff = ScreenshotMode.isOn
        #endif
        return prompt
    }()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // First, so a crash anywhere in launch is reported. Does nothing outside Release on a phone.
        CrashReporting.start()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        TrackerTrace.write("launch build=\(build) background=\(application.applicationState == .background) "
            + "locationOption=\(launchOptions?[.location] != nil) waitingForUnlock=\(startup.waitForUnlock) "
            + "backgroundRefresh=\(application.backgroundRefreshStatus == .available)")
        // Before this returns, or the tap that launched the app is never delivered.
        UNUserNotificationCenter.current().delegate = self
        model.makePlaceClient = { [weak account] in await account?.client() }
        model.requestSync = { [weak self] in self?.sync.schedule() }
        // Chef (Seth's feedback board): opened from Settings rather than floating over the map.
        // Walkies' own What's new tour shows Chef's shipped requests, so there's one popup, not two.
        ChefKit.showsWhatsNew = false
        ChefKit.install(client: ChefConnection(account: account))
        ChefKit.isHidden = true
        startup.launch()
        return true
    }

    /// A notification's been tapped.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let target = NotificationTarget(userInfo: response.notification.request.content.userInfo) {
            model.notificationTarget = target
        }
        completionHandler()
    }

    /// iOS hides a notification for the app that's open, which would lose one you're meant
    /// to act on. The rest stay hidden, since the app shows those its own way.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let actionable = NotificationTarget(userInfo: notification.request.content.userInfo) != nil
        completionHandler(actionable ? [.banner, .list, .sound] : [])
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushTokens.save(deviceToken)
        sync.schedule()
    }

    private func start() {
        // Saved settings can be read by now. Before setup's done, this is a fresh install.
        whatsNew.noteLaunch(isSetupDone: UserDefaults.standard.bool(forKey: "setupDone"))
        // For pushes when a suburb's secrets are ready. Needs no prompt; whether they show is
        // the notification permission setup already asks for. Sync hands the token over.
        UIApplication.shared.registerForRemoteNotifications()
        model.refreshNeighbours()
        TrackerTrace.write("resume alwaysOn=\(model.alwaysOn)")
        model.resumeAlwaysOn()
        sync.schedule()
        #if DEBUG
        if ScreenshotMode.isOn {
            Task {
                await model.waitForHistory()
                model.showSample(at: ScreenshotMode.location, recap: ScreenshotMode.screen == .recap)
            }
        }
        #endif
    }
}

@main
struct WalkiesApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// `-skipSignIn` on a simulator debug build goes straight in, for checking screens
    /// without an Apple or Google account. Nothing syncs. Screenshot mode does too.
    private static var skipSignIn: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("-skipSignIn") || ScreenshotMode.isOn
        #else
        false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if !delegate.account.isSignedIn && !Self.skipSignIn {
                    SignInView {
                        delegate.sync.schedule()
                        delegate.model.refreshNeighbours()
                        ChefKit.retryPending()
                    }
                } else if !delegate.model.setupDone {
                    SetupView()
                } else {
                    ContentView()
                }
            }
            // The cream-paper look is a light design, so the app stays light.
            .onOpenURL { url in
                // Safari finishing a sign-in that iOS wouldn't open in the sheet.
                if SignInSheet.browserReturned(url) { return }
                delegate.model.openTeamURL(url)
            }
            .onChange(of: scenePhase) { _, phase in SignInSheet.scenePhaseChanged(to: phase) }
            .preferredColorScheme(.light)
            .tint(Color.burnt)
            .environment(delegate.model)
            .environment(delegate.account)
            .environment(delegate.sync)
            .environment(delegate.reviewPrompt)
            .environment(delegate.whatsNew)
        }
    }
}
