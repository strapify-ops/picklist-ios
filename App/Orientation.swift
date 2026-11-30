import UIKit
import WebKit

/// iPhone stays portrait (never upside down) however it is held. It only turns sideways when
/// staff pick Landscape in the picklist (Settings > Appearance > Screen orientation), which
/// posts {mode: "portrait"|"landscape"} to window.webkit.messageHandlers.picklistOrient.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // iPad keeps free rotation.
        UIDevice.current.userInterfaceIdiom == .pad ? .all : Self.mask
    }
}

@MainActor
final class OrientationBridge: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let body = message.body as? [String: Any], let mode = body["mode"] as? String else { return }
        let mask: UIInterfaceOrientationMask = mode == "landscape" ? .landscapeRight : .portrait
        guard mask != AppDelegate.mask else { return }
        AppDelegate.mask = mask
        guard let scene = message.webView?.window?.windowScene else { return }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}
