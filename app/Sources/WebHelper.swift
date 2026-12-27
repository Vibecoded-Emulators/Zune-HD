// SPDX-License-Identifier: GPL-2.0-only
import AppKit
import ImageIO
import Network
import UniformTypeIdentifiers

/// Brings today's web to the Zune's browser, which knows no newer encryption
/// than TLS 1.0.  The emulated Wi-Fi card sends the Zune's plain web requests
/// (port 80) here.  The helper fetches the pages, over HTTPS if the site has it
/// (macOS checks its certificate), and hands them to the Zune as plain HTTP,
/// which never leaves this Mac.  Links to https:// become http://; the helper
/// remembers which sites those were and never asks them any other way.
final class WebHelper: NSObject, URLSessionDataDelegate {
    /// Where the helper listens, on this Mac only; nil while it does not run.
    private(set) var port: UInt16?

    private let queue = DispatchQueue(label: "zune.web")
    private var listener: NWListener?
    private var session: URLSession!
    private var requests: [Int: WebRequest] = [:]
    /// Sites that a page or a redirection named with https://
    private var secureHosts: Set<String> = []
    /// Sites that turned out to have no (valid) HTTPS
    private var plainHosts: Set<String> = []
    /// Many sites turn a browser of 2009 away by its name
    private static let browser = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    override init() {
        super.init()
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false           // the Zune keeps its own
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 30
        settings.httpMaximumConnectionsPerHost = 6
        let calls = OperationQueue()
        calls.underlyingQueue = queue
        calls.maxConcurrentOperationCount = 1
        session = URLSession(configuration: settings, delegate: self, delegateQueue: calls)
    }

