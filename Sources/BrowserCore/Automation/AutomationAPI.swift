import Foundation

/// The local automation API: profiles started, stopped, opened on an address and their cookies
/// read and written by a script on this Mac — curl, Python, `scripts/pbctl` — as the app's own
/// buttons do. docs/AUTOMATION_API.md describes it for its users.
///
/// Off unless turned on. It listens on the loopback address only, one request per connection,
/// and answers only a request that
///   * carries the token (`Authorization: Bearer <token>`), compared in constant time: other
///     programs of this user cannot drive the profiles without it;
///   * names this listener in `Host` (127.0.0.1, localhost or [::1] with its port): a web page
///     that points a name of its own at 127.0.0.1 (DNS rebinding) is refused;
///   * comes from no web page: a browser sends `Origin` with every cross-origin request and
///     `Sec-Fetch-Site` with every request to 127.0.0.1, so one that has either is refused before
///     the token is looked at (`AutomationGate.isFromWebPage`), and no answer carries a CORS
///     header for a page to read.
/// Nothing it answers holds a secret: a profile's proxy is its kind, host and port, never its
/// credentials; cookies, which are a session's secret, only when asked for by name.
public enum AutomationHTTP {
    public static let maximumHeaderBytes = 16 * 1024
    /// A cookie file being imported is the largest body there is.
    public static let maximumBodyBytes = 8 * 1024 * 1024

    public struct Request: Equatable, Sendable {
        public var method: String
        /// The path, percent-decoded segment by segment by the router, without the query.
        public var path: String
        public var query: [String: String]
        /// Header names in lower case.
        public var headers: [String: String]
        public var body: Data
        /// The header lines as they came, in order: the name as the client wrote it, the value
        /// ("What sites see" compares the order a browser sends them in).
        public var headerLines: [[String]]

