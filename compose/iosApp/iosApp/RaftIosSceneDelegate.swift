import Foundation
import SafariServices
import shared
import SwiftUI
import UIKit
import FoundationModels
import Speech
import AVFoundation
import CoreMotion
import AuthenticationServices
import CryptoKit
import WidgetKit

// task #471: scene plumbing for iPad multi-window.
//
// Declared via UIApplicationSceneManifest in Info.plist (class name
// `$(PRODUCT_MODULE_NAME).RaftIosSceneDelegate`). One instance exists per
// UISceneSession; each registers its RaftIosShellContext in
// RaftIosShellWindowRegistry so ContentView and the contract can resolve the
// owning shell identity. With a single scene the context stays
// "legacy-app-shell" — identical to the pre-scene behavior.
//
// Because the manifest names a custom scene delegate, SwiftUI no longer creates
// the window for `WindowGroup` — willConnectTo installs the UIHostingController
// itself.
/// Root SwiftUI view of every window (scene delegate and the App's WindowGroup alike). In Debug QA
/// launches it holds ContentView back until the QA session bootstrap has persisted the session
/// (docs/qa-acceptance/session-bootstrap.md); everywhere else it is ContentView.
struct RaftIosRootView: View {
    var body: some View {
        #if RAFT_QA_SESSION_BOOTSTRAP
        RaftIosQaSessionBootstrapGateView { ContentView() }
        #else
        ContentView()
        #endif
    }
}

