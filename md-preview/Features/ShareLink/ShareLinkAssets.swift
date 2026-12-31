//
//  ShareLinkAssets.swift
//  md-preview
//
//  Finds the images a rendered document uses, so a share can carry them:
//  files inside the document's folder, and images from the web, downloaded
//  when the link is made. Kept free of AppKit so the SPM helper tests can
//  exercise it without a GUI host.
//

import Darwin
import Foundation

nonisolated enum ShareLinkAssets {

    /// File extension to MIME type; `SharePayload` accepts exactly these types.
    static let mediaTypes: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "webp": "image/webp", "avif": "image/avif", "svg": "image/svg+xml",
    ]

    // A `>` inside a quoted value (alt="a > b") does not end the tag.
    private static let imgTag = try! NSRegularExpression(
        pattern: #"<img\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, options: [.caseInsensitive])

    /// One attribute: a name and an optional double-quoted, single-quoted,
    /// or unquoted value. Read one after another from the tag's start, so
    /// text inside a quoted value (alt="a src=b.png") is never a name.
    private static let attribute = try! NSRegularExpression(
        // An unquoted value runs to whitespace or `>`, as HTML reads it,
        // so `src=img/a.png?v=1` keeps its `=`.
        pattern: #"([^\s"'=<>/`]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>][^\s>]*)))?"#)

    private static let characterReference = try! NSRegularExpression(
        pattern: #"&(?:#[xX]([0-9a-fA-F]{1,6})|#([0-9]{1,7})|(amp|quot|apos|lt|gt));"#)

    /// HTML that the preview never shows: comments and the contents of
    /// elements that do not render. An image written there must not be
    /// uploaded with the share without the user ever seeing it.
    private static let inertHTML = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?(?:-->|$)|<(script|style|template|textarea|noscript|title|xmp)\b[\s\S]*?</\1\s*>"#,
        options: [.caseInsensitive])

    /// The images `articleHTML` shows by relative path, read from
    /// `directory`. Each asset keeps the path the document uses for it.
    static func collect(articleHTML html: String,
                        directory: URL,
                        reader: (URL) throws -> Data = { try Data(contentsOf: $0) })
        -> [SharePayload.Asset] {
        let base = directory.standardizedFileURL
        let root = base.resolvingSymlinksInPath()
        var seen = Set<String>()
        var assets: [SharePayload.Asset] = []

        for src in shownImageSources(in: html) {
            guard let source = decodedRelativeSource(src) else { continue }

            // The authored path names the asset, because the HTML refers to
            // it by that name; the resolved file decides confinement and is
            // what gets read, so a symlink cannot reach outside the folder.
            let authored = base.appendingPathComponent(source).standardizedFileURL
            let file = authored.resolvingSymlinksInPath()
            guard authored != base, authored.isDescendantOrSame(of: base),
                  file != root, file.isDescendantOrSame(of: root),
                  let type = mediaTypes[file.pathExtension.lowercased()]
            else { continue }
            let path = String(authored.path.dropFirst(base.path.count + 1))
            guard seen.insert(path).inserted, let data = try? reader(file) else { continue }
            assets.append(.init(path: path, type: type, data: data))
        }
        return assets
    }

    /// The `http(s)` addresses of the images `articleHTML` shows, each once,
    /// with character references decoded as the browser reads them.
    /// At most the first `maxWebImages`, so Share as Link does not wait on
    /// every image of a page with hundreds of them.
    static func webImageSources(articleHTML html: String) -> [String] {
        var seen = Set<String>()
        return Array(shownImageSources(in: html)
            .map(decodingCharacterReferences)
            .filter { SharePayload.isWebSource($0) && seen.insert($0).inserted }
            .prefix(maxWebImages))
    }

    static let maxWebImages = 50

    /// The largest web image that can fit. base64 makes an image a third
    /// larger in the JSON, but DEFLATE takes most of that back, so an image
    /// costs the envelope about its own size.
    static let maxWebImageBytes = ShareLinkCrypto.maxEnvelopeBytes

    /// The asset lists to seal, most first: the local images and as many
    /// web images as fit by size (about its own size each, see
    /// `maxWebImageBytes`), the largest left out first; then the local
    /// images alone; then none. Sealing still checks the real size.
    static func assetsToTry(_ assets: [SharePayload.Asset]) -> [[SharePayload.Asset]] {
        let local = assets.filter { $0.source == nil }
        let size = { (assets: [SharePayload.Asset]) in assets.reduce(0) { $0 + $1.data.count } }
        var web = assets.filter { $0.source != nil }.sorted { $0.data.count < $1.data.count }
        while !web.isEmpty, size(local) + size(web) > ShareLinkCrypto.maxEnvelopeBytes {
            web.removeLast()
        }
        let kept = Set(web.map(\.path))
        let first = assets.filter { $0.source == nil || kept.contains($0.path) }
        var lists = [first]
        if first.count > local.count { lists.append(local) }
        if !local.isEmpty { lists.append([]) }
        return lists
    }

    /// MIME type to the extension a web image's asset gets.
    private static let extensionForType = Dictionary(mediaTypes.map { ($0.value, $0.key) }, uniquingKeysWith: min)

    private static let maxParallelDownloads = 6

    /// Downloads the web images, six at a time. Each asset keeps the address
    /// the document uses, under web/1.png and so on (another folder name
    /// when the document has its own web/ folder). An image that fails, is
    /// too large, or is not a supported type stays out; the web viewer
    /// shows its description instead. Only `budget` bytes of images are
    /// kept: past it, the largest is dropped as each download finishes, so
    /// memory stays near what the share can carry (see `assetsToTry`).
    static func downloadWebImages(
        _ sources: [String],
        takenPaths: Set<String>,
        budget: Int = ShareLinkCrypto.maxEnvelopeBytes,
        fetch: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = fetchWebImage
    ) async -> [SharePayload.Asset] {
        // The local images already fill the share: nothing more can go in.
        guard budget > 0 else { return [] }
        var folder = "web"
        while takenPaths.contains(where: { $0 == folder || $0.hasPrefix(folder + "/") }) { folder += "_" }
        let webFolder = folder
        let download: @Sendable (Int) async -> (Int, SharePayload.Asset?) = { index in
            (index, await webImage(sources[index], path: "\(webFolder)/\(index + 1)", fetch: fetch))
        }
        var slots = [SharePayload.Asset?](repeating: nil, count: sources.count)
        var kept = 0
        await withTaskGroup(of: (Int, SharePayload.Asset?).self) { group in
            var next = min(maxParallelDownloads, sources.count)
            for index in 0..<next { group.addTask { await download(index) } }
            for await (index, asset) in group {
                slots[index] = asset
                kept += asset?.data.count ?? 0
                while kept > budget, let largest = slots.indices.max(by: {
                    (slots[$0]?.data.count ?? 0) < (slots[$1]?.data.count ?? 0)
                }), let dropped = slots[largest] {
                    kept -= dropped.data.count
                    slots[largest] = nil
                }
                guard next < sources.count else { continue }
                let index = next
                next += 1
                group.addTask { await download(index) }
            }
        }
        return slots.compactMap { $0 }
    }

    /// The image at `source` as an asset at `path` plus its extension, or
    /// nil when it cannot go in the share.
    private static func webImage(
        _ source: String, path: String,
        fetch: @Sendable (URL) async throws -> (Data, URLResponse)
    ) async -> SharePayload.Asset? {
        guard let url = SecureWebAddress.url(source), let fetched = try? await fetch(url) else { return nil }
        let (data, response) = fetched
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              !data.isEmpty, data.count <= maxWebImageBytes,
              let type = webImageType(response: response, url: url, data: data),
              let fileExtension = extensionForType[type]
        else { return nil }
        return .init(path: "\(path).\(fileExtension)", type: type, data: data, source: source)
    }

    /// One image from the web. It reads no body for an error status, and
    /// stops reading as soon as the image is larger than any share can carry.
    @Sendable static func fetchWebImage(_ url: URL) async throws -> (Data, URLResponse) {
        try await ShareLinkWebImageLoader().load(url)
    }

    /// Server types that say nothing about the content.
    private static let genericTypes: Set<String> = ["", "application/octet-stream", "binary/octet-stream"]

    /// The image's type from the server, or from its address's extension
    /// when the server gives none or a generic one; nil otherwise, so an
    /// error page served for a .png address is not taken for an image.
    private static func webImageType(response: URLResponse, url: URL, data: Data) -> String? {
        let type = response.mimeType?.lowercased() ?? ""
        if SharePayload.allowedAssetTypes.contains(type) { return type }
        guard genericTypes.contains(type), let inferred = mediaTypes[url.pathExtension.lowercased()] else {
            return nil
        }
        let matches: Bool = switch inferred {
        case "image/jpeg": data.starts(with: [0xff, 0xd8, 0xff])
        case "image/png": data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        case "image/gif": data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8)
        case "image/webp": data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8)
        case "image/avif": data.dropFirst(4).starts(with: "ftypavif".utf8) || data.dropFirst(4).starts(with: "ftypavis".utf8)
        default: false
        }
        return matches ? inferred : nil
    }

    /// The `src` of each image the preview shows, as written in the HTML.
    private static func shownImageSources(in html: String) -> [String] {
        let html = inertHTML.stringByReplacingMatches(
            in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "")
        return imgTag.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let tagRange = Range(match.range, in: html),
                  let attributes = attributes(ofTag: String(html[tagRange])),
                  attributes["hidden"] == nil
            else { return nil }
            return attributes["src"]
        }
    }

    /// The tag's attributes by lowercased name, the first of each name
    /// winning as in HTML. Nil when the tag has text no attribute accounts
    /// for, such as an unclosed quote: the browser may read that tag
    /// differently, so its image is not uploaded.
    private static func attributes(ofTag tag: String) -> [String: String]? {
        let body = tag.dropFirst(4).dropLast() // "<img" and ">"
        let text = String(body)
        var attributes: [String: String] = [:]
        var cursor = text.startIndex
        for match in attribute.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text),
                  text[cursor..<whole.lowerBound].allSatisfy({ $0.isWhitespace || $0 == "/" }),
                  let name = Range(match.range(at: 1), in: text)
            else { return nil }
            cursor = whole.upperBound
            let value = [2, 3, 4].lazy.compactMap { Range(match.range(at: $0), in: text) }.first
            let key = text[name].lowercased()
            if attributes[key] == nil { attributes[key] = value.map { String(text[$0]) } ?? "" }
        }
        guard text[cursor...].allSatisfy({ $0.isWhitespace || $0 == "/" }) else { return nil }
        return attributes
    }

    /// The percent-decoded path of a relative `src`, without its query or
    /// fragment. Nil for URLs with a scheme, absolute paths, and `//host`.
    private static func decodedRelativeSource(_ source: String) -> String? {
        let unescaped = decodingCharacterReferences(source)
        guard !unescaped.isEmpty, !unescaped.hasPrefix("/"), !unescaped.hasPrefix("#"),
              let components = URLComponents(string: unescaped),
              components.scheme == nil, components.host == nil
        else { return nil }
        let path = components.percentEncodedPath.removingPercentEncoding ?? components.path
        return path.isEmpty ? nil : path
    }

    /// Numeric (`&#32;`, `&#x2F;`) and the common named references, in one
    /// pass, as an HTML parser reads them: `&#38;quot;` stays `&quot;`.
    private static func decodingCharacterReferences(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "quot": "\"", "apos": "'", "lt": "<", "gt": ">"]
        let result = NSMutableString(string: text)
        for match in characterReference.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let replacement: String?
            if let name = Range(match.range(at: 3), in: text) {
                replacement = named[String(text[name])]
            } else {
                let hex = match.range(at: 1).location != NSNotFound
                replacement = Range(match.range(at: hex ? 1 : 2), in: text)
                    .flatMap { UInt32(text[$0], radix: hex ? 16 : 10) }
                    .flatMap(Unicode.Scalar.init)
                    .map { String(Character($0)) }
            }
            if let replacement { result.replaceCharacters(in: match.range, with: replacement) }
        }
        return result as String
    }
}

