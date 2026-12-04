import AVFoundation
import UIKit
import VisionKit
import WebKit

/// Apple's live barcode scanner, laid exactly over the picklist's camera area.
/// scan.js posts {action: start|move|stop, x, y, w, h} (CSS px = points, since the page
/// fills the web view at zoom 1); every newly seen code goes back through
/// window.__nativeScanDecode([...]) and the page decides what it means.
@MainActor
final class NativeScanner: NSObject, DataScannerViewControllerDelegate, WKScriptMessageHandler {
    weak var web: WKWebView?
    private var scanner: DataScannerViewController?
    private var wanted = false
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    static var isSupported: Bool { DataScannerViewController.isSupported }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        let rect = CGRect(x: number(body["x"]), y: number(body["y"]), width: number(body["w"]), height: number(body["h"]))
        if let r = body["roi"] as? [String: Any] {
            roi = CGRect(x: number(r["x"]), y: number(r["y"]), width: number(r["w"]), height: number(r["h"]))
        }
        switch action {
        case "start": start(in: rect); applyROI()
        case "move": scanner?.view.frame = rect; applyROI()
        case "stop": stop()
        default: break
        }
    }

    // 1.0.3 (owner 4 Dec 2026): only codes inside the picklist's scan box are read. The page sends
    // the box as fractions of the camera view ("roi"); DataScanner's regionOfInterest does the rest,
    // and a drawn border shows where it is (the web page's own box sits under this native view).
    private var roi: CGRect?
    private var roiBorder: UIView?

    private func applyROI() {
        guard let scanner else { return }
        let b = scanner.view.bounds
        guard let f = roi, f.width > 0, f.height > 0, b.width > 0, b.height > 0 else { return }
        let r = CGRect(x: f.minX * b.width, y: f.minY * b.height, width: f.width * b.width, height: f.height * b.height)
        scanner.regionOfInterest = r
        let border = roiBorder ?? {
            let v = UIView()
            v.isUserInteractionEnabled = false
            v.layer.borderColor = UIColor(red: 0.25, green: 0.75, blue: 0.5, alpha: 1).cgColor
            v.layer.borderWidth = 3
            v.layer.cornerRadius = 14
            scanner.view.addSubview(v)
            roiBorder = v
            return v
        }()
        border.frame = r
        scanner.view.bringSubviewToFront(border)
    }

    private func number(_ value: Any?) -> CGFloat {
        if let n = value as? NSNumber { return CGFloat(truncating: n) }
        return 0
    }

    private func start(in rect: CGRect) {
        wanted = true
        if let scanner {
            scanner.view.frame = rect
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted, self.wanted { self.start(in: rect) } else if !granted { self.fail("Camera blocked - allow it in Settings > Picklist > Camera, then reopen Scan.") }
                }
            }
            return
        case .denied, .restricted:
            fail("Camera blocked - allow it in Settings > Picklist > Camera, then reopen Scan.")
            return
        default:
            break
        }
        guard DataScannerViewController.isAvailable, let web else {
            fail("The iPhone scanner is not available right now - close Scan and try again.")
            return
        }
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr, .dataMatrix, .code128, .ean13, .ean8, .upce, .code39])],
            qualityLevel: .accurate,
            recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true)
        vc.delegate = self
        if let parent = web.window?.rootViewController {
            parent.addChild(vc)
            vc.view.frame = rect
            web.addSubview(vc.view)
            vc.didMove(toParent: parent)
        } else {
            vc.view.frame = rect
            web.addSubview(vc.view)
        }
        scanner = vc
        applyROI()
        // Tap to focus: DataScanner keeps its capture session private, but AVCaptureDevice objects
        // are shared, so focusing the back cameras directly steers the one the scanner is using.
        vc.view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(focusOnTap(_:))))
        do {
            try vc.startScanning()
        } catch {
            stop()
            fail("The iPhone scanner could not start: \(error.localizedDescription)")
        }
    }

    @objc private func focusOnTap(_ tap: UITapGestureRecognizer) {
        guard let vc = scanner, vc.isScanning else { return }
        let view = vc.view!
        let p = tap.location(in: view)
        showFocusSquare(at: p, in: view)
        // Sensor space is landscape-right: (0,0) top-left with the phone turned, so a portrait
        // tap maps to (y, 1 - x). The preview fills the view, close enough for a focus point.
        let point = CGPoint(x: min(max(p.y / max(view.bounds.height, 1), 0), 1),
                            y: min(max(1 - p.x / max(view.bounds.width, 1), 0), 1))
        var focused = false
        for device in Self.backCameras() {
            guard (try? device.lockForConfiguration()) != nil else { continue }
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = point
                device.focusMode = .autoFocus
                focused = true
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = point
                device.exposureMode = .autoExpose
            }
            // Close barcodes: no limit on the near range, and keep subject-area monitoring on so
            // the camera goes back to continuous focus when the scene changes.
            if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        }
        if !focused {
            // Fallback: restarting the scan makes the camera autofocus again.
            vc.stopScanning()
            try? vc.startScanning()
        }
        NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeContinuousFocus),
                                               name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
    }

    @objc private func resumeContinuousFocus() {
        NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        for device in Self.backCameras() {
            guard (try? device.lockForConfiguration()) != nil else { continue }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                device.exposureMode = .continuousAutoExposure
            }
            device.isSubjectAreaChangeMonitoringEnabled = false
            device.unlockForConfiguration()
        }
    }

    /// Every back camera the scanner might be running on (virtual multi-cam devices on Pro
    /// phones switch to the ultra wide for macro by themselves, so these are set too).
    private static func backCameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back).devices
    }

    private func showFocusSquare(at p: CGPoint, in view: UIView) {
        let square = UIView(frame: CGRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80))
        square.layer.borderColor = UIColor.systemYellow.cgColor
        square.layer.borderWidth = 2
        square.layer.cornerRadius = 4
        square.isUserInteractionEnabled = false
        square.transform = CGAffineTransform(scaleX: 1.4, y: 1.4)
        view.addSubview(square)
        UIView.animate(withDuration: 0.2, animations: { square.transform = .identity }) { _ in
            UIView.animate(withDuration: 0.3, delay: 0.8, options: [], animations: { square.alpha = 0 }) { _ in
                square.removeFromSuperview()
            }
        }
    }

    private func stop() {
        roiBorder?.removeFromSuperview()
        roiBorder = nil
        wanted = false
        NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        guard let vc = scanner else { return }
        vc.stopScanning()
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
        scanner = nil
    }

    private func fail(_ message: String) {
        send("window.__nativeScanError && window.__nativeScanError(\(WebScreen.Coordinator.jsString(message)));")
    }

    private func send(_ js: String) {
        web?.evaluateJavaScript(js, completionHandler: nil)
    }

    nonisolated func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                                 allItems: [RecognizedItem]) {
        var texts: [String] = []
        for item in addedItems {
            if case .barcode(let code) = item, let text = code.payloadStringValue, !text.isEmpty {
                texts.append(text)
            }
        }
        guard !texts.isEmpty else { return }
        Task { @MainActor in
            self.haptic.impactOccurred()
            let list = texts.map { WebScreen.Coordinator.jsString($0) }.joined(separator: ",")
            self.send("window.__nativeScanDecode && window.__nativeScanDecode([\(list)]);")
        }
    }

    nonisolated func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        Task { @MainActor in
            self.stop()
            self.fail("The iPhone scanner stopped - close Scan and open it again.")
        }
    }
}
