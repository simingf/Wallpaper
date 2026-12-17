import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the bundled web folder as cosmo://app/... and the user's own files as cosmo://app/__user/...
/// (one origin, so the page can use a picked background image in WebGL and canvas). This stands in
/// for upstream's virtual host names cosmo.app and cosmo.user.
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "cosmo"
    static let userPrefix = "cosmo://app/__user/"

    private let webDir: URL, userDir: URL

    init(webDir: URL, userDir: URL) {
        self.webDir = webDir.standardizedFileURL
        self.userDir = userDir.standardizedFileURL
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        var path = url.path
        var base = webDir
        if path.hasPrefix("/__user/") { base = userDir; path.removeFirst(8) } else { path.removeFirst() }
        let file = base.appendingPathComponent(path).standardizedFileURL
        // Nothing outside the two folders ("../" in a request).
        guard file.path.hasPrefix(base.path + "/"), let data = try? Data(contentsOf: file) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            task.didFinish()
            return
        }
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": type, "Content-Length": String(data.count)])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