final class RaftIosSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var toastOverlayHost: RaftIosToastOverlayHost?

    /// Shell identity resolved for this scene. ContentView reaches it through
    /// the registry keyed by session.persistentIdentifier.
    let shellContext = RaftIosShellContext()

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        if let activity = connectionOptions.userActivities.first(where: {
            $0.activityType == RaftIosShellWindowContract.shellUserActivityType
        }), let context = RaftIosShellWindowContract.context(from: activity) {
            shellContext.apply(context)
            RaftIosDiagnosticsRecord(
                "info",
                "RaftIosShellWindow",
                "scene_identity_resolved source=user_activity shell=\(context.shellInstanceId)"
            )
        }
        RaftIosShellWindowRegistry.register(session: session, context: shellContext)

        // With a custom scene delegate the App's WindowGroup is inert; the
        // delegate owns window creation.
        if let windowScene = scene as? UIWindowScene {
            let window = RaftIosWindow(windowScene: windowScene)
            // Register this scene's single window-level toast overlay BEFORE installing ContentView
            // so the root RaftPageViewController binds to it on Frame 0 instead of mounting a
            // per-page toast host (#proj-mobile:#351).
            let toastHost = RaftIosToastOverlayHost(windowScene: windowScene, mainWindow: window)
            self.toastOverlayHost = toastHost
            RaftIosToastOverlayRegistry.register(scene: windowScene, host: toastHost)
            // The OS style of this scene before anything resolves the canvas: a scene that
            // (re)connects into a running process (iPad multi-window, a scene reconnected after
            // it was discarded) must not inherit a stale report (RaftIosAppearanceHost).
            RaftIosAppearanceHost.reportSystemStyle(of: windowScene)
            window.rootViewController = UIHostingController(rootView: RaftIosRootView())
            // Settings > Appearance > Theme: an explicit Light/Dark choice overrides the OS
            // style for the whole window (keyboards, system menus, the native tab bar);
            // System leaves it unspecified. The canvas behind the first frame avoids a white
            // flash in dark mode (and a dark one in light mode): it is resolved from the
            // window's trait, so it follows the OS style under System.
            window.backgroundColor = RaftIosAppearanceHost.canvasColor
            window.overrideUserInterfaceStyle = UIUserInterfaceStyle(
                rawValue: Int(RaftAppAppearanceRuntime.shared.hostStyleCode)
            ) ?? .unspecified
            self.window = window
            RaftIosAppearanceHost.attach()
            window.makeKeyAndVisible()
        }
        RaftIosFrameMetricsHost.install()

        // Product analytics: a launch for a URL or a link is not a plain launcher open.
        if !connectionOptions.urlContexts.isEmpty || connectionOptions.userActivities.contains(where: {
            $0.activityType != RaftIosShellWindowContract.shellUserActivityType
        }) {
            RaftIosProductEventsHost.shared.noteOtherLaunch()
        }
        for context in connectionOptions.urlContexts {
            RaftIosOpenURL.accept(
                context.url,
                shellInstanceId: shellInstanceId(for: scene),
                source: "scene_connect"
            )
        }
        if let response = connectionOptions.notificationResponse {
            let content = response.notification.request.content
            RaftIosPushHost.acceptSystemNotificationOpen(
                userInfo: content.userInfo,
                categoryIdentifier: content.categoryIdentifier,
                shellInstanceId: shellInstanceId(for: scene),
                source: "scene_connect",
                notificationDate: response.notification.date,
                tappedIdentifier: response.notification.request.identifier
            )
        }
        // Cold launch from a Universal Link (a Raft message link).
        for activity in connectionOptions.userActivities
        where activity.activityType == NSUserActivityTypeBrowsingWeb {
            acceptBrowsingWebActivity(activity, source: "scene_connect")
        }
        if let shortcutItem = connectionOptions.shortcutItem {
            RaftIosDesktopShortcutHost.acceptShortcutItem(
                shortcutItem,
                shellInstanceId: shellInstanceId(for: scene),
                source: "scene_connect"
            )
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            RaftIosOpenURL.accept(
                context.url,
                shellInstanceId: shellInstanceId(for: scene),
                source: "scene_open_url"
            )
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        toastOverlayHost?.sceneDidBecomeActive()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        toastOverlayHost?.sceneWillResignActive()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        // Before the first foreground frame: UIKit flips the trait to the other style while the
        // app goes to the background (it snapshots both appearances), and a page that composed
        // then reported it to the process-wide theme. Re-read the real OS style so app tokens
        // and native canvases do not show the other mode until the page composes again.
        if let windowScene = scene as? UIWindowScene {
            RaftIosAppearanceHost.reportSystemStyle(of: windowScene)
        }
        toastOverlayHost?.sceneWillEnterForeground()
        RaftIosExternalShareLaunch.resumePendingIfNeeded(
            shellInstanceId: shellInstanceId(for: scene)
        )
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        toastOverlayHost?.sceneDidEnterBackground()
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        if userActivity.activityType == NSUserActivityTypeBrowsingWeb {
            acceptBrowsingWebActivity(userActivity, source: "scene_continue")
            return
        }
        guard let context = RaftIosShellWindowContract.context(from: userActivity) else {
            return
        }
        shellContext.apply(context)
        RaftIosDiagnosticsRecord(
            "info",
            "RaftIosShellWindow",
            "scene_identity_updated source=continue_activity shell=\(context.shellInstanceId)"
        )
    }

    /// #proj-mobile #26: a Universal Link on app.raft.build / open.raft.build (or the Developer
    /// environment's web host). The shared inbox keeps a message link until the app shell has a
    /// ready session (through sign-in), then opens it through the same window navigation queue as
    /// a notification tap. Anything else the AASA routed here goes back to the web, in an in-app
    /// Safari view: `UIApplication.open` on our own Universal Link could route it straight back.
    private func acceptBrowsingWebActivity(_ activity: NSUserActivity, source: String) {
        guard let url = activity.webpageURL else { return }
        if RaftIosMessageLinkOpen.accept(url.absoluteString, source: "ios_\(source)") {
            RaftIosDiagnosticsRecord("info", "RaftMessageLink", "universal_link_accepted source=\(source)")
            return
        }
        RaftIosDiagnosticsRecord("info", "RaftMessageLink", "universal_link_not_claimed source=\(source)")
        guard url.scheme == "https" else { return }
        // The sign-up email of an account created in this app's web sign-in, naming the request
        // the app is still waiting for: reopen it in a new web sign-in sheet (replacing the one
        // left on "check your email"; the pending request survives). It shares that sheet's
        // browser session, so the web verifies, finishes the pending sign-in and calls back here;
        // the default browser would have no session and ask to sign in again. Any other request
        // (a Raft Desktop sign-up, an expired one) goes to in-app Safari below.
        if RaftMessageLinkIngress.shared.resumesPendingAppLogin(url: url.absoluteString, configuredWebUrl: nil) {
            DispatchQueue.main.async { [weak self] in
                RaftIosMobileOAuthHost.shared.openAppLogin(url: url.absoluteString, presentingWindow: self?.window) { result in
                    let started = (result["status"] as? String) == "started"
                    RaftIosDiagnosticsRecord("info", "SlockIosAppLogin", "verification_link_resume source=\(source) started=\(started)")
                    if !started { self?.presentInAppSafari(url) }
                }
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.presentInAppSafari(url)
        }
    }

    private func presentInAppSafari(_ url: URL) {
        guard let root = window?.rootViewController else { return }
        var presenter = root
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        presenter.present(SFSafariViewController(url: url), animated: true)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        RaftIosDesktopShortcutHost.acceptShortcutItem(
            shortcutItem,
            shellInstanceId: shellInstanceId(for: windowScene),
            source: "scene_perform_action"
        )
        completionHandler(true)
    }

    /// task #483: shell owning this scene, resolved live from the registry so a
    /// `scene(_:continue:)` retarget is honored; `shellContext` is the fallback.
    private func shellInstanceId(for scene: UIScene) -> String {
        RaftIosShellWindowRegistry.context(forSessionId: scene.session.persistentIdentifier)?
            .shellInstanceId ?? shellContext.shellInstanceId
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        RaftIosDisplayLinkJankTracker.noteWindowDisconnected()
        RaftIosToastOverlayRegistry.unregister(session: scene.session)
        toastOverlayHost = nil
        let context = RaftIosShellWindowRegistry.unregister(session: scene.session)
        guard let shellInstanceId = context?.shellInstanceId,
              shellInstanceId != RaftIosShellWindowContract.legacyShellInstanceId else {
            return
        }
        // Only document shells get their shared-store scope released; the legacy
        // shell scope is process-wide and stays alive across scene drops.
        RaftShellStoreLaunchKt.releaseRaftShellStoreScope(
            shellInstanceId: shellInstanceId,
            serverId: context?.serverId
        )
        RaftIosDiagnosticsRecord(
            "info",
            "RaftIosShellWindow",
            "scene_released shell=\(shellInstanceId)"
        )
    }
}