    /// Start listening; waits a moment for the port.
    func start() {
        guard port == nil else { return }
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: options) else { return }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(WebRequest(connection))
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        self.listener = listener
        port = listener.port?.rawValue
        if port == 0 { port = nil }
    }

    // MARK: The Zune's side

    private func read(_ request: WebRequest) {
        request.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, error in
            guard let self else { return }
            if let data { request.received.append(data) }
            if request.isComplete {
                self.fetch(request)
            } else if isDone || error != nil || request.received.count > 32 << 20 {
                request.connection.cancel()
            } else {
                self.read(request)
            }
        }
    }

    private func fetch(_ request: WebRequest) {
        guard let head = request.parse(), let host = WebHelper.host(head) else {
            return request.fail(400, "The Zune sent a request that makes no sense.")
        }
        // Other programs on this Mac are none of the Zune's (or a web page's) business
        guard !WebHelper.isThisMac(host) else {
            return request.fail(403, "This address belongs to the Mac itself.")
        }
        request.host = host
        var path = head.target
        if let scheme = path.range(of: "://"), path.lowercased().hasPrefix("http") {
            path = path[scheme.upperBound...].firstIndex(of: "/").map { String(path[$0...]) } ?? "/"
        }
        request.path = path.hasPrefix("/") ? path : "/" + path
        ask(request, secure: secureHosts.contains(host) || !plainHosts.contains(host) && WebHelper.isName(host))
    }

    private func ask(_ request: WebRequest, secure: Bool) {
        guard let head = request.head,
              let url = WebHelper.url((secure ? "https://" : "http://") + request.host + request.path) else {
            return request.fail(400, "This address makes no sense.")
        }
        request.isSecure = secure
        var question = URLRequest(url: url)
        question.httpMethod = head.method
        let dropped: Set<String> = ["host", "connection", "proxy-connection", "keep-alive", "accept-encoding",
                                    "content-length", "transfer-encoding", "te", "upgrade", "ua-cpu"]
        for (name, value) in head.fields where !dropped.contains(name.lowercased()) {
            var value = value
            if ["referer", "origin"].contains(name.lowercased()), let from = URL(string: value)?.host,
               secureHosts.contains(from.lowercased()), value.hasPrefix("http://") {
                value = "https://" + value.dropFirst(7)
            }
            question.setValue(value, forHTTPHeaderField: name)
        }
        if !request.body.isEmpty { question.httpBody = request.body }
        if secure { question.setValue(WebHelper.browser, forHTTPHeaderField: "User-Agent") }
        // Only a guess that there is HTTPS: do not wait long
        if secure && !secureHosts.contains(request.host) { question.timeoutInterval = 8 }
        let task = session.dataTask(with: question)
        requests[task.taskIdentifier] = request
        request.watch { [weak task] in task?.cancel() }
        task.resume()
    }

    // MARK: The web's side

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)                          // the Zune follows it, or answer() does
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let request = requests[dataTask.taskIdentifier], let response = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        // From http:// to the same address with https://: go there at once
        if (300..<400).contains(response.statusCode), !request.isSecure,
           let to = response.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0, relativeTo: response.url) }),
           to.scheme?.lowercased() == "https", let host = to.host?.lowercased(), to.port == nil {
            secureHosts.insert(host)
            plainHosts.remove(host)
            if host == request.host, WebHelper.path(of: to) == request.path, request.head?.method != "POST" {
                requests[dataTask.taskIdentifier] = nil
                completionHandler(.cancel)
                return ask(request, secure: true)
            }
        }
        // From https:// back to http:// at the same address: the site wants no HTTPS
        if (300..<400).contains(response.statusCode), request.isSecure, !secureHosts.contains(request.host),
           let to = response.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0, relativeTo: response.url) }),
           to.scheme?.lowercased() == "http", to.host?.lowercased() == request.host,
           WebHelper.path(of: to) == request.path, request.head?.method != "POST" {
            plainHosts.insert(request.host)
            requests[dataTask.taskIdentifier] = nil
            completionHandler(.cancel)
            return ask(request, secure: false)
        }
        request.response = response
        let type = response.mimeType?.lowercased() ?? ""
        request.isText = ["text/html", "application/xhtml+xml", "text/css"].contains(type)
        request.isImage = type.hasPrefix("image/") && response.statusCode == 200
        if !request.isText && !request.isImage {
            request.send(status: response.statusCode, fields: fields(of: response, length: response.expectedContentLength))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let request = requests[dataTask.taskIdentifier] else { return }
        if request.isText || request.isImage {
            request.page.append(data)
            if request.page.count > 32 << 20 { dataTask.cancel() }
        } else {
            request.send(data, holding: dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let request = requests.removeValue(forKey: task.taskIdentifier) else { return }
        if request.response == nil, let error = error as? URLError, request.isSecure, !secureHosts.contains(request.host),
           WebHelper.meansNoHTTPS.contains(error.code) {
            plainHosts.insert(request.host)             // the Zune did ask for http://
            return ask(request, secure: false)
        }
        guard let response = request.response, error == nil else {
            return request.hasAnswered ? request.connection.cancel() : request.fail(502, WebHelper.reason(error))
        }
        guard request.isText || request.isImage else { return request.finish() }
        var type = response.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType ?? "text/html"
        var page = request.page
        if request.isText {
            page = simplified(page, isHTML: response.mimeType != "text/css", isModern: request.isSecure)
            type = type.replacingOccurrences(of: "application/xhtml+xml", with: "text/html")
        } else if let picture = WebHelper.picture(page, type: response.mimeType?.lowercased() ?? "") {
            (page, type) = picture
        }
        var fields = self.fields(of: response, length: Int64(page.count))
        fields.append(("Content-Type", type))
        request.send(status: response.statusCode, fields: fields)
        if request.head?.method != "HEAD" { request.send(page) }
        request.finish()
    }

    /// The answer's fields that the Zune gets, without those about the secure
    /// connection or the way the page was packed.
    private func fields(of response: HTTPURLResponse, length: Int64) -> [(String, String)] {
        let dropped: Set<String> = ["connection", "keep-alive", "transfer-encoding", "content-encoding", "content-length",
                                    "set-cookie", "strict-transport-security", "content-security-policy", "alt-svc",
                                    "content-security-policy-report-only", "upgrade", "vary", "link", "report-to", "nel"]
        let isPage = ["text/html", "application/xhtml+xml", "text/css"].contains(response.mimeType?.lowercased() ?? "")
            || (response.mimeType?.lowercased().hasPrefix("image/") ?? false) && response.statusCode == 200
        var result: [(String, String)] = []
        for case let (name as String, value as String) in response.allHeaderFields
        where !dropped.contains(name.lowercased()) && !(isPage && name.lowercased() == "content-type") {
            result.append((name, name.lowercased() == "location" ? plain(value) : value))
        }
        if let url = response.url, let all = response.allHeaderFields as? [String: String] {
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.timeZone = TimeZone(identifier: "GMT")
            date.dateFormat = "EEE, dd-MMM-yyyy HH:mm:ss 'GMT'"
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: all, for: url) {
                var text = "\(cookie.name)=\(cookie.value); path=\(cookie.path)"
                if cookie.domain.hasPrefix(".") { text += "; domain=\(cookie.domain)" }
                if let end = cookie.expiresDate { text += "; expires=\(date.string(from: end))" }
                result.append(("Set-Cookie", text))
            }
        }
        if length >= 0 { result.append(("Content-Length", String(length))) }
        return result
    }

    // MARK: Pages

    /// https:// as http://, remembering the sites.
    private func plain(_ text: String) -> String {
        let link = WebHelper.link
        for match in link.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let host = Range(match.range(at: 1), in: text) { secureHosts.insert(text[host].lowercased()) }
        }
        return text.replacingOccurrences(of: "https://", with: "http://", options: .caseInsensitive)
    }

    /// What the Zune's browser can use of a page.  Bytes stay as they are but
    /// for the ASCII looked for, so the page's character set does not matter.
    private func simplified(_ page: Data, isHTML: Bool, isModern: Bool) -> Data {
        guard var text = String(data: page, encoding: .isoLatin1) else { return page }
        func replace(_ pattern: NSRegularExpression, _ by: String) {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: by)
        }
        if isHTML && isModern {
            // Today's scripts only make a browser of 2009 fail
            replace(WebHelper.script, "")
            replace(WebHelper.noScriptRefresh, "$1")
            replace(WebHelper.noScript, "")
            replace(WebHelper.drawing, "")
            replace(WebHelper.preload, "")
            replace(WebHelper.frame, "")
            // Styles for today's layouts inside a page leave it black or empty;
            // without them there still are text, links and pictures.  Style
            // sheets in files do no such harm: the browser skips what it
            // does not know
            for match in WebHelper.style.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let sheet = Range(match.range, in: text) else { continue }
                text.replaceSubrange(sheet, with: WebHelper.isTooModern(text[sheet]) ? "" : WebHelper.olderStyle(text[sheet]))
            }
        } else if !isHTML && isModern {
            text = WebHelper.olderStyle(text[...])
        }
        return plain(text).data(using: .isoLatin1) ?? page
    }

    private static func pattern(_ text: String) -> NSRegularExpression {
        // The patterns are constants, so this cannot fail
        try! NSRegularExpression(pattern: text, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }
    private static let link = pattern("https://([a-z0-9.-]+)(?![a-z0-9.:-])")
    private static let script = pattern("<script\\b.*?</script\\s*>")
    private static let noScriptRefresh = pattern("(<noscript\\b[^>]*>(?:(?!</noscript).)*?)<meta\\b[^>]*refresh[^>]*>")
    private static let noScript = pattern("</?noscript\\b[^>]*>")
    private static let drawing = pattern("<svg\\b.*?</svg\\s*>")
    private static let preload = pattern("<link\\b[^>]*(?:preload|prefetch|preconnect|manifest)[^>]*>")

    private static let frame = pattern("<(template|iframe)\\b.*?</\\1\\s*>")
    private static let style = pattern("<style\\b.*?</style\\s*>")
    private static let modernStyle = pattern("var\\(\\s*--|display\\s*:\\s*(?:inline-)?(?:flex|grid)|@layer|@container")

    /// Whether a style sheet needs layouts that the Zune's browser lacks
    private static func isTooModern(_ sheet: Substring) -> Bool {
        let sheet = String(sheet)
        return modernStyle.firstMatch(in: sheet, range: NSRange(sheet.startIndex..., in: sheet)) != nil
    }

    private static let lightDark = pattern("light-dark\\(\\s*([^(),]+),[^()]*\\)")
    private static let screenUnit = pattern("(?<![\\w.#-])(\\d*\\.?\\d+)(?:[sld]?)(vh|vw)\\b")

    /// Newer ways to write colors and lengths, as the Zune's browser knows them
    private static func olderStyle(_ sheet: Substring) -> String {
        var text = String(sheet)
        text = lightDark.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        for match in screenUnit.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let all = Range(match.range, in: text), let number = Range(match.range(at: 1), in: text),
                  let unit = Range(match.range(at: 2), in: text), let value = Double(text[number]) else { continue }
            // Hundredths of the Zune's screen, 272 x 480
            text.replaceSubrange(all, with: "\(Int(value * (text[unit].lowercased() == "vh" ? 4.8 : 2.72)))px")
        }
        return text
    }

    /// A picture in a format and size for the Zune, or nil if it is fine.
    private static func picture(_ data: Data, type: String) -> (Data, String)? {
        let largest = 800
        let isKnown = ["image/jpeg", "image/jpg", "image/png", "image/gif", "image/bmp", "image/x-icon",
                       "image/vnd.microsoft.icon"].contains(type)
        if type.contains("svg") {
            guard let drawing = NSImage(data: data), drawing.size.width >= 1, drawing.size.height >= 1 else { return nil }
            let scale = min(1, CGFloat(largest) / max(drawing.size.width, drawing.size.height))
            let width = max(1, Int(drawing.size.width * scale)), height = max(1, Int(drawing.size.height * scale))
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            drawing.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:]).map { ($0, "image/png") }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int,
              let height = about[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if isKnown && max(width, height) <= largest { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: min(largest, max(width, height))]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let isClear = about[kCGImagePropertyHasAlpha] as? Bool ?? false
        let result = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(
            result, (isClear ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(writer) ? (result as Data, isClear ? "image/png" : "image/jpeg") : nil
    }

    // MARK: Addresses

    private static let meansNoHTTPS: Set<URLError.Code> = [
        .cannotConnectToHost, .timedOut, .networkConnectionLost, .secureConnectionFailed, .serverCertificateUntrusted,
        .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
    ]

    /// Whether this is a site's name, not a number, a port or a computer nearby
    private static func isName(_ host: String) -> Bool {
        var address = in_addr()
        return host.contains(".") && !host.contains(":") && !host.hasSuffix(".local") && inet_aton(host, &address) == 0
    }

    private static func host(_ head: WebRequest.Head) -> String? {
        var host = head.fields.first { $0.0.lowercased() == "host" }?.1.lowercased() ?? ""
        if host.hasSuffix(":80") { host.removeLast(3) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_:[]")
        return host.isEmpty || host.unicodeScalars.contains { !allowed.contains($0) } ? nil : host
    }

    private static func isThisMac(_ host: String) -> Bool {
        let name = host.hasPrefix("[") ? host : String(host.prefix { $0 != ":" })
        var address = in_addr()
        // As the system reads it, so that 127.1 and 2130706433 count too
        if inet_aton(name, &address) != 0 {
            let first = UInt32(bigEndian: address.s_addr) >> 24
            return first == 127 || first == 0
        }
        return name.hasPrefix("[") || name == "localhost" || name.hasSuffix(".localhost") || name == "localhost."
    }

    /// As the Zune wrote it if possible; old browsers leave odd characters in.
    private static func url(_ text: String) -> URL? {
        if #available(macOS 14, *) { return URL(string: text, encodingInvalidCharacters: true) }
        return URL(string: text)
    }

    private static func path(of url: URL) -> String {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        return (parts?.percentEncodedPath.isEmpty ?? true ? "/" : parts!.percentEncodedPath)
            + (parts?.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    private static func reason(_ error: Error?) -> String {
        switch (error as? URLError)?.code {
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot:
            return "The site’s certificate is not valid, so this may not be the real site."
        case .cannotFindHost, .dnsLookupFailed: return "There is no site with this name."
        case .notConnectedToInternet: return "The Mac is not connected to the internet."
        case .timedOut: return "The site did not answer in time."
        default: return error?.localizedDescription ?? "The site did not answer."
        }
    }
}

/// One request of the Zune's, and its answer.
private final class WebRequest {
    struct Head {
        var method: String, target: String
        var fields: [(String, String)]
    }

    let connection: NWConnection
    var received = Data()
    private(set) var head: Head?
    private(set) var body = Data()
    var host = "", path = "/"
    var isSecure = false
    var response: HTTPURLResponse?
    var isText = false, isImage = false
    var page = Data()
    private(set) var hasAnswered = false
    private var waiting = 0, isHeld = false

    init(_ connection: NWConnection) { self.connection = connection }

    private var headEnd: Range<Data.Index>? { received.range(of: Data("\r\n\r\n".utf8)) }

    var isComplete: Bool {
        guard let end = headEnd else { return false }
        let text = String(decoding: received[..<end.lowerBound], as: UTF8.self).lowercased()
        let length = text.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        return received.count - end.upperBound >= max(0, length)
    }

    func parse() -> Head? {
        guard let end = headEnd else { return nil }
        var lines = String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.removeFirst().components(separatedBy: " ")
        guard first.count >= 2 else { return nil }
        body = received[end.upperBound...]
        head = Head(method: first[0].uppercased(), target: first[1], fields: lines.compactMap {
            guard let colon = $0.firstIndex(of: ":") else { return nil }
            return (String($0[..<colon]), $0[$0.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        })
        return head
    }

    /// Call `gone` if the Zune hangs up.
    func watch(_ gone: @escaping () -> Void) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: gone()
            default: break
            }
        }
    }

    func send(status: Int, fields: [(String, String)]) {
        hasAnswered = true
        var text = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        for (name, value) in fields { text += "\(name): \(value.filter { $0 != "\r" && $0 != "\n" && $0 != "\r\n" })\r\n" }
        send(Data((text + "Connection: close\r\n\r\n").utf8))
    }

    /// Lets the site wait while the Zune is far behind.
    func send(_ data: Data, holding task: URLSessionTask? = nil) {
        waiting += data.count
        if waiting > 4 << 20, !isHeld, let task {
            isHeld = true
            task.suspend()
        }
        connection.send(content: data, completion: .contentProcessed { [weak self, weak task] _ in
            guard let self else { return }
            self.waiting -= data.count
            if self.isHeld && self.waiting <= 1 << 20 {
                self.isHeld = false
                task?.resume()
            }
        })
    }

    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection] _ in
            // Closing at once could lose what the Zune has not read yet
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
        })
    }

    func fail(_ status: Int, _ reason: String) {
        let text = reason.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let page = Data("""
            <html><head><title>Can’t open this page</title>\
            <meta http-equiv="Content-Type" content="text/html; charset=utf-8"></head>\
            <body><h2>Can’t open this page</h2><p>\(text)</p></body></html>
            """.utf8)
        send(status: status, fields: [("Content-Type", "text/html; charset=utf-8"), ("Content-Length", String(page.count))])
        send(page)
        finish()
    }
}