        public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data(),
                    headerLines: [[String]] = []) {
            self.method = method
            self.path = path
            self.query = query
            self.headers = headers
            self.body = body
            self.headerLines = headerLines
        }
    }

    public enum Parsed: Equatable, Sendable {
        /// More bytes are needed.
        case incomplete
        case request(Request)
        /// Not a request this API takes: answer `response` and close.
        case invalid(Response)
    }

    public struct Response: Equatable, Sendable {
        public var status: Int
        public var contentType: String
        public var body: Data

        public init(status: Int, contentType: String = "application/json", body: Data) {
            self.status = status
            self.contentType = contentType
            self.body = body
        }

        /// `{"error": code, "message": message}`.
        public static func error(_ status: Int, _ code: String, _ message: String) -> Response {
            json(status, ["error": code, "message": message])
        }

        public static func json<T: Encodable>(_ status: Int, _ value: T) -> Response {
            let encoder = JSONEncoder()
            // An address reads as one (`http://…`, not `http:\/\/…`): scripts compare it as text.
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
            return Response(status: status, body: body + Data("\n".utf8))
        }

        /// The bytes on the wire. No CORS header, nothing cached, and the connection closes.
        public func serialized() -> Data {
            var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
            head += "Cache-Control: no-store\r\n"
            head += "X-Content-Type-Options: nosniff\r\n"
            head += "Connection: close\r\n\r\n"
            return Data(head.utf8) + body
        }

        static func reason(_ status: Int) -> String {
            switch status {
            case 200: return "OK"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 409: return "Conflict"
            case 411: return "Length Required"
            case 413: return "Payload Too Large"
            case 431: return "Request Header Fields Too Large"
            case 500: return "Internal Server Error"
            case 503: return "Service Unavailable"
            default: return "Status"
            }
        }
    }

    /// Reads one request from the bytes received so far.
    public static func parse(_ data: Data) -> Parsed {
        switch parseHead(data) {
        case .incomplete: return .incomplete
        case .invalid(let response): return .invalid(response)
        case .head(var request, let offset, let length):
            let bytes = data.dropFirst(offset)
            guard bytes.count >= length else { return .incomplete }
            request.body = Data(bytes.prefix(length))
            return .request(request)
        }
    }

    public enum ParsedHead {
        case incomplete
        case invalid(Response)
        case head(Request, bodyOffset: Int, bodyLength: Int)
    }

    /// Returns a bodyless request as soon as the headers arrive, so the listener can authorize
    /// the caller before reading the rest of an upload.
    public static func parseHead(_ data: Data) -> ParsedHead {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: separator) else {
            if data.count <= maximumHeaderBytes { return .incomplete }
            // The final CRLF can span reads, including at the header-size limit.
            let excess = data.count - maximumHeaderBytes
            if excess < separator.count, (excess..<separator.count).contains(where: {
                data.suffix($0).elementsEqual(separator.prefix($0))
            }) { return .incomplete }
            return .invalid(.error(431, "headers_too_large", "The request's headers are too large."))
        }
        guard end.lowerBound - data.startIndex <= maximumHeaderBytes else {
            return .invalid(.error(431, "headers_too_large", "The request's headers are too large."))
        }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .invalid(.error(400, "bad_request", "The request is not text."))
        }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1."), !requestLine[0].isEmpty,
              requestLine[1].hasPrefix("/") else {
            return .invalid(.error(400, "bad_request", "Not an HTTP/1.1 request."))
        }
        var headers: [String: String] = [:]
        var headerLines: [[String]] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(.error(400, "bad_request", "A header line has no name."))
            }
            let written = line[..<colon].trimmingCharacters(in: .whitespaces)
            let name = written.lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headerLines.append([written, value])
            guard !name.isEmpty, !name.contains(" ") else {
                return .invalid(.error(400, "bad_request", "A header name is not valid."))
            }
            // Two of these would leave which one counts to whoever reads it.
            if headers[name] != nil, ["host", "authorization", "content-length", "origin"].contains(name) {
                return .invalid(.error(400, "bad_request", "The \(name) header is given twice."))
            }
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        if headers["transfer-encoding"] != nil {
            return .invalid(.error(411, "length_required", "Send the body with a Content-Length."))
        }
        var length = 0
        if let declared = headers["content-length"] {
            guard let value = Int(declared), value >= 0 else {
                return .invalid(.error(400, "bad_request", "Content-Length is not a number."))
            }
            length = value
        }
        guard length <= maximumBodyBytes else {
            return .invalid(.error(413, "payload_too_large", "The body is larger than \(maximumBodyBytes) bytes."))
        }
        let target = String(requestLine[1])
        let path: String, queryText: String
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            queryText = String(target[target.index(after: mark)...])
        } else {
            path = target
            queryText = ""
        }
        var query: [String: String] = [:]
        for pair in queryText.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "") : ""
            query[name] = value
        }
        let request = Request(method: String(requestLine[0]).uppercased(), path: path, query: query, headers: headers, headerLines: headerLines)
        return .head(request, bodyOffset: end.upperBound - data.startIndex, bodyLength: length)
    }

    /// The answer to a connection the listener has no room for, from the first bytes it sent (the
    /// request line is in them): nothing was done, send it again. Under `/wd/` the WebDriver
    /// protocol's own error — "unknown error", whose status is 500 (the protocol has no "busy", and
    /// Selenium's Python client takes a status above 500 for a success) — else the API's `503 busy`.
    public static func busy(firstBytes: Data) -> Response {
        let message = "Too many requests are arriving at once; this one was not acted on. Send it again in a moment."
        let line = String(decoding: firstBytes.prefix(while: { $0 != 0x0D && $0 != 0x0A }), as: UTF8.self)
        let parts = line.split(separator: " ")
        if parts.count >= 2, WebDriverRoute.handles(String(parts[1])) {
            let error = WebDriverError("unknown error", 500, message)
            return Response(status: error.status, contentType: "application/json; charset=utf-8", body: error.body)
        }
        return .error(503, "busy", message)
    }
}

/// Whether the API is on, where it listens and the token it asks for. This Mac's, kept in the
/// vault's device settings (`DeviceSettings.automation`), never synced.
public struct AutomationSettings: Codable, Equatable, Sendable {
    public static let defaultPort = 50_777
    public static let ports = 1024...65535

    public var isEnabled: Bool
    public var port: Int
    public var token: String

    public init(isEnabled: Bool = false, port: Int = AutomationSettings.defaultPort, token: String = AutomationSettings.newToken()) {
        self.isEnabled = isEnabled
        self.port = port
        self.token = token
    }