/// Installs `RaftIosDisplayLinkJankTracker` once with both local JSONL diagnostics logging and
/// ScopeDB frame-metrics trace reporting (`mobile.frames.{scroll,resume,nav_transition}`) via
/// `RaftIosHostHooks`, keeping the tracker itself decoupled from `import shared`.
enum RaftIosFrameMetricsHost {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        // The DS node counters go with the performance trace (Android: the trace ring): off, each
        // DS modifier element pays one flag read and no `ds_nodes` / `ds_node` line is logged.
        var dsNodeCounterLines: RaftIosDisplayLinkJankTracker.DsNodeCounterLinesProvider?
        if RaftIosPerformanceTraceSwitch.isEnabled() {
            RaftIosHostHooks.shared.enableDsNodeCounters()
            dsNodeCounterLines = { routeLeft in
                RaftIosHostHooks.shared.dsNodeCounterLines(route: routeLeft)
            }
        }
        RaftIosDisplayLinkJankTracker.install(
            logSink: { level, tag, message in
                RaftIosDiagnosticsRecord(level, tag, message)
            },
            traceSink: RaftIosFrameMetricsTraceSink(
                reportScroll: { payload in
                    RaftIosHostHooks.shared.reportScrollFrameTrace(
                        page: payload.page,
                        list: payload.list,
                        reason: payload.reason,
                        firstFrameMs: payload.firstFrameMs,
                        durationMs: payload.durationMs,
                        frames: Int32(clamping: payload.frames),
                        jankFrames: Int32(clamping: payload.jankFrames),
                        longestFrameMs: payload.longestFrameMs,
                        p95FrameMs: payload.p95FrameMs,
                        frameIntervalNanos: payload.frameIntervalNanos,
                        endFrameIntervalNanos: payload.endFrameIntervalNanos,
                        skippedSessions: Int32(clamping: payload.skippedSessions),
                        skippedJankFrames: Int32(clamping: payload.skippedJankFrames),
                        skippedLongestFrameMs: payload.skippedLongestFrameMs,
                        deviceModel: payload.deviceModel,
                        osVersion: payload.osVersion
                    )
                },
                reportScrollSkippedFlush: { payload in
                    RaftIosHostHooks.shared.reportScrollSkippedFlushFrameTrace(
                        page: payload.page,
                        list: payload.list,
                        skippedSessions: Int32(clamping: payload.skippedSessions),
                        skippedJankFrames: Int32(clamping: payload.skippedJankFrames),
                        skippedLongestFrameMs: payload.skippedLongestFrameMs,
                        deviceModel: payload.deviceModel,
                        osVersion: payload.osVersion
                    )
                },
                reportResume: { payload in
                    RaftIosHostHooks.shared.reportResumeFrameTrace(
                        page: payload.page,
                        reason: payload.reason,
                        backgroundMs: payload.backgroundMs,
                        startToResumeMs: payload.startToResumeMs,
                        firstFrameMs: payload.firstFrameMs,
                        windowMs: payload.windowMs,
                        frames: Int32(clamping: payload.frames),
                        jankFrames: Int32(clamping: payload.jankFrames),
                        blockedMs: payload.blockedMs,
                        longestFrameMs: payload.longestFrameMs,
                        frameIntervalNanos: payload.frameIntervalNanos,
                        deviceModel: payload.deviceModel,
                        osVersion: payload.osVersion
                    )
                },
                reportNavTransition: { payload in
                    RaftIosHostHooks.shared.reportNavTransitionFrameTrace(
                        navKind: payload.navKind,
                        outcome: payload.outcome,
                        fromPage: payload.fromPage,
                        toPage: payload.toPage,
                        firstFrameMs: payload.firstFrameMs,
                        durationMs: payload.durationMs,
                        frames: Int32(clamping: payload.frames),
                        jankFrames: Int32(clamping: payload.jankFrames),
                        longestFrameMs: payload.longestFrameMs,
                        p95FrameMs: payload.p95FrameMs,
                        frameIntervalNanos: payload.frameIntervalNanos,
                        endFrameIntervalNanos: payload.endFrameIntervalNanos,
                        deviceModel: payload.deviceModel,
                        osVersion: payload.osVersion,
                        fromSurface: payload.fromSurface,
                        toSurface: payload.toSurface
                    )
                }
            ),
            dsNodeCounterLines: dsNodeCounterLines
        )
        RaftIosHostHooks.shared.installScrollFrameSignalSink { list, scrolling in
            RaftIosDisplayLinkJankTracker.noteScrollChanged(list: list, scrolling: scrolling.boolValue)
        }
    }
}

