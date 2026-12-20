import OSLog
import UIKit
import WebKit

private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ShareIntake")

/// Finds the pin of a Google Maps place shared by name (`?q=Name&ftid=…`) or
/// id (`?cid=…`). Those links carry no coordinates, but Google's own web page,
/// once its scripts run, rewrites its address to
/// `/maps/place/Name/@…/data=…!3dLAT!4dLON`, which `parseGoogleMaps` reads.
/// Returns that address, or nil after `timeout` (the caller then searches the
/// name, as before).
/// shortcut: relies on how Google's web page behaves today; if it stops
/// working, the Places API (the Google provider) is the paid fallback.
@MainActor
enum GooglePlaceLocator {
    static func locate(_ url: URL, timeout: Duration = .seconds(12)) async -> URL? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Skip Google's cookie consent page (shown in the EU), as GeoShare does.
        for (name, value) in [("CONSENT", "PENDING+987"),
                              ("SOCS", "CAESHAgBEhJnd3NfMjAyMzA4MTAtMF9SQzIaAmRlIAEaBgiAo_CmBg")] {
            if let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: ".google.com",
                                                    .path: "/", .secure: "TRUE"]) {
                await config.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        // The mobile page bounces through "open in the app" links instead.
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        web.isUserInteractionEnabled = false
        // In the window, behind the app's own view: WebKit holds back the
        // scripts of a web view that isn't in one.
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.insertSubview(web, at: 0)
        defer {
            web.stopLoading()
            web.removeFromSuperview()
        }
        web.load(URLRequest(url: url))
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            try? await Task.sleep(for: .milliseconds(250))
            if let now = web.url,
               SharedDestinationResolver.parseBangCoord(now.absoluteString.removingPercentEncoding
                                                         ?? now.absoluteString) != nil {
                log.info("Google place pinned after \((ContinuousClock.now - start).description, privacy: .public)")
                return now
            }
        }
        log.warning("Google place not pinned within \(timeout.description, privacy: .public)")
        return nil
    }
}