    /// 32 random bytes, base64url without padding: 43 characters.
    public static func newToken() -> String {
        secureRandomBytes(32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What a request must be before the API acts on it (`AutomationHTTP`).
public enum AutomationGate {
    /// The refusal to send instead of acting on `request`, or nil when it may be acted on.
    public static func refusal(of request: AutomationHTTP.Request, token: String, port: Int) -> AutomationHTTP.Response? {
        // A web page's request, whatever else it carries.
        if isFromWebPage(request) {
            return .error(403, "forbidden", "Requests from web pages are refused.")
        }
        let host = request.headers["host"]?.lowercased() ?? ""
        guard ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"].contains(host) else {
            return .error(403, "forbidden", "The Host header must name this listener (127.0.0.1:\(port)).")
        }
        let given = request.headers["authorization"] ?? ""
        guard given.hasPrefix("Bearer "), sameSecret(String(given.dropFirst("Bearer ".count)), token), !token.isEmpty else {
            return .error(401, "unauthorized", "The token is missing or wrong (Authorization: Bearer <token>).")
        }
        return nil
    }

    /// The same for a WebDriver address, whose token is in its path (a WebDriver client sends no
    /// header of ours): a web page's request and another Host are refused; the token is the
    /// caller's to compare (`tokenMatches`) once the path is read.
    public static func webDriverRefusal(of request: AutomationHTTP.Request, port: Int) -> WebDriverError? {
        if isFromWebPage(request) {
            return WebDriverError("unknown error", 403, "Requests from web pages are refused.")
        }
        let host = request.headers["host"]?.lowercased() ?? ""
        guard ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"].contains(host) else {
            return WebDriverError("unknown error", 403, "The Host header must name this listener (127.0.0.1:\(port)).")
        }
        return nil
    }

    /// Whether `request` was made by a browser for a web page: it carries `Origin` (a page's fetch to
    /// another origin, any POST of a page's), or the fetch metadata a browser adds — `Sec-Fetch-Site`
    /// and the rest of the `Sec-Fetch-*` set, which Safari, Chrome and Firefox send on every request
    /// to 127.0.0.1 (a trustworthy address). `Sec-Fetch-Mode` on its own is not a browser's mark:
    /// Node's built-in fetch (undici), and so WebdriverIO, sends that one header of the set on every
    /// request, and a browser never sends it without `Sec-Fetch-Site`.
    public static func isFromWebPage(_ request: AutomationHTTP.Request) -> Bool {
        if request.headers["origin"] != nil { return true }
        return request.headers.keys.contains { $0.hasPrefix("sec-fetch-") && $0 != "sec-fetch-mode" }
    }

    /// Whether `given` is the API's token, compared in a time that does not depend on where they differ.
    public static func tokenMatches(_ given: String, _ token: String) -> Bool {
        !token.isEmpty && sameSecret(given, token)
    }

    /// Equal, in a time that does not depend on where they differ.
    static func sameSecret(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var difference = UInt8(x.count == y.count ? 0 : 1)
        for index in 0..<max(x.count, y.count) {
            difference |= (index < x.count ? x[index] : 0) ^ (index < y.count ? y[index] : 0)
        }
        return difference == 0
    }
}

/// A scenario to run through the API: its text, or the name of a saved one, and its parameters.
public struct ScenarioRunSpec: Equatable, Sendable {
    public var source: String?
    public var scenario: String?
    public var parametersJSON: String

    public init(source: String?, scenario: String?, parametersJSON: String = "{}") {
        self.source = source
        self.scenario = scenario
        self.parametersJSON = parametersJSON
    }
}

/// What a request asks for. A profile is named by its id or by its exact name.
/// A profile the API is asked to make (`POST /v1/profiles`): by default a temporary one — it keeps
/// nothing between launches — with the proxy given, started at once when asked. The one-call way
/// to a fresh browser for a script: make it, take its WebDriver address, use it. It is not deleted
/// by the API: deleting a profile is the person's alone (scripts/check_deletion_paths.py); a
/// temporary profile has nothing to delete but its line in the list.
public struct AutomationNewProfile: Equatable, Sendable {
    /// Nil: "Temporary 2", "Temporary 3"… (`ProfileClone.names`).
    public var name: String?
    public var ephemeral: Bool
    public var proxy: ProxySettings?
    public var start: Bool
    /// Started with a window of its own (false: out of sight, as a warm-up).
    public var window: Bool

    public init(name: String? = nil, ephemeral: Bool = true, proxy: ProxySettings? = nil, start: Bool = false, window: Bool = true) {
        self.name = name
        self.ephemeral = ephemeral
        self.proxy = proxy
        self.start = start
        self.window = window
    }