/// Applies the app theme choice (`RaftAppAppearanceRuntime`) to every app-owned window.
enum RaftIosAppearanceHost {
    static func attach() {
        RaftAppAppearanceRuntime.shared.setHostListener { code in
            let style = UIUserInterfaceStyle(rawValue: Int(truncating: code)) ?? .unspecified
            // While an explicit Light/Dark override was active on the window, Compose's
            // `isSystemInDarkTheme()` observed the overridden window trait rather than the OS
            // trait. Refresh the true OS dark state from `UIWindowScene.screen.traitCollection`
            // (never affected by `window.overrideUserInterfaceStyle`) before resolving `canvasArgb`
            // so switching Dark -> System immediately restores the real System canvas color.
            if style == .unspecified,
               let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first {
                reportSystemStyle(of: windowScene)
            }
            let canvas = canvasColor
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                RaftIosAppearanceWindowPolicy.applyAppearance(
                    style: style,
                    canvas: canvas,
                    to: windowScene.windows
                )
            }
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    /// Reports the OS light/dark style of `windowScene` to the process-wide theme. Read from the
    /// screen's traits: never affected by `window.overrideUserInterfaceStyle`, nor by the
    /// window trait flips UIKit makes to snapshot the other appearance in the background.
    static func reportSystemStyle(of windowScene: UIWindowScene) {
        let style = windowScene.screen.traitCollection.userInterfaceStyle
        guard style != .unspecified else { return }
        _ = RaftAppAppearanceRuntime.shared.onSystemDarkChanged(dark: style == .dark)
    }

    /// The app canvas (`layer-canvas` of the current server theme) resolved from the trait
    /// collection it is drawn in: the OS style under System, the window override under an
    /// explicit Light/Dark choice. A fixed colour kept whatever mode was current when it was
    /// set, so a window or page container could show the other mode's canvas until Compose
    /// repainted it (a dark flash on resume on a light-mode iPad under System).
    static var canvasColor: UIColor {
        let runtime = RaftAppAppearanceRuntime.shared
        return RaftIosAppearanceWindowPolicy.traitResolvedCanvas(
            light: { UIColor(raftArgb: runtime.canvasArgbFor(dark: false)) },
            dark: { UIColor(raftArgb: runtime.canvasArgbFor(dark: true)) },
            unspecifiedIsDark: { runtime.isDark }
        )
    }

    /// Posted after every theme choice is applied to the windows.
    static let didChangeNotification = Notification.Name("RaftIosAppearanceDidChange")

    /// The app's explicit Light/Dark choice, or `.unspecified` to follow the system.
    static var currentStyle: UIUserInterfaceStyle {
        UIUserInterfaceStyle(rawValue: Int(RaftAppAppearanceRuntime.shared.hostStyleCode)) ?? .unspecified
    }
}

extension UIColor {
    /// `0xAARRGGBB` as produced by Compose `Color.toArgb()`.
    convenience init(raftArgb argb: Int32) {
        let value = UInt32(bitPattern: argb)
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: CGFloat((value >> 24) & 0xFF) / 255.0
        )
    }
}

