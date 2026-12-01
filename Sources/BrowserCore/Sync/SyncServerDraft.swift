import Foundation

/// The token in the settings and restore forms belongs to the endpoint for which it was entered.
public struct SyncServerDraft {
    public init() {}

    public var address = "" {
        didSet {
            guard !token.isEmpty else { return }
            guard let endpoint = tokenEndpoint else {
                tokenEndpoint = Self.url(for: address)
                return
            }
            guard let next = Self.url(for: address), AccountRequest.isOnServer(next, base: endpoint),
                  Self.path(next) == Self.path(endpoint) else {
                token = ""
                return
            }
        }
    }
    public var token = "" {
        didSet { tokenEndpoint = Self.url(for: address) }
    }

    private var tokenEndpoint: URL?

    private static func url(for address: String) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text.contains("://") ? text : "https://" + text),
              (try? HTTPSyncTransport.validate(url)) != nil else { return nil }
        return url
    }

    private static func path(_ url: URL) -> String {
        var path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
