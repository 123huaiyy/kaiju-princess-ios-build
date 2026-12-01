import UIKit
import AVFoundation

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        configureAudioSession()
        application.isIdleTimerDisabled = true

        let win = UIWindow(frame: UIScreen.main.bounds)
        win.backgroundColor = .black
        win.rootViewController = GameViewController()
        win.makeKeyAndVisible()
        self.window = win
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        configureAudioSession()
        application.isIdleTimerDisabled = true
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("[AyuureiIOS] AVAudioSession error: \(error)")
        }
    }
}