/// Self-build: a message link (a notification, a Universal Link, a `raft://` link) opens from the
/// app shell. A shell covered by other pages does not recompose, so it took the link only once
/// they closed, when the user pressed Back, and the app then jumped to it; the pages close first.
enum RaftIosMessageLinkOpen {
    static func accept(_ url: String, source: String) -> Bool {
        let accepted = RaftMessageLinkIngress.shared.accept(url: url, source: source, configuredWebUrl: nil)
        if accepted { DispatchQueue.main.async(execute: popToShell) }
        return accepted
    }

    private static func popToShell() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                guard let navigation = navigationController(in: window.rootViewController) else { continue }
                navigation.presentedViewController?.dismiss(animated: false)
                if navigation.viewControllers.count > 1 {
                    RaftIosDiagnosticsRecord("info", "RaftMessageLink", "message_link_pop_to_shell pages=\(navigation.viewControllers.count - 1)")
                    navigation.popToRootViewController(animated: false)
                }
            }
        }
    }

    private static func navigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let navigation = controller as? UINavigationController { return navigation }
        for child in controller.children {
            if let found = navigationController(in: child) { return found }
        }
        return nil
    }
}

/// A URL opened into the app (`raft://…`): a sign-in callback, else a Raft Desktop message link
/// (`raft:///s/{slug}/channel/{cid}?msg={mid}`), which the shared ingress turns into the Developer
/// environment's web link and queues like a Universal Link. Anything else is ignored, as before.
enum RaftIosOpenURL {
    static func accept(_ url: URL, shellInstanceId: String? = nil, source: String) {
        if RaftIosExternalShareLaunch.accept(url, shellInstanceId: shellInstanceId, source: source) {
            return
        }
        if RaftWidgetConnect.shared.accept(url) { return }
        if RaftIosMobileOAuthHost.shared.acceptCallbackURL(url, shellInstanceId: shellInstanceId, source: source) {
            return
        }
        let accepted = RaftIosMessageLinkOpen.accept(url.absoluteString, source: "ios_\(source)")
        RaftIosDiagnosticsRecord(
            "info",
            "RaftMessageLink",
            "app_scheme_link_\(accepted ? "accepted" : "not_claimed") source=\(source)"
        )
    }
}

/// Self-build (xuheng-li 2026-10-28): shake the phone, or long-press Settings in the side dock, to
/// share the app's diagnostics log files, the newest launches in full (the Settings export keeps
/// only the last ~120 KB).
///
/// iOS hands the shake gesture to the first responder only, which Raft's views never pass on (and
/// with nothing focused there is none), so the motion sensor detects the shake itself.
final class RaftShakeDetector {
    static let shared = RaftShakeDetector()
    private let motion = CMMotionManager()
    private var swings: [TimeInterval] = []
    private var lastSwing: CMAcceleration?
    private var quietUntil: TimeInterval = 0
    private var lastShare: TimeInterval = 0

    func start() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resume()
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.motion.stopDeviceMotionUpdates()
        }
        resume()
    }

    /// Opening, unfolding or picking up the phone is not a shake (xuheng-li 2026-11-08): nothing counts for 1.5 s
    /// after the app becomes active, and a shake is 4 hard back-and-forth swings of the hand (gravity removed) in 1 s.
    private func resume() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        swings.removeAll()
        lastSwing = nil
        quietUntil = ProcessInfo.processInfo.systemUptime + 1.5
        motion.deviceMotionUpdateInterval = 1.0 / 50.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data, data.timestamp > self.quietUntil else { return }
            let a = data.userAcceleration
            let g = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            guard g > 1.0 else { return }
            // Still the same swing until the hand pulls the other way.
            if let b = self.lastSwing, a.x * b.x + a.y * b.y + a.z * b.z > 0 { return }
            let now = data.timestamp
            self.lastSwing = a
            self.swings = self.swings.filter { now - $0 < 1 } + [now]
            guard self.swings.count >= 4, now - self.lastShare > 3 else { return }
            self.swings.removeAll()
            self.lastShare = now
            RaftIosDiagnosticsRecordCriticalSynchronously("RaftShakeShare", String(format: "shake_share source=motion g=%.1f", g))
            RaftLogShare.confirm()
        }
    }
}