nonisolated enum ShareLinkWebAddress {
    private enum IPAddress {
        case v4([UInt8])
        case v6([UInt8])

        init?(_ text: String) {
            var v4 = in_addr()
            if text.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
                self = .v4(withUnsafeBytes(of: v4) { Array($0) })
                return
            }
            var v6 = in6_addr()
            if text.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
                self = .v6(withUnsafeBytes(of: v6) { Array($0) })
                return
            }
            return nil
        }

        var isPublic: Bool {
            switch self {
            case .v4(let bytes):
                guard bytes.count == 4 else { return false }
                let first = bytes[0]
                let second = bytes[1]
                let third = bytes[2]
                if first == 0 || first == 10 || first == 127 || first >= 224 { return false }
                if first == 100 && (64...127).contains(second) { return false }
                if first == 169 && second == 254 { return false }
                if first == 172 && (16...31).contains(second) { return false }
                if first == 192 && second == 0 && (third == 0 || third == 2) { return false }
                if first == 192 && second == 88 && third == 99 { return false }
                if first == 192 && second == 168 { return false }
                if first == 198 && (second == 18 || second == 19) { return false }
                if first == 198 && second == 51 && third == 100 { return false }
                if first == 203 && second == 0 && third == 113 { return false }
                return true
            case .v6(let bytes):
                guard bytes.count == 16 else { return false }
                if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                    return IPAddress.v4(Array(bytes.suffix(4))).isPublic
                }
                let nat64 = [0x00, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8)
                if bytes.prefix(12).elementsEqual(nat64) {
                    return IPAddress.v4(Array(bytes.suffix(4))).isPublic
                }
                if bytes.prefix(6).elementsEqual([0x00, 0x64, 0xff, 0x9b, 0x00, 0x01]) { return false }
                guard bytes[0] & 0xe0 == 0x20 else { return false }
                if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] < 0x02 { return false }
                if bytes.prefix(4).elementsEqual([0x20, 0x01, 0x0d, 0xb8]) { return false }
                if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
                if bytes[0] == 0x3f && bytes[1] & 0xf0 == 0xf0 { return false }
                return true
            }
        }
    }

    static func isPublicIPAddress(_ address: String) -> Bool {
        IPAddress(address)?.isPublic == true
    }

    static func arePublic(_ addresses: [String?]) -> Bool {
        !addresses.isEmpty && addresses.allSatisfy { $0.map(isPublicIPAddress) == true }
    }

    static func isPublic(_ url: URL) -> Bool {
        isPublic(url, resolver: resolvedAddresses)
    }

    static func isPublic(_ url: URL, resolver: @Sendable (String) -> [String]?) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              var host = components.host?.lowercased(), !host.isEmpty
        else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        let localNames = ["localhost", "local", "internal", "home.arpa"]
        guard !localNames.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) else { return false }
        guard IPAddress(host) != nil || host.contains(".") else { return false }
        guard let addresses = resolver(host), !addresses.isEmpty else { return false }
        return addresses.allSatisfy(isPublicIPAddress)
    }

    private static func resolvedAddresses(_ host: String) -> [String]? {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var addresses: [String] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let item = current {
            if let address = item.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, item.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    addresses.append(String(cString: buffer))
                }
            }
            current = item.pointee.ai_next
        }
        return addresses.isEmpty ? nil : addresses
    }
}