    /// The request's body: `{"name", "temporary" (default true), "proxy": "socks5://user:pass@host:port",
    /// "start" (default false), "window" (default true)}`.
    static func read(_ body: [String: Any]) -> Result<AutomationNewProfile, AutomationRefusal> {
        func bad(_ message: String) -> Result<AutomationNewProfile, AutomationRefusal> {
            .failure(AutomationRefusal(.error(400, "bad_request", message)))
        }
        var request = AutomationNewProfile()
        if let value = body["name"] {
            guard let name = value as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  name.trimmingCharacters(in: .whitespacesAndNewlines).count <= 128 else { return bad("name is 1–128 characters.") }
            request.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let flags: [(String, WritableKeyPath<AutomationNewProfile, Bool>)] = [("temporary", \.ephemeral), ("start", \.start), ("window", \.window)]
        for (key, keyPath) in flags {
            guard let value = body[key] else { continue }
            guard let flag = value as? Bool else { return bad("\(key) is true or false.") }
            request[keyPath: keyPath] = flag
        }
        if let value = body["proxy"] {
            guard let text = value as? String else { return bad("proxy is text: scheme://user:password@host:port.") }
            switch ProxyListImport.readField(text) {
            case .proxy(let line) where line.kindGiven:
                request.proxy = line.proxy
            case .proxy:
                return bad("Give the proxy's scheme (socks5://, http:// or https://): its type is not guessed here.")
            case .empty:
                break
            case .problem, .several:
                return bad("proxy is one proxy: scheme://user:password@host:port.")
            }
        }
        return .success(request)
    }
}

public enum AutomationRoute: Equatable, Sendable {
    case listProfiles
    /// Make a profile (`AutomationNewProfile`), and start it when asked.
    case create(AutomationNewProfile)
    case profile(String)
    /// `window`: false starts it out of sight, as a warm-up does.
    case start(String, window: Bool)
    case stop(String)
    /// Another window of a running profile, on `url` (http or https).
    case open(String, url: URL)
    case exportCookies(String, CookieExport.Format)
    /// The body: any cookie file the app imports (`CookieImporter`).
    case importCookies(String, Data)
    /// Run a scenario on the running profile (docs/AUTOMATION.md): its text, or a saved one by name.
    case runScenario(String, ScenarioRunSpec)
    /// The profile's last run: running or how it ended, and its log.
    case scenarioState(String)
    case stopScenario(String)

    /// The route of `request`, or the answer for one that names none.
    public static func of(_ request: AutomationHTTP.Request) -> Result<AutomationRoute, AutomationRefusal> {
        let segments = request.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map {
            String($0).removingPercentEncoding ?? String($0)
        }
        guard segments.first == "v1", segments.count >= 2, segments[1] == "profiles" else {
            return .failure(AutomationRefusal(.error(404, "not_found", "No such endpoint; see docs/AUTOMATION_API.md.")))
        }
        var rest = Array(segments.dropFirst(2))
        if rest.last == "" { rest.removeLast() }
        func only(_ method: String, _ route: () -> Result<AutomationRoute, AutomationRefusal>) -> Result<AutomationRoute, AutomationRefusal> {
            request.method == method ? route()
                : .failure(AutomationRefusal(.error(405, "method_not_allowed", "Use \(method) here.")))
        }
        switch rest.count {
        case 0:
            if request.method == "POST" {
                guard let body = object(request.body) else { return .failure(badJSON) }
                return AutomationNewProfile.read(body).map { .create($0) }
            }
            return only("GET") { .success(.listProfiles) }
        case 1 where !rest[0].isEmpty:
            return only("GET") { .success(.profile(rest[0])) }
        case 2 where !rest[0].isEmpty:
            let profile = rest[0]
            switch rest[1] {
            case "start":
                return only("POST") {
                    guard let body = object(request.body) else { return .failure(badJSON) }
                    return .success(.start(profile, window: body["window"] as? Bool ?? true))
                }
            case "stop":
                return only("POST") { .success(.stop(profile)) }
            case "open":
                return only("POST") {
                    guard let body = object(request.body), let text = body["url"] as? String,
                          let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !(url.host ?? "").isEmpty else {
                        return .failure(AutomationRefusal(.error(400, "bad_request", "Give {\"url\": \"https://…\"}: an http or https address.")))
                    }
                    return .success(.open(profile, url: url))
                }
            case "scenario":
                if request.method == "GET" { return .success(.scenarioState(profile)) }
                return only("POST") {
                    guard let body = object(request.body) else { return .failure(badJSON) }
                    let source = body["source"] as? String, saved = body["scenario"] as? String
                    guard (source != nil) != (saved != nil), !(source ?? saved ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return .failure(AutomationRefusal(.error(400, "bad_request",
                            "Give {\"source\": \"…JavaScript…\"} or {\"scenario\": \"a saved scenario's name\"}, and optionally \"params\": {…}.")))
                    }
                    var parametersJSON = "{}"
                    if let parameters = body["params"] {
                        guard parameters is [String: Any], let data = try? JSONSerialization.data(withJSONObject: parameters),
                              let text = String(data: data, encoding: .utf8) else {
                            return .failure(AutomationRefusal(.error(400, "bad_request", "params is a JSON object.")))
                        }
                        parametersJSON = text
                    }
                    return .success(.runScenario(profile, ScenarioRunSpec(source: source, scenario: saved, parametersJSON: parametersJSON)))
                }
            case "cookies":
                if request.method == "GET" {
                    guard let format = cookieFormat(request.query["format"]) else {
                        return .failure(AutomationRefusal(.error(400, "bad_request", "format is netscape, extension or playwright.")))
                    }
                    return .success(.exportCookies(profile, format))
                }
                return only("POST") {
                    request.body.isEmpty
                        ? .failure(AutomationRefusal(.error(400, "bad_request", "Send the cookie file as the body.")))
                        : .success(.importCookies(profile, request.body))
                }
            default:
                break
            }
        case 3 where !rest[0].isEmpty && rest[1] == "scenario" && rest[2] == "stop":
            return only("POST") { .success(.stopScenario(rest[0])) }
        default:
            break
        }
        return .failure(AutomationRefusal(.error(404, "not_found", "No such endpoint; see docs/AUTOMATION_API.md.")))
    }

