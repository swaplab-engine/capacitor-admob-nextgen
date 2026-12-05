import Capacitor
import Foundation
import GoogleMobileAds
import GoogleMobileAds_Private

@objc public class SqueezebackExecutor: NSObject, SqueezebackAdDelegate {

    private weak var plugin: AdMobNextGenPlugin?

    private var squeezebackAd: SqueezebackAd?
    private var currentAdUnitId: String = ""
    private var adUnitIdsByAd: [ObjectIdentifier: String] = [:]
    private var defaultFallbackBackgroundColor: UIColor?

    private var lastRequestTime: TimeInterval = 0
    private var loadGeneration: Int = 0

    init(plugin: AdMobNextGenPlugin) {
        self.plugin = plugin
        super.init()
    }

    @objc public func loadAd(_ call: CAPPluginCall) {
        guard let plugin = self.plugin else { return }

        if !plugin.isInitialized {
            call.reject(
                "Google Mobile Ads SDK has not been initialized. Please call initialize() first."
            )
            return
        }

        let adUnitId = call.getString("adUnitId", "")
        if adUnitId.isEmpty {
            call.reject("Ad Unit ID is required.")
            return
        }

        let retryOpt = call.getDouble("retryInterval")
        let minLoadInterval: TimeInterval =
            (retryOpt != nil) ? (retryOpt! / 1000.0) : 5.0  
        let currentTime = Date().timeIntervalSince1970

        if (currentTime - lastRequestTime) < minLoadInterval {
            call.reject(
                "Request too fast. Please wait \(minLoadInterval * 1000)ms to prevent invalid traffic."
            )
            return
        }

        let requestedBackgroundColor: UIColor?
        let bgHex = call.getString("fallbackBackgroundColor", "")
        if !bgHex.isEmpty {
            guard let parsedColor = UIColor(adMobHex: bgHex) else {
                call.reject("Invalid fallbackBackgroundColor hex string.")
                return
            }
            requestedBackgroundColor = parsedColor
        } else {
            requestedBackgroundColor = nil
        }

        let requestedAutoShow = call.getBool("isAutoShow", false)

        self.lastRequestTime = currentTime
        self.loadGeneration += 1
        let currentGeneration = self.loadGeneration

        let request = Request()

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let loadedAd = try await SqueezebackAd.load(
                    with: adUnitId,
                    request: request
                )

                guard currentGeneration == self.loadGeneration else {
                    loadedAd.hide()
                    call.reject("Squeezeback ad request was superseded.")
                    return
                }

                self.releaseCurrentAd(hideFirst: true)
                loadedAd.delegate = self
                self.squeezebackAd = loadedAd
                self.currentAdUnitId = adUnitId
                self.adUnitIdsByAd[ObjectIdentifier(loadedAd)] = adUnitId
                self.defaultFallbackBackgroundColor = requestedBackgroundColor

                var ret = JSObject()
                ret["adUnitId"] = adUnitId
                self.plugin?.notifyListeners("onSqueezebackAdLoaded", data: ret)

                call.resolve()

                if requestedAutoShow {
                    _ = self.presentCurrentAd(backgroundColor: requestedBackgroundColor)
                }
            } catch {
                guard currentGeneration == self.loadGeneration else {
                    call.reject(error.localizedDescription)
                    return
                }

                var ret = JSObject()
                ret["adUnitId"] = adUnitId
                ret["error"] = error.localizedDescription
                self.plugin?.notifyListeners("onSqueezebackAdFailedToLoad", data: ret)

                call.reject(error.localizedDescription)
            }
        }
    }

    @objc public func showAd(_ call: CAPPluginCall) {
        let showBackgroundColor: UIColor?
        let bgHex = call.getString("fallbackBackgroundColor", "")
        if !bgHex.isEmpty {
            guard let parsedColor = UIColor(adMobHex: bgHex) else {
                call.reject("Invalid fallbackBackgroundColor hex string.")
                return
            }
            showBackgroundColor = parsedColor
        } else {
            showBackgroundColor = self.defaultFallbackBackgroundColor
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.presentCurrentAd(backgroundColor: showBackgroundColor) else {
                call.reject("Squeezeback ad is not ready.")
                return
            }
            call.resolve()
        }
    }

    @objc public func hideAd(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            self?.squeezebackAd?.hide()
            call.resolve()
        }
    }

    @objc public func destroyAd(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.loadGeneration += 1
            self.defaultFallbackBackgroundColor = nil
            self.releaseCurrentAd(hideFirst: true)
            call.resolve()
        }
    }

    @discardableResult
    private func presentCurrentAd(backgroundColor: UIColor?) -> Bool {
        guard let ad = self.squeezebackAd else {
            var ret = JSObject()
            ret["error"] = "Squeezeback ad is not ready."
            self.plugin?.notifyListeners("onSqueezebackAdFailedToShow", data: ret)
            return false
        }

        let options = SqueezebackAdOptions()
        if let backgroundColor = backgroundColor {
            options.fallbackBackgroundColor = backgroundColor
        }
        if let windowScene = self.resolveActiveWindowScene() {
            options.windowScene = windowScene
        }

        ad.show(with: options)
        return true
    }

    private func resolveActiveWindowScene() -> UIWindowScene? {
        if let scene = self.plugin?.bridge?.viewController?.view.window?.windowScene {
            return scene
        }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    private func releaseCurrentAd(hideFirst: Bool) {
        guard let current = self.squeezebackAd else { return }
        self.adUnitIdsByAd.removeValue(forKey: ObjectIdentifier(current))
        if hideFirst {
            current.hide()
        }
        current.delegate = nil
        self.squeezebackAd = nil
    }

    private func resolveAdUnitId(for ad: SqueezebackAd) -> String {
        return self.adUnitIdsByAd[ObjectIdentifier(ad)] ?? self.currentAdUnitId
    }

    public func squeezebackAd(
        _ squeezebackAd: SqueezebackAd,
        didRecordPaidEventWith value: AdValue
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            ret["valueMicros"] = value.value.stringValue  
            ret["currencyCode"] = value.currencyCode
            ret["precisionType"] = value.precision.rawValue
            self.plugin?.notifyListeners("onSqueezebackAdPaid", data: ret)
        }
    }

    public func squeezebackAdDidShow(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdShown", data: ret)
        }
    }

    public func squeezebackAdDidHide(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdHidden", data: ret)
            if self.squeezebackAd === squeezebackAd {
                self.releaseCurrentAd(hideFirst: false)
            }
        }
    }

    public func squeezebackAdDidFailToShow(_ squeezebackAd: SqueezebackAd, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            ret["error"] = error.localizedDescription
            self.plugin?.notifyListeners("onSqueezebackAdFailedToShow", data: ret)
        }
    }

    public func squeezebackAdDidRecordImpression(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdImpression", data: ret)
        }
    }

    public func squeezebackAdDidRecordClick(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdClicked", data: ret)
        }
    }

    public func squeezebackAdWillPresentScreen(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdShowedFull", data: ret)
        }
    }

    public func squeezebackAdWillDismissScreen(_ squeezebackAd: SqueezebackAd) {

    }

    public func squeezebackAdDidDismissScreen(_ squeezebackAd: SqueezebackAd) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var ret = JSObject()
            ret["adUnitId"] = self.resolveAdUnitId(for: squeezebackAd)
            self.plugin?.notifyListeners("onSqueezebackAdDismissedFull", data: ret)
        }
    }
}

private extension UIColor {
    convenience init?(adMobHex: String) {
        var cleaned = adMobHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }

        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }

        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value) else {
            return nil
        }

        let alpha, red, green, blue: CGFloat
        switch cleaned.count {
        case 6:
            alpha = 1.0
            red = CGFloat((value & 0xFF0000) >> 16) / 255.0
            green = CGFloat((value & 0x00FF00) >> 8) / 255.0
            blue = CGFloat(value & 0x0000FF) / 255.0
        case 8:
            alpha = CGFloat((value & 0xFF000000) >> 24) / 255.0
            red = CGFloat((value & 0x00FF0000) >> 16) / 255.0
            green = CGFloat((value & 0x0000FF00) >> 8) / 255.0
            blue = CGFloat(value & 0x000000FF) / 255.0
        default:
            return nil
        }

        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }
}