enum RaftLogShare {
    /// A shake asks first (xuheng-li 2026-11-08): a stray shake must not open the share sheet.
    static func confirm() {
        guard let presenter = topViewController(), !(presenter is UIAlertController),
              !(presenter is UIActivityViewController) else { return }
        let alert = UIAlertController(
            title: "Share diagnostic logs?",
            message: "The app's recent logs, to send to whoever is helping you.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Share", style: .default) { _ in present() })
        presenter.present(alert, animated: true)
    }

    /// The front view controller of the scene in use (iPhone Duo has a scene per screen).
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var presenter = scene?.keyWindow?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        return presenter
    }

    /// The diagnostics queue writes entries asynchronously: wait a moment so the latest ones (the
    /// taps just before the share) are in the files.
    static func present() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { presentNow() }
    }

    private static func presentNow() {
        let files = FileManager.default
        guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let root = support.appendingPathComponent("raft_diagnostics_logs", isDirectory: true)
        let launches = ((try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("launch-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(3)
        let out = files.temporaryDirectory.appendingPathComponent("raft-logs-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try? files.createDirectory(at: out, withIntermediateDirectories: true)
        var copies: [URL] = []
        for launch in launches {
            for file in (try? files.contentsOfDirectory(at: launch, includingPropertiesForKeys: nil)) ?? [] {
                let copy = out.appendingPathComponent("\(launch.lastPathComponent)-\(file.lastPathComponent)")
                if (try? files.copyItem(at: file, to: copy)) != nil { copies.append(copy) }
            }
        }
        let presenter = topViewController()
        RaftIosDiagnosticsRecordCriticalSynchronously(
            "RaftShareLogs",
            "share_logs_present files=\(copies.count) presenter=\(presenter.map { String(describing: type(of: $0)) } ?? "none")"
        )
        guard !copies.isEmpty, let presenter, !(presenter is UIActivityViewController) else { return }
        let sheet = UIActivityViewController(activityItems: copies, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        presenter.present(sheet, animated: true)
    }
}

/// Self-build (xuheng-li 2026-10-30): voice input for Apple Vision Pro, which takes no third-party
/// keyboards. A floating mic button: tap to talk (on-device SpeechAnalyzer, live text in a bubble),
/// tap again to stop; the on-device model (Foundation Models) tidies the text, which is then typed
/// into the focused text field, as a keyboard would.
@available(iOS 26.0, *)
final class RaftVoiceInput: NSObject {
    static let shared = RaftVoiceInput()

    private let button = UIButton(type: .system)
    private let bubble = UILabel()
    private var session: RaftVoiceSession?
    private var busy = false
    /// The text field that had focus when recording started; the text goes there.
    private weak var target: UIResponder?

    private static let localeKey = "RaftVoiceInputLocale"
    private static let centerKey = "RaftVoiceInputButtonCenter"

    /// Chinese unless the user switched to English (long press).
    private var localeIdentifier: String {
        get { UserDefaults.standard.string(forKey: Self.localeKey) ?? "zh-CN" }
        set { UserDefaults.standard.set(newValue, forKey: Self.localeKey) }
    }

    func install(in window: UIWindow) {
        if button.superview === window {
            button.center = clamped(button.center, in: window)
            return
        }
        button.setImage(UIImage(systemName: "mic.fill"), for: .normal)
        button.tintColor = .white
        button.backgroundColor = .black
        button.layer.cornerRadius = 28
        button.frame = CGRect(x: 0, y: 0, width: 56, height: 56)
        button.accessibilityLabel = "Voice input"
        button.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
        button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(switchLanguage(_:))))
        bubble.numberOfLines = 4
        bubble.font = .systemFont(ofSize: 15)
        bubble.textColor = .white
        bubble.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        bubble.layer.cornerRadius = 12
        bubble.clipsToBounds = true
        bubble.isHidden = true
        window.addSubview(bubble)
        window.addSubview(button)
        // On the right edge, halfway up: clear of the composer and its send button. Draggable.
        let saved = UserDefaults.standard.string(forKey: Self.centerKey).map(NSCoder.cgPoint(for:))
        button.center = clamped(saved ?? CGPoint(x: window.bounds.maxX - 48, y: window.bounds.midY), in: window)
    }

    private func clamped(_ point: CGPoint, in window: UIWindow) -> CGPoint {
        let inset = window.safeAreaInsets
        return CGPoint(
            x: min(max(point.x, inset.left + 32), window.bounds.maxX - inset.right - 32),
            y: min(max(point.y, inset.top + 32), window.bounds.maxY - inset.bottom - 32)
        )
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        guard let window = button.window else { return }
        let move = pan.translation(in: window)
        pan.setTranslation(.zero, in: window)
        button.center = clamped(CGPoint(x: button.center.x + move.x, y: button.center.y + move.y), in: window)
        layoutBubble()
        if pan.state == .ended {
            UserDefaults.standard.set(NSCoder.string(for: button.center), forKey: Self.centerKey)
        }
    }

    @objc private func switchLanguage(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, session == nil, !busy else { return }
        localeIdentifier = localeIdentifier.hasPrefix("zh") ? "en-US" : "zh-CN"
        flash(localeIdentifier.hasPrefix("zh") ? "中文" : "English")
    }

    @objc private func tapped() {
        if busy { return }
        if let session {
            self.session = nil
            busy = true
            show("…")
            Task { @MainActor in
                let raw = await session.stop()
                let text = await RaftVoiceInput.tidy(raw)
                busy = false
                setRecording(false)
                if text.isEmpty { hide(); return }
                if type(text) {
                    hide()
                } else {
                    UIPasteboard.general.string = text
                    flash("Copied to the clipboard: tap a text field first to type it in.")
                }
            }
            return
        }
        target = focusedResponder()
        busy = true
        Task { @MainActor in
            do {
                let session = try await RaftVoiceSession.start(locale: Locale(identifier: localeIdentifier)) { [weak self] text in
                    DispatchQueue.main.async { self?.show(text.isEmpty ? "Listening…" : text) }
                }
                self.session = session
                setRecording(true)
                show(localeIdentifier.hasPrefix("zh") ? "请说…" : "Listening…")
            } catch {
                flash("Voice input unavailable: \(error.localizedDescription)")
            }
            busy = false
        }
    }

    /// The focused text field in any of this scene's windows.
    private func focusedResponder() -> UIResponder? {
        func find(_ view: UIView) -> UIResponder? {
            if view.isFirstResponder { return view }
            for sub in view.subviews {
                if let found = find(sub) { return found }
            }
            return nil
        }
        for window in button.window?.windowScene?.windows ?? [] {
            if let found = find(window) { return found }
        }
        return nil
    }

    /// Types [text] into the field focused when recording started (or the one focused now).
    private func type(_ text: String) -> Bool {
        guard let responder = target ?? focusedResponder(), let input = responder as? UIKeyInput else { return false }
        if !responder.isFirstResponder { _ = responder.becomeFirstResponder() }
        input.insertText(text)
        return true
    }

    private func setRecording(_ on: Bool) {
        button.backgroundColor = on ? .systemRed : .black
        button.setImage(UIImage(systemName: on ? "stop.fill" : "mic.fill"), for: .normal)
    }

    private func show(_ text: String) {
        bubble.text = "  \(text)  "
        bubble.isHidden = false
        layoutBubble()
    }

    private func flash(_ text: String) {
        show(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.session == nil { self?.hide() }
        }
    }

    private func hide() {
        bubble.isHidden = true
    }

    /// Beside the button, on the side with more room.
    private func layoutBubble() {
        guard let window = button.window, !bubble.isHidden else { return }
        window.bringSubviewToFront(bubble)
        window.bringSubviewToFront(button)
        let size = bubble.sizeThatFits(CGSize(width: 360, height: 200))
        let width = min(size.width, 360)
        let height = min(size.height + 12, 120)
        let onLeft = button.center.x > window.bounds.midX
        let x = onLeft ? button.frame.minX - 10 - width : button.frame.maxX + 10
        let y = min(max(button.center.y - height / 2, 8), window.bounds.maxY - height - 8)
        bubble.frame = CGRect(x: x, y: y, width: width, height: height)
    }

    /// Removes fillers, adds punctuation and paragraphs with the on-device model; the raw text
    /// when the model is unavailable or fails.
    static func tidy(_ raw: String) async -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, case .available = SystemLanguageModel.default.availability else { return text }
        let session = LanguageModelSession(instructions: """
            You tidy dictated text. Rewrite the user's dictation as clean written text in the same \
            language (keep mixed Chinese and English as spoken): remove fillers and repetitions \
            (嗯、啊、那个、就是说, um, uh), fix punctuation, split paragraphs or lists where the \
            speaker clearly enumerates. Do not add, drop or answer anything. Output only the text.
            """)
        do {
            let tidied = try await session.respond(to: text).content
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return tidied.isEmpty ? text : tidied
        } catch {
            return text
        }
    }
}

/// One dictation: the microphone into SpeechAnalyzer, reporting the running text.
@available(iOS 26.0, *)
final class RaftVoiceSession {
    private let engine = AVAudioEngine()
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var finalized = ""
    private var volatile = ""
    private var results: Task<Void, Never>?

    private init(analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation) {
        self.analyzer = analyzer
        self.input = input
    }

    static func start(locale preferred: Locale, onText: @escaping (String) -> Void) async throws -> RaftVoiceSession {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw RaftVoiceError("Microphone access is off (Settings → anyRaft)")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) else {
            throw RaftVoiceError("\(preferred.identifier) is not supported")
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let session = RaftVoiceSession(analyzer: analyzer, input: continuation)
        session.results = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal {
                        session.finalized += text
                        session.volatile = ""
                    } else {
                        session.volatile = text
                    }
                    onText(session.finalized + session.volatile)
                }
            } catch {}
        }
        try await analyzer.start(inputSequence: stream)

        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audio.setActive(true, options: .notifyOthersOnDeactivation)
        let node = session.engine.inputNode
        let micFormat = node.outputFormat(forBus: 0)
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) ?? micFormat
        let converter = AVAudioConverter(from: micFormat, to: targetFormat)
        node.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buffer, _ in
            guard let converter, micFormat != targetFormat else {
                continuation.yield(AnalyzerInput(buffer: buffer))
                return
            }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * targetFormat.sampleRate / micFormat.sampleRate) + 1
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
        }
        session.engine.prepare()
        try session.engine.start()
        return session
    }

    /// Stops the microphone and returns the whole transcript.
    func stop() async -> String {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await results?.value
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return finalized + volatile
    }
}