private nonisolated final class ShareLinkWebImageLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
    private var response: URLResponse?
    private var received = Data()
    private var failure: URLError?
    private var connectionsArePublic: Bool?
    private var cancelled = false

    func load(_ url: URL) async throws -> (Data, URLResponse) {
        guard ShareLinkWebAddress.isPublic(url) else { throw URLError(.unsupportedURL) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpCookieStorage = nil
                configuration.urlCache = nil
                configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
                configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = 20
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: url)
                let start = lock.withLock {
                    guard !cancelled else { return false }
                    self.session = session
                    self.continuation = continuation
                    return true
                }
                guard start else {
                    session.invalidateAndCancel()
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        let completion: (CheckedContinuation<(Data, URLResponse), any Error>, URLSession)? = lock.withLock {
            cancelled = true
            guard let continuation, let session else { return nil }
            self.continuation = nil
            self.session = nil
            return (continuation, session)
        }
        guard let completion else { return }
        completion.1.invalidateAndCancel()
        completion.0.resume(throwing: URLError(.cancelled))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, ShareLinkWebAddress.isPublic(url) else {
            lock.withLock { failure = failure ?? URLError(.unsupportedURL) }
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            lock.withLock { failure = failure ?? URLError(.badServerResponse) }
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= ShareLinkAssets.maxWebImageBytes else {
            lock.withLock { failure = failure ?? URLError(.dataLengthExceedsMaximum) }
            completionHandler(.cancel)
            return
        }
        let accept = lock.withLock {
            guard failure == nil, !cancelled else { return false }
            self.response = response
            return true
        }
        completionHandler(accept ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooLarge = lock.withLock {
            guard failure == nil, !cancelled else { return true }
            guard data.count <= ShareLinkAssets.maxWebImageBytes - received.count else {
                failure = URLError(.dataLengthExceedsMaximum)
                return true
            }
            received.append(data)
            return false
        }
        if tooLarge { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        let addresses = metrics.transactionMetrics.map { transaction in
            transaction.isProxyConnection ? nil : transaction.remoteAddress
        }
        lock.withLock { connectionsArePublic = ShareLinkWebAddress.arePublic(addresses) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: (any Error)?) {
        let completion: (CheckedContinuation<(Data, URLResponse), any Error>, URLSession,
                         Result<(Data, URLResponse), any Error>)? = lock.withLock {
            guard let continuation, let session = self.session else { return nil }
            self.continuation = nil
            self.session = nil
            let result: Result<(Data, URLResponse), any Error>
            if let failure {
                result = .failure(failure)
            } else if let error {
                result = .failure(error)
            } else if connectionsArePublic != true {
                result = .failure(URLError(.cannotConnectToHost))
            } else if let response {
                result = .success((received, response))
            } else {
                result = .failure(URLError(.badServerResponse))
            }
            return (continuation, session, result)
        }
        guard let completion else { return }
        completion.1.finishTasksAndInvalidate()
        completion.0.resume(with: completion.2)
    }
}
