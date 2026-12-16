import SwiftUI
import UIKit

/// One external display scene (UIResponder makes it main-actor).
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate, ExternalScreen {
    /// Names this display's view to DisplayRouter, so one display going away leaves the others alone.
    let surface = UUID()
    var window: UIWindow?
    private var windowScene: UIWindowScene?
    /// The connected screen's native size, so macOS can start at that resolution.
    private var screenSize: CGSize?
    /// The session's router, kept so disconnecting can clear the recorded screen size.
    private weak var router: DisplayRouter?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        windowScene = scene
        screenSize = scene.screen.nativeBounds.size
        let mode = scene.screen.currentMode
        HengeLog.log("display", "external display connected: \(Int(scene.screen.nativeBounds.width))x\(Int(scene.screen.nativeBounds.height)) px, "
                   + "mode \(mode.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "unknown"), "
                   + "scale \(scene.screen.nativeScale), \(scene.screen.maximumFramesPerSecond) Hz")
        LegacyExternalDisplay.shared.connect(self)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        HengeLog.log("display", "external display disconnected")
        screenSize = nil
        router?.setExternalScreenSize(nil)
        router = nil
        LegacyExternalDisplay.shared.disconnect(self)
        windowScene = nil
    }

    func showMac(_ presentation: MacPresentation) {
        // Tell the VM the external screen's size so macOS starts at its native resolution.
        router = presentation.display
        presentation.display.setExternalScreenSize(screenSize)
        guard let windowScene else { return }
        let window = self.window ?? UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.rootViewController = UIHostingController(rootView: ExternalMacDisplay(presentation: presentation, surface: surface))
        window.isHidden = false
        self.window = window
        HengeLog.log("display", "the Mac is on the external display at \(screenSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "unknown")")
    }

    /// Takes the Mac off this display: no window of ours, so iOS mirrors the phone (or the display is gone).
    func stopMac() {
        guard let window else { return }
        window.rootViewController = nil // lets SwiftUI take the screen view down, which detaches its layer
        window.isHidden = true
        self.window = nil
        router?.setExternalScreenSize(nil)
        router = nil
        HengeLog.log("display", "the Mac left the external display")
    }
}