struct RaftVoiceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Self-build (runzhou-tao 2026-11-09): the Today-view widget (compose/iosApp/RaftWidget) signs in on
/// its own, since the app's refresh token rotates and the two cannot share one. Tapping the signed-out
/// widget opens `raft://widget/connect`: one web sign-in, whose tokens go to the shared keychain.
final class RaftWidgetConnect: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = RaftWidgetConnect()
    private var session: ASWebAuthenticationSession?

    func accept(_ url: URL) -> Bool {
        guard url.scheme == "raft", url.host == "widget" else { return false }
        Task { @MainActor in await connect() }
        return true
    }

    @MainActor private func connect() async {
        let verifier = Self.base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        do {
            let start = try await Self.post("auth/app-login/start", ["returnUri": "raft://login/callback", "codeChallenge": challenge])
            guard let login = (start["loginUrl"] as? String).flatMap(URL.init(string:)) else { throw URLError(.badServerResponse) }
            let callback: URL = try await withCheckedThrowingContinuation { done in
                let s = ASWebAuthenticationSession(url: login, callbackURLScheme: "raft") { url, error in
                    if let url { done.resume(returning: url) } else { done.resume(throwing: error ?? URLError(.cancelled)) }
                }
                s.presentationContextProvider = self
                s.prefersEphemeralWebBrowserSession = false
                session = s
                if !s.start() { done.resume(throwing: URLError(.cannotOpenFile)) }
            }
            guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "code" })?.value else { throw URLError(.userAuthenticationRequired) }
            let tokens = try await Self.post("auth/app-login/complete", ["code": code, "codeVerifier": verifier])
            guard let access = tokens["accessToken"] as? String, let refresh = tokens["refreshToken"] as? String,
                  let data = try? JSONEncoder().encode(["accessToken": access, "refreshToken": refresh]) else {
                throw URLError(.badServerResponse)
            }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "raft.widget",
                kSecAttrAccount as String: "session",
                kSecAttrAccessGroup as String: "76682Q85WA.dev.vgent.raft.shared",
            ]
            SecItemDelete(query as CFDictionary)
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            WidgetCenter.shared.reloadAllTimelines()
            RaftIosDiagnosticsRecord("info", "RaftWidget", "connect result=ok")
            Self.tell("The widget is connected.")
        } catch {
            RaftIosDiagnosticsRecord("info", "RaftWidget", "connect result=failed error=\(error)")
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                Self.tell("Could not connect the widget: \(error.localizedDescription)")
            }
        }
        session = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        RaftLogShare.topViewController()?.view.window ?? ASPresentationAnchor()
    }

    private static func post(_ path: String, _ body: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: "https://api.raft.build/api/" + path)!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (d, resp) = try await URLSession.shared.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw NSError(domain: "RaftWidget", code: status, userInfo: [NSLocalizedDescriptionKey: "\(path) failed (\(status))"])
        }
        return try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:]
    }

    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func tell(_ message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        RaftLogShare.topViewController()?.present(alert, animated: true)
    }
}
