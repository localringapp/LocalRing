import OuraKit
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Must be registered before launch finishes. Creating the model also creates the Bluetooth
        // central, which iOS needs right away when it relaunches the app for a Bluetooth event.
        RingModel.registerBackgroundTask()
        // Only the launch options say why iOS started the app: with scenes, applicationState
        // still reads "background" here even when the person opened it.
        RingModel.launch = (bluetooth: launchOptions?[.bluetoothCentrals] != nil,
                            location: launchOptions?[.location] != nil)
        _ = RingModel.shared
        Self.serifTitles()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(hideReadings(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(revealReadings(_:)), name: UIScene.didActivateNotification, object: nil)
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) { RingModel.shared.ending() }

    /// Cover the window itself, including presented sheets, before iOS
    /// captures a scene for the app switcher. No data goes into the cover.
    private final class PrivacyCover: UIView {}

    @objc private func hideReadings(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        for window in scene.windows where !window.isHidden && window.windowLevel == .normal {
            if window.subviews.contains(where: { $0 is PrivacyCover }) { continue }
            let cover = PrivacyCover(frame: window.bounds)
            cover.backgroundColor = .systemBackground
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.isUserInteractionEnabled = false
            cover.accessibilityElementsHidden = true
            window.addSubview(cover)
        }
    }

    @objc private func revealReadings(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        for window in scene.windows {
            for cover in window.subviews where cover is PrivacyCover { cover.removeFromSuperview() }
        }
    }

    /// Navigation titles in the serif face, like the rest of the type.
    private static func serifTitles() {
        func serif(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? base
        }
        let bar = UINavigationBar.appearance()
        bar.largeTitleTextAttributes = [.font: UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: serif(34, .regular))]
        bar.titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: serif(17, .medium))]
    }
}

/// Which tab is showing, and a metric for Trends to scroll to when Today sends you there.
final class Nav: ObservableObject {
    @Published var tab = ["trends": 1, "ring": 2][Shot.screen ?? ""] ?? 0
    /// (-shotFocus opens Trends at a metric for a screenshot, as a tap on a Today heading does.)
    @Published var trendFocus: String? = Shot.focus

    /// Open Trends at one metric's chart (its panel title, such as "Sleep" or "Steps").
    func showTrend(_ title: String) {
        trendFocus = title
        tab = 1
    }
}

@main
struct RingDataApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = RingModel.shared
    @Environment(\.scenePhase) private var phase
    @State private var forcedDismissed = false
    #if DEBUG
    private static let forcedOnboarding = ProcessInfo.processInfo.arguments.contains("-onboarding")
    #else
    private static let forcedOnboarding = false
    #endif
    @StateObject private var nav = Nav()

    var body: some Scene {
        WindowGroup {
            Group {
                if model.needsEraseRetry {
                    EraseRecoveryView()
                } else if needsOnboarding {
                    OnboardingView {
                        if Self.forcedOnboarding { forcedDismissed = true }
                        else {
                            model.onboarded = true
                            model.onboardingOpen = false
                        }
                    }
                    .onAppear { if !Self.forcedOnboarding { model.onboardingOpen = true } }
                } else if !model.storageReady {
                    ContentUnavailableView("Local Ring is locked", systemImage: "lock.iphone",
                                           description: Text(model.lastError ?? "Unlock this iPhone to open your history."))
                } else {
                    #if DEBUG
                    if Shot.isDeep { ShotScreen() } else { tabs }
                    #else
                    tabs
                    #endif
                }
            }
            .id(model.ownerSession)
            .disabled(model.erasing)
            .onChange(of: model.ownerSession) { _, _ in
                nav.tab = 0
                nav.trendFocus = nil
                forcedDismissed = false
            }
            .alert("Local Ring data", isPresented: Binding(
                get: { model.eraseNotice != nil },
                set: { if !$0 { model.eraseNotice = nil } }
            )) { Button("OK") { model.eraseNotice = nil } } message: {
                Text(model.eraseNotice ?? "")
            }
            .environmentObject(model)
            .environmentObject(nav)
            .tint(Theme.accent)
        }
        .onChange(of: phase) { old, p in
            switch p {
            case .active: model.becameActive()
            // Leaving the screen passes through inactive, and a swipe-away in the app switcher
            // ends the app there, before it ever reaches background.
            case .inactive where old == .active: model.leavingScreen()
            case .background: model.enteredBackground()
            default: break
            }
        }
    }

    private var tabs: some View {
        TabView(selection: $nav.tab) {
            TodayView().tabItem { Label("Today", systemImage: "sun.horizon") }.tag(0)
            TrendsView().tabItem { Label("Trends", systemImage: "chart.bar.xaxis") }.tag(1)
            RingView().tabItem { Label("Ring", systemImage: "circle.circle") }.tag(2)
        }
    }

    /// First run only: nothing paired and nothing stored. An existing setup never sees it; once
    /// shown, it stays until its last page.
    private var needsOnboarding: Bool {
        guard model.storageReady else { return false }
        if Self.forcedOnboarding { return !forcedDismissed }
        if Shot.screen != nil { return false }
        return !model.onboarded && (model.onboardingOpen || (!model.isPaired && !model.hasEvents))
    }
}
