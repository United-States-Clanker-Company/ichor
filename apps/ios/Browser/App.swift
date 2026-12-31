import IchorCore
import IchorMetal
import IchorUI
import UIKit

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    override init() {
        #if targetEnvironment(simulator)
        _ = Performance.recording
        #endif
        super.init()
        MetalContext.prepare()
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var host: BrowserController? { window?.rootViewController as? BrowserController }
    private var cover: UIView?
    private var saving: Task<Void, Never>?
    private var sweep: Task<Void, Never>?
    private var taskID = UIBackgroundTaskIdentifier.invalid

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.stage("scene")
        #endif
        let window = UIWindow(windowScene: scene)
        window.rootViewController = BrowserController()
        #if targetEnvironment(simulator)
        Performance.recording?.trackMetal()
        Performance.recording?.stage("controller")
        #endif
        self.window = window
        window.makeKeyAndVisible()
        #if targetEnvironment(simulator)
        Performance.recording?.stage("visible")
        #endif
        open(options.urlContexts)
        for activity in options.userActivities { self.scene(scene, continue: activity) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let host else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("active")
        #endif
        cover?.removeFromSuperview()
        cover = nil
        host.browser.selected.visits.resume()
        host.start.updatePlayback()
        host.scheduleUpdate()
        host.checkInbox()
        sweep?.cancel()
        sweep = Task { [weak host] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let host else { return }
                await host.regular.sweep()
                await host.privateBrowser?.sweep()
            }
        }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        sweep?.cancel()
        guard let host else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("inactive")
        #endif
        let tab = host.browser.selected
        host.updateInteraction(covered: true)
        tab.visits.pause(position: tab.reader?.position)
        host.inboxRead?.cancel()
        let shared = (host.presentedViewController as? BrowserPanel)?.showsSharedLinks == true
        if host.browser.isPrivate || shared, let window, cover == nil {
            let veil = UIView(frame: window.bounds)
            veil.backgroundColor = host.view.backgroundColor
            veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            veil.accessibilityViewIsModal = true
            veil.accessibilityLabel = shared ? "Shared links" : "Private browsing"
            veil.isAccessibilityElement = true
            window.addSubview(veil)
            cover = veil
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        guard let host else { return }
        #if targetEnvironment(simulator)
        Performance.recording?.mark("background")
        #endif
        endSave()
        taskID = UIApplication.shared.beginBackgroundTask(withName: "Save tabs") { [weak self] in self?.endSave() }
        saving = Task { [weak self] in
            let session = host.regular
            for tab in session.shown where tab.web != nil { tab.stateIsStale = true }
            await session.flushPositions()
            await session.flush()
            await session.sweep(.warning)
            await host.privateBrowser?.sweep(.warning)
            #if targetEnvironment(simulator)
            Performance.recording?.mark("postSweep")
            Performance.recording?.write()
            #endif
            if !Task.isCancelled { self?.endSave() }
        }
    }

    private func endSave() {
        saving?.cancel()
        saving = nil
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) { open(contexts) }

    func scene(_ scene: UIScene, continue activity: NSUserActivity) {
        guard activity.activityType == NSUserActivityTypeBrowsingWeb, let url = activity.webpageURL else { return }
        incoming(url)
    }

    private func open(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts { incoming(context.url) }
    }

    private func incoming(_ url: URL) {
        guard let host, let target = ShareInbox.validated(url.absoluteString) else { return }
        host.search?.close(animated: false)
        host.finder?.end?()
        host.browser.newTab(target)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        sweep?.cancel()
        host?.start.allowsPlayback = false
    }
}