    /// The default is Playwright's, which Puppeteer takes as well.
    static func cookieFormat(_ name: String?) -> CookieExport.Format? {
        switch name?.lowercased() {
        case nil, "", "playwright": return .playwright
        case "netscape", "txt": return .netscape
        case "extension", "json": return .extensionJSON
        default: return nil
        }
    }

    /// An empty body reads as `{}`.
    private static func object(_ body: Data) -> [String: Any]? {
        if body.isEmpty || body.allSatisfy({ [0x20, 0x0A, 0x0D, 0x09].contains($0) }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    private static let badJSON = AutomationRefusal(.error(400, "bad_request", "The body is not a JSON object."))
}

/// A request the API answers without acting on it.
public struct AutomationRefusal: Error, Equatable, Sendable {
    public let response: AutomationHTTP.Response
    public init(_ response: AutomationHTTP.Response) { self.response = response }
}

/// Profiles as the API shows them.
public enum AutomationProfiles {
    public struct Entry: Codable, Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var running: Bool
        /// Starting, stopping or sealing: wait and ask again.
        public var busy: Bool
        public var lastLaunchedAt: Date?
        /// `socks5://host:port` or `http://host:port`; never the credentials.
        public var proxy: String?

        public init(_ summary: ProfileSummary, running: Bool, busy: Bool, proxy: ProxySettings?) {
            id = summary.id
            name = summary.name
            self.running = running
            self.busy = busy
            lastLaunchedAt = summary.lastLaunchedAt
            self.proxy = proxy.map { "\(Self.scheme(of: $0))://\($0.host):\($0.port)" }
        }

        /// The scheme a proxy is written with here: a share link's protocol, never its secret;
        /// "openvpn" for an OpenVPN connection (its first server), which no SOCKS5 client could use.
        static func scheme(of proxy: ProxySettings) -> String {
            switch proxy.kind {
            case .socks5: return proxy.isOpenVPN ? "openvpn" : "socks5"
            case .httpConnect: return "http"
            case .pptp: return "pptp"
            case .xray: return proxy.shareLink?.scheme.prefix ?? "xray"
            }
        }
    }

    /// The profile `reference` names: its id, or else its exact name, which must be one profile's.
    public static func find(_ reference: String, in profiles: [ProfileSummary]) -> Result<ProfileSummary, AutomationRefusal> {
        if let id = UUID(uuidString: reference), let profile = profiles.first(where: { $0.id == id }) {
            return .success(profile)
        }
        let named = profiles.filter { $0.name == reference }
        switch named.count {
        case 1: return .success(named[0])
        case 0: return .failure(AutomationRefusal(.error(404, "not_found", "No profile has this id or name.")))
        default: return .failure(AutomationRefusal(.error(409, "ambiguous", "\(named.count) profiles have this name; use the id.")))
        }
    }
}
