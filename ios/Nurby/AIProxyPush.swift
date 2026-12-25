import Observation
import UIKit
import UserNotifications

/// Intelligram's notifications (intelligram/docs/APP_INTEGRATION.md, "Notifications"): the server pushes when a
/// background request finished and the app didn't acknowledge it. This registers the device, asks for
/// permission the first time a message goes out through Intelligram, and routes what arrives: a tap opens the
/// chat (`opened`, watched by `RootView`), a delivery in the background saves the reply into the chat's file.
/// The Mac app is signed ad hoc and can't have push, so it never registers.
@MainActor @Observable
final class AIProxyPush: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AIProxyPush()

    /// What a notification says it is about: the chat (`aiproxy.ref`) and the job.
    struct Target: Equatable, Sendable {
        let ref: String
        var job: String?

        init?(_ userInfo: [AnyHashable: Any]) {
            guard let info = userInfo["aiproxy"] as? [String: Any] else { return nil }
            ref = info["ref"] as? String ?? ""
            job = info["job"] as? String
            if ref.isEmpty && job == nil { return nil }
        }
    }

    /// The notification the user tapped, until `RootView` has opened its chat.
    var opened: Target?
    /// Counts notifications that came while the app is in front: `RootView` looks for pending replies.
    private(set) var arrivals = 0
    /// The app's agent, once the window is up.
    @ObservationIgnored weak var agent: AgentSession? { didSet { agent?.deviceToken = token } }
    @ObservationIgnored private var token: String?

    /// Unit tests run inside the app: they never register or ask.
    private static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// At launch: tokens change, so Apple is asked for one every time (no permission is needed for that).
    func start() {
        UNUserNotificationCenter.current().delegate = self
        #if !targetEnvironment(macCatalyst)
        if !Self.testing { UIApplication.shared.registerForRemoteNotifications() }
        #endif
    }

    /// Asks to allow notifications, the first time a message is sent through Intelligram.
    func askPermission() {
        #if !targetEnvironment(macCatalyst)
        guard !Self.testing else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            UIApplication.shared.registerForRemoteNotifications()
        }
        #endif
    }

    func registered(_ deviceToken: Data) {
        token = AIProxy.hex(deviceToken)
        agent?.deviceToken = token
    }

    /// A push was delivered to the app itself (`content-available`). In front, the open window picks the
    /// reply up; in the background, the reply is fetched and saved into its chat.
    func received(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let target = Target(userInfo), let job = target.job else { return .noData }
        if UIApplication.shared.applicationState == .active {
            arrivals += 1
            return .noData
        }
        // The chat's turn is still in memory (the app was only suspended): it reads the reply itself when the
        // app is in front again.
        if let agent, agent.busy, agent.chatID.uuidString == target.ref { return .noData }
        guard await AgentSession.storeReply(job: job) else { return .noData }
        if let id = UUID(uuidString: target.ref) { agent?.reload(chat: id) }
        return .newData
    }

    // MARK: UNUserNotificationCenterDelegate

    /// In front: no banner for the chat whose turn is running here (its reply is already on screen).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let target = Target(notification.request.content.userInfo)
        return await MainActor.run {
            guard let target else { return [.banner, .list, .sound] }
            if let agent = self.agent, agent.busy, agent.chatID.uuidString == target.ref { return [] }
            return [.banner, .list, .sound]
        }
    }

    /// Tapped: open the chat it is about.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let target = Target(response.notification.request.content.userInfo), !target.ref.isEmpty else { return }
        await MainActor.run { self.opened = target }
    }
}

/// UIKit's side of the app: the device token and pushes that arrive for the app itself.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AIProxyPush.shared.start()
        #if targetEnvironment(macCatalyst)
        Updater.shared.start()
        Self.noAutomaticTabs()
        #endif
        return true
    }

    #if targetEnvironment(macCatalyst)
    /// Nurby's windows (Settings, each design and drawing) open as windows, never as tabs of the one in
    /// front, whatever System Settings › Desktop & Dock › "Prefer tabs when opening documents" says (its
    /// default puts every new window in a tab in full screen). Catalyst has no API for it: AppKit's
    /// `NSWindow.allowsAutomaticWindowTabbing = false`, called through the runtime.
    private static func noAutomaticTabs() {
        guard let cls = NSClassFromString("NSWindow") else { return }
        let sel = NSSelectorFromString("setAllowsAutomaticWindowTabbing:")
        guard let method = class_getClassMethod(cls, sel) else { return }
        typealias Setter = @convention(c) (AnyClass, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(cls, sel, false)
    }
    #endif

    #if targetEnvironment(macCatalyst)
    func applicationWillTerminate(_ application: UIApplication) {
        Updater.shared.installOnQuit()
    }
    #endif

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AIProxyPush.shared.registered(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // No token (no network yet, or a build without the push entitlement): replies still arrive in the app.
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await AIProxyPush.shared.received(userInfo)
    }
}
