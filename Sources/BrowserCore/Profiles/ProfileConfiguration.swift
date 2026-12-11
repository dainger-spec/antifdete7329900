import Foundation

/// Per-profile settings. Persisted only in encrypted form (`config.bin`) and
/// decrypted when the profile is launched or edited.
///
/// Each field documents whether the app layer applies it through a native WebKit
/// API (hard guarantee) or through an injected JavaScript shim (approximation).
public struct ProfileConfiguration: Codable, Equatable, Sendable {
    /// Custom first page, including an explicitly chosen about:blank.
    public var startURL: URL?

    /// The first page of a visible profile when there are no tabs to restore.
    public var effectiveStartURL: URL? { startURL ?? (searchEngine ?? .standard).defaultStartURL }

    /// NATIVE: `WKWebView.customUserAgent` — applied to the HTTP `User-Agent` header
    /// and `navigator.userAgent`. Other navigator properties (`platform`, `vendor`,
    /// client hints) are not changed by WebKit; see `UserAgentConsistency`.
    /// `nil` → WebKit default.
    public var userAgent: String?

    /// NATIVE (macOS 14+): `WKWebsiteDataStore.proxyConfigurations`.
    public var proxy: ProxySettings?

    /// Ask WebKit for Private Relay and require a relayed HTTPS check before opening tabs.
    public var checkPrivateRelayAtLaunch = false

    /// APPROXIMATION: JavaScript override of `navigator.geolocation`.
    public var geolocation: GeolocationSetting

    /// APPROXIMATION: JavaScript override of `Intl` default time zone and `Date`
    /// local-time accessors. `nil` → the proxy's time zone (`matchProxyLocation`), else the
    /// system time zone. IANA identifier, e.g. "Europe/Berlin".
    public var timeZoneIdentifier: String?

    /// With a proxy and no `timeZoneIdentifier`: at launch the app asks a geolocation service,
    /// through the proxy, where the proxy exits, and the profile runs in that time zone (a site
    /// compares the time zone it is told with its own lookup of the IP). The country also picks
    /// the language websites see when this is the first profile of the app run (WebKit has one
    /// language list per process). Default on; older configurations decode as on.
    public var matchProxyLocation: Bool

    /// The last location looked up for `proxy`: the time zone used without waiting for a new
    /// lookup, or when it fails, as long as the proxy is the same; and the exit IP the next
    /// launch compares with (`warnOnProxyIPChange`).
    public var lastProxyLocation: ProxyLocation?

    /// Warn when the proxy's exit IP differs from the one seen at the previous launch (the same
    /// proxy and credentials, `ProxyLocation.endpoint(of:)`, e.g. a provider that rotates or
    /// reassigned the address). Needs the lookup through the proxy, which then runs even without
    /// `matchProxyLocation`. The exit IP is stored only while this is on
    /// (`keepingStoredState(of:)`). Default off.
    public var warnOnProxyIPChange: Bool

    /// APPROXIMATION: JavaScript removal/wrapping of `RTCPeerConnection`.
    public var webRTCPolicy: WebRTCPolicy

    /// WebRTC goes the way the profile's connection goes, by itself (`WebRTCMode.automatic`): through
    /// a SOCKS5 proxy where the network guard can hold it there, as Safari's without a proxy, and
    /// present but connecting nowhere where neither can be (an HTTP proxy). Stored beside the policy
    /// rather than as a fourth policy, so that a build that does not know it reads the profile as
    /// "Relay (TURN) only" (`webRTCPolicy`, set with it) instead of failing to read it.
    public var webRTCAutomatic: Bool

    /// NATIVE: use `WKWebsiteDataStore.nonPersistent()` — no website data written to disk,
    /// everything discarded when the profile stops. History is kept in memory only;
    /// bookmarks (explicit user data) are still saved, encrypted.
    public var ephemeral: Bool

    /// NATIVE: `WKPreferences.isFraudulentWebsiteWarningEnabled`. Safe Browsing lookups
    /// are made by WebKit outside the per-profile proxy, so default is off.
    public var safeBrowsingEnabled: Bool

    /// Record visited pages in the profile's encrypted history. Ephemeral profiles keep
    /// history in memory only, regardless of this flag.
    public var historyEnabled: Bool

    /// History entries older than this are pruned. `nil` = keep forever.
    public var historyRetentionDays: Int?

    /// Target Apple OS generation (`DeviceGenerations`). Supplies the self-declared User-Agent
    /// and the behaviour set, unless `userAgent` overrides the UA. `nil` → the default generation.
    /// An iPhone or iPad view's id (`DeviceGenerations.retiredIDs`) is read as the default
    /// generation's: such a profile opens as a Mac's.
    public var deviceGenerationID: String?

    /// APPROXIMATION: what a page's `getUserMedia` is handed instead of the real camera (and, with
    /// it, the microphone). A JavaScript shim over the media capture APIs (`PrivacyScripts`), in a
    /// window of Safari's as in the app's own. Default `.off` — nothing is substituted; written
    /// only when it is not `.off`, so a profile that never used it is stored as before.
    public var cameraSubstitution: CameraSubstitution

    /// AutoFill for user names and passwords, as Safari's setting of that name: after a sign-in the
    /// browser offers to save what was typed, and a login field shows the profile's saved logins
    /// for the site. Off: nothing is offered or saved; the explicit toolbar buttons still work.
    /// Default on; older configurations decode as on.
    public var passwordAutoFill: Bool

    /// Websites the user answered "Never for This Website" for: no offer to save there (any page
    /// of the same site, `WebOrigin.site`). Origins, `scheme://host[:port]`.
    public var passwordNeverSaveSites: [String]

    /// Sync this profile's persistent cookies with the other devices, when sync is set up
    /// (`cookies.bin`, merged per cookie). Session cookies never sync, nor does anything of an
    /// ephemeral profile. Default on; older configurations decode as on.
    public var syncCookies: Bool

    /// Keep snapshots of the profile's persistent cookies while it runs and as it stops, and put
    /// back what its cookie store lost at the next launch (docs/COOKIE_RECOVERY.md). Never for an
    /// ephemeral profile. Default on; older configurations decode as on, and it is written only when
    /// it is off, so a profile that keeps it on is stored as before.
    public var cookieRecovery: Bool

    /// When the user last changed these settings (the editor, "Never for This Website", the
    /// passwords' excluded websites); not what the browser keeps for itself (the proxy location).
    /// When two devices changed a profile's settings, sync keeps the newer ones and the other
    /// device's as `config.bin.conflict`. Nil: not edited since the profile was created, or
    /// rewritten by an older build.
    public var settingsModifiedAt: Date?

    /// Set by the app for one launch, never stored: the relay (on 127.0.0.1, the app's own) that
    /// carries this profile's WebRTC through its SOCKS5 proxy. Nil unless `WebRTCGate` decided so.
    public var webRTCRelay: WebRTCRelay?

    /// Set by the app for one launch, never stored: with a proxy, WebRTC that must not connect stays
    /// in the pages, as Safari has it, connecting nowhere (`WebRTCRouting.silent`) — the network guard
    /// holds the profile's process to its proxy (`WebRTCGate.silence`). Without a proxy that is so
    /// without it.
    public var webRTCSilent = false

    /// What the address bar searches with (and the warm-up's searches). Nil: `SearchEngine.standard`
    /// — every profile from before there was a choice, and one a later build gave an engine this
    /// one does not know.
    public var searchEngine: SearchEngine?

    /// The person's own labels for the profile, which the Profiles list shows and filters by
    /// (`ProfileTags.normalized`). Kept, synced and exported with the profile's settings, and
    /// nowhere else: no page ever sees them.
    public var tags: [String]

    /// The person's own notes about the profile, at most `maximumNotesLength` characters; kept
    /// like the tags.
    public var notes: String

    /// How the profile's glyph looks in the app; nil: the colour its id gives and the first
    /// letter of its name.
    public var avatar: ProfileAvatarStyle?

    /// How large the profile's browser windows open (`WindowSize`: a real window, never a size
    /// only told to pages). Nil: as the app opens windows.
    public var windowSize: WindowSize?

    /// The Safari version a macOS profile names in its User-Agent ("26.0"); nil: this Mac's own
    /// (`userAgent(hostSafariVersion:)`). Only the name changes, never the engine
    /// (`SafariVersions`); a typed User-Agent ignores it.
    public var safariVersion: String?

    /// Whether the profile's pages may reach this Mac and the local network (`LocalRequests`);
    /// protected unless the person allowed it.
    public var localRequests: LocalRequests

    /// The language websites see (`Accept-Language`, `navigator.language`), BCP 47; nil: the
    /// connection's (its proxy's country when the profile follows it), else this Mac's.
    public var languageOverride: String?

    /// Where the time zone and language come from, as the editor shows it; nil: from the fields
    /// themselves — a time zone or language set is manual, none is the connection's. Only a
    /// random choice is written (`LocaleSource.random`).
    public var localeSource: LocaleSource?

    /// Safari's menus and panel in the profile's window in the app's language rather than the one
    /// websites see (the owner, 7 November). Off: the window speaks the profile's language — the
    /// browser's own words a page can read (an invalid form field's message) with it. On: those
    /// words are in the app's language too, and differ from the language the profile claims.
    public var menusInAppLanguage: Bool

    /// Where the time zone and language come from.
    public var effectiveLocaleSource: LocaleSource {
        localeSource ?? (timeZoneIdentifier != nil || languageOverride != nil ? .manual : .connection)
    }

    /// The language a launch gives websites: the one set, else the proxy country's (`location`,
    /// found when the profile follows its proxy), else nil — this Mac's.
    public func webLanguage(for location: ProxyLocation?) -> String? {
        languageOverride ?? location?.webLanguage
    }

    /// The local-network rule list applies (`LocalNetworkRules`): protected, and no proxy — with
    /// one, this Mac is blocked by the proxied list, and the rest goes through the proxy.
    public var blocksLocalNetwork: Bool { proxy == nil && localRequests == .protected }

    public static let maximumNotesLength = 4000

    public init(startURL: URL? = nil,
                userAgent: String? = nil,
                proxy: ProxySettings? = nil,
                geolocation: GeolocationSetting = .deny,
                timeZoneIdentifier: String? = nil,
                webRTCPolicy: WebRTCPolicy = .disabled,
                webRTCAutomatic: Bool = false,
                ephemeral: Bool = false,
                safeBrowsingEnabled: Bool = false,
                historyEnabled: Bool = true,
                historyRetentionDays: Int? = 90,
                deviceGenerationID: String? = nil,
                matchProxyLocation: Bool = true,
                lastProxyLocation: ProxyLocation? = nil,
                warnOnProxyIPChange: Bool = true,
                passwordAutoFill: Bool = true,
                passwordNeverSaveSites: [String] = [],
                syncCookies: Bool = true,
                cookieRecovery: Bool = true,
                settingsModifiedAt: Date? = nil,
                searchEngine: SearchEngine? = nil,
                tags: [String] = [],
                notes: String = "",
                avatar: ProfileAvatarStyle? = nil,
                windowSize: WindowSize? = nil,
                safariVersion: String? = nil,
                localRequests: LocalRequests = .protected,
                languageOverride: String? = nil,
                localeSource: LocaleSource? = nil,
                menusInAppLanguage: Bool = false,
                cameraSubstitution: CameraSubstitution = .off) {
        self.startURL = startURL
        self.userAgent = userAgent
        self.proxy = proxy
        self.geolocation = geolocation
        self.timeZoneIdentifier = timeZoneIdentifier
        self.webRTCPolicy = webRTCPolicy
        self.webRTCAutomatic = webRTCAutomatic
        self.ephemeral = ephemeral
        self.safeBrowsingEnabled = safeBrowsingEnabled
        self.historyEnabled = historyEnabled
        self.historyRetentionDays = historyRetentionDays
        self.deviceGenerationID = DeviceGenerations.migrated(id: deviceGenerationID)
        self.matchProxyLocation = matchProxyLocation
        self.lastProxyLocation = lastProxyLocation
        self.warnOnProxyIPChange = warnOnProxyIPChange
        self.passwordAutoFill = passwordAutoFill
        self.passwordNeverSaveSites = passwordNeverSaveSites
        self.syncCookies = syncCookies
        self.cookieRecovery = cookieRecovery
        self.settingsModifiedAt = settingsModifiedAt
        self.searchEngine = searchEngine
        self.tags = ProfileTags.normalized(tags)
        self.notes = String(notes.prefix(Self.maximumNotesLength))
        self.avatar = avatar?.normalized
        self.windowSize = windowSize
        self.safariVersion = safariVersion
        self.localRequests = localRequests
        self.languageOverride = languageOverride
        self.localeSource = localeSource
        self.menusInAppLanguage = menusInAppLanguage
        self.cameraSubstitution = cameraSubstitution
    }

    /// Whether this profile's cookies take part in sync (never for an ephemeral profile).
    public var syncsCookies: Bool { syncCookies && !ephemeral }

    /// Whether this profile's cookies are copied and recovered (never for an ephemeral profile).
    public var keepsCookieSnapshots: Bool { cookieRecovery && !ephemeral }

    /// A new profile seeded from a generation: the generation supplies the UA (by reference,
    /// via `deviceGenerationID`) and its suggested defaults.
    public static func forGeneration(_ generation: DeviceGeneration) -> ProfileConfiguration {
        ProfileConfiguration(webRTCPolicy: generation.defaultWebRTCPolicy,
                             deviceGenerationID: generation.id)
    }

    /// The resolved generation (default if none/unknown is stored).
    public var deviceGeneration: DeviceGeneration { DeviceGenerations.resolved(id: deviceGenerationID) }

    /// The catalog User-Agent: an explicit `userAgent` override wins; otherwise the selected
    /// generation's catalog UA. `nil` when neither is set. The app applies
    /// `userAgent(hostSafariVersion:)`.
    public var effectiveUserAgent: String? {
        if let userAgent, !userAgent.isEmpty { return userAgent }
        return DeviceGenerations.generation(id: deviceGenerationID)?.userAgent
    }

    /// The User-Agent applied: an explicit `userAgent` override wins; otherwise the generation's
    /// (the default generation when none is stored), the macOS one naming the profile's Safari
    /// version (`safariVersion`), else the host's. Never WebKit's bare default, which lacks the
    /// "Version/… Safari/…" every Safari sends.
    public func userAgent(hostSafariVersion: String?) -> String {
        if let userAgent, !userAgent.isEmpty { return userAgent }
        return deviceGeneration.userAgent(hostSafariVersion: safariVersion ?? hostSafariVersion)
    }

    /// How this launch's pages do WebRTC. WebKit opens WebRTC's sockets (STUN, TURN over UDP or
    /// TCP, media) outside the data store's proxy, so with a proxy a page's ICE traffic would
    /// leave from this Mac's own address — STUN shows it to the page, a TURN server to whoever
    /// runs it. A proxied profile therefore gets WebRTC only through the app's relay
    /// (`webRTCRelay`, set at launch when `WebRTCGate` allows it: a SOCKS5 proxy that carries UDP,
    /// the network guard holding the profile's process); otherwise it is switched off. The stored
    /// choice is kept either way.
    ///
    /// WebRTC that must not connect is `.silent` — present in the pages, connecting nowhere — where
    /// that is safe (`WebRTCGate.silence`): always without a proxy (the engine's own WebRTC would go
    /// out as this Mac, as the pages do), and with one where the launch had the network guard hold
    /// the process (`webRTCSilent`).
    public var webRTCRouting: WebRTCRouting {
        let policy = webRTCLaunchPolicy
        if policy == .disabled { return proxy == nil || webRTCSilent ? .silent : .off }
        guard let proxy else { return .native(policy) }
        if proxy.carriesUDP, let webRTCRelay { return .relay(webRTCRelay) }
        return webRTCSilent ? .silent : .off
    }

    /// The policy the routing amounts to: `.disabled` when WebRTC is off, `.relayOnly` through the
    /// app's relay or present and connecting nowhere (the engine's WebRTC is on, the page's script
    /// gives it relay-only), the stored policy without a proxy.
    public var effectiveWebRTCPolicy: WebRTCPolicy {
        switch webRTCRouting {
        case .off: return .disabled
        case let .native(policy): return policy
        case .relay, .silent: return .relayOnly
        }
    }

    /// The choice as the editor shows it: Automatic, or one of the three policies.
    public var webRTCMode: WebRTCMode {
        get { webRTCAutomatic ? .automatic : WebRTCMode(webRTCPolicy) }
        set {
            webRTCAutomatic = newValue == .automatic
            // What a build that does not know Automatic reads: relay only — through the proxy's
            // relay where it can, otherwise only through a site's own TURN server, never around.
            webRTCPolicy = newValue.policy ?? .relayOnly
        }
    }

    /// The policy a launch decides with (`WebRTCGate`): the stored one, or for Automatic the one
    /// that lets WebRTC go wherever the connection goes — the proxy's relay through a SOCKS5 proxy
    /// (what Unrestricted and Relay only both amount to there), Safari's own without a proxy.
    public var webRTCLaunchPolicy: WebRTCPolicy { webRTCAutomatic ? .unrestricted : webRTCPolicy }

    /// The profile runs in its proxy's time zone (`matchProxyLocation`).
    /// With no proxy too: a direct connection's exit is looked up as a proxy's is (the lead, 7 November).
    public var needsProxyLocation: Bool { matchProxyLocation && !checkPrivateRelayAtLaunch }

    /// Launching asks a geolocation service through the proxy: for its time zone, or for its exit
    /// IP (`warnOnProxyIPChange`). The same request also finds a proxy that wants credentials.
    public var needsProxyLookup: Bool { needsProxyLocation || (proxy != nil && warnOnProxyIPChange) }

    /// The location remembered for the current proxy, if any.
    public var rememberedProxyLocation: ProxyLocation? {
        guard !checkPrivateRelayAtLaunch else { return nil }
        guard let cached = lastProxyLocation, cached.proxyEndpoint == ProxyLocation.exitEndpoint(of: proxy) else { return nil }
        return cached
    }

    /// This configuration as an edit saves it: what the browser keeps itself is not part of the
    /// edit, so it is kept as `stored` has it (a lookup or a "Never for This Website" may have
    /// written something newer while the editor was open): the proxy location, with its exit IP
    /// only while the warning that asks for it is on, and the sites passwords are never saved for.
    public func keepingStoredState(of stored: ProfileConfiguration?) -> ProfileConfiguration {
        var edited = self
        if let stored {
            edited.lastProxyLocation = stored.lastProxyLocation
            edited.passwordNeverSaveSites = stored.passwordNeverSaveSites
        }
        // A proxy's exit IP only while the warning that asks for it is on (and kept for the
        // proxy it was found for, the one a replaced proxy is compared with); a direct connection's
        // always (it is shown, like the country), and only its own.
        if edited.proxy != nil {
            if !edited.warnOnProxyIPChange { edited.lastProxyLocation?.exitIP = nil }
        } else if edited.lastProxyLocation?.proxyEndpoint != ProxyLocation.directEndpoint {
            edited.lastProxyLocation?.exitIP = nil
        }
        return edited
    }

    /// What to store for the editor's version of a stored configuration: what the browser keeps
    /// for itself as `stored` has it (`keepingStoredState(of:)`), and `settingsModifiedAt` moved
    /// to `time` only when a setting changed (saving an unchanged editor is no newer edit).
    public func savingEdit(over stored: ProfileConfiguration?, at time: Date = Date()) -> ProfileConfiguration {
        var edited = keepingStoredState(of: stored)
        edited.settingsModifiedAt = stored?.settingsModifiedAt
        if !edited.hasSameSettings(as: stored) { edited.settingsModifiedAt = time }
        return edited
    }

    /// The same settings: equal but for what the browser keeps for itself (the proxy location
    /// found at a launch) and when they were last changed.
    func hasSameSettings(as other: ProfileConfiguration?) -> Bool {
        func settings(_ configuration: ProfileConfiguration) -> ProfileConfiguration {
            var settings = configuration
            settings.settingsModifiedAt = nil
            settings.lastProxyLocation = nil
            settings.webRTCRelay = nil
            settings.webRTCSilent = false
            return settings
        }
        return other.map { settings($0) == settings(self) } ?? false
    }

    /// This launch's lookup, or else the last location found for the same proxy.
    public func proxyLocation(lookedUp: ProxyLocation?) -> ProxyLocation? {
        guard needsProxyLocation else { return nil }
        let endpoint = ProxyLocation.exitEndpoint(of: proxy)
        if let lookedUp, lookedUp.proxyEndpoint == endpoint { return lookedUp }
        if let cached = lastProxyLocation, cached.proxyEndpoint == endpoint { return cached }
        return nil
    }

    /// The configuration a launch runs with: the proxy's time zone unless one is set explicitly.
    public func applying(_ location: ProxyLocation?) -> ProfileConfiguration {
        var configuration = self
        if timeZoneIdentifier == nil, let location, needsProxyLocation {
            configuration.timeZoneIdentifier = location.timeZoneIdentifier
        }
        return configuration
    }

    private enum CodingKeys: String, CodingKey {
        case startURL, userAgent, proxy, checkPrivateRelayAtLaunch, geolocation, timeZoneIdentifier, webRTCPolicy, webRTCAutomatic, ephemeral,
             safeBrowsingEnabled, historyEnabled, historyRetentionDays, deviceGenerationID,
             matchProxyLocation, lastProxyLocation, warnOnProxyIPChange, passwordAutoFill, passwordNeverSaveSites,
             syncCookies, cookieRecovery, settingsModifiedAt, searchEngine, tags, notes, avatar, windowSize, safariVersion,
             localRequests, languageOverride, localeSource, menusInAppLanguage,
             cameraSubstitution, format
    }

    /// The format `config.bin` is written in (docs/UPDATES.md §4): 2 while the proxy is reached
    /// through a relay the app runs (`ProxySettings.localRelay`) — an OpenVPN connection
    /// (`ProxySettings.openVPN`), which a version from before them would read as SOCKS5 at the VPN
    /// server's address and could write back without its configuration, or a share link's
    /// (`ProxySettings.Kind.xray`), which a version from before links cannot decode. Such a version
    /// refuses the whole file as a newer version's rather than take it for damaged, start the profile
    /// without it, or write it back. 1 otherwise, written as before (no key).
    /// Format 3 keeps older clients from silently opening tabs without the requested check.
    /// Format 4 prevents an older version from opening or rewriting a PPTP configuration.
    public var format: Int {
        if proxy?.kind == .pptp { return 4 }
        if checkPrivateRelayAtLaunch { return 3 }
        return proxy?.localRelay != nil ? 2 : 1
    }

    /// Tolerant decoding: fields added in later versions fall back to their defaults, so
    /// configurations written by older builds keep decrypting and decoding.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProfileConfiguration()
        startURL = try c.decodeIfPresent(URL.self, forKey: .startURL)
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent)
        proxy = try c.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        checkPrivateRelayAtLaunch = try c.decodeIfPresent(Bool.self, forKey: .checkPrivateRelayAtLaunch) ?? false
        geolocation = try c.decodeIfPresent(GeolocationSetting.self, forKey: .geolocation) ?? defaults.geolocation
        timeZoneIdentifier = try c.decodeIfPresent(String.self, forKey: .timeZoneIdentifier)
        webRTCPolicy = try c.decodeIfPresent(WebRTCPolicy.self, forKey: .webRTCPolicy) ?? defaults.webRTCPolicy
        webRTCAutomatic = (try? c.decodeIfPresent(Bool.self, forKey: .webRTCAutomatic)) ?? false
        ephemeral = try c.decodeIfPresent(Bool.self, forKey: .ephemeral) ?? defaults.ephemeral
        safeBrowsingEnabled = try c.decodeIfPresent(Bool.self, forKey: .safeBrowsingEnabled) ?? defaults.safeBrowsingEnabled
        historyEnabled = try c.decodeIfPresent(Bool.self, forKey: .historyEnabled) ?? defaults.historyEnabled
        historyRetentionDays = c.contains(.historyRetentionDays)
            ? try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays)
            : defaults.historyRetentionDays
        // An iPhone or iPad view's, from before they were taken out, is a Mac's; the
        // "phoneDisguise" such a profile may carry is not read.
        deviceGenerationID = DeviceGenerations.migrated(id: try c.decodeIfPresent(String.self, forKey: .deviceGenerationID))
        matchProxyLocation = try c.decodeIfPresent(Bool.self, forKey: .matchProxyLocation) ?? defaults.matchProxyLocation
        // A cache: one that no longer decodes is dropped, never a reason to fail the profile.
        lastProxyLocation = (try? c.decodeIfPresent(ProxyLocation.self, forKey: .lastProxyLocation)) ?? nil
        warnOnProxyIPChange = try c.decodeIfPresent(Bool.self, forKey: .warnOnProxyIPChange) ?? defaults.warnOnProxyIPChange
        passwordAutoFill = try c.decodeIfPresent(Bool.self, forKey: .passwordAutoFill) ?? defaults.passwordAutoFill
        passwordNeverSaveSites = try c.decodeIfPresent([String].self, forKey: .passwordNeverSaveSites) ?? defaults.passwordNeverSaveSites
        syncCookies = try c.decodeIfPresent(Bool.self, forKey: .syncCookies) ?? defaults.syncCookies
        cookieRecovery = (try? c.decodeIfPresent(Bool.self, forKey: .cookieRecovery)) ?? defaults.cookieRecovery
        settingsModifiedAt = try? c.decodeIfPresent(Date.self, forKey: .settingsModifiedAt)
        // One a later build knows and this one does not is the standard one here, not a failure.
        searchEngine = try? c.decodeIfPresent(SearchEngine.self, forKey: .searchEngine)
        // The person's own words: what does not read is dropped, never a reason to fail the
        // profile, and what reads is held to the limits a build of this version writes.
        tags = ProfileTags.normalized((try? c.decodeIfPresent([String].self, forKey: .tags)) ?? [])
        notes = String(((try? c.decodeIfPresent(String.self, forKey: .notes)) ?? "").prefix(Self.maximumNotesLength))
        avatar = (try? c.decodeIfPresent(ProfileAvatarStyle.self, forKey: .avatar))?.normalized
        // A size a later build knows and this one does not, or one out of bounds: as the app
        // opens windows.
        windowSize = (try? c.decodeIfPresent(WindowSize.self, forKey: .windowSize)).flatMap { $0.isValid ? $0 : nil }
        // Only what Safari writes after "Version/": anything else is this Mac's own version.
        safariVersion = (try? c.decodeIfPresent(String.self, forKey: .safariVersion))
            .flatMap { DeviceGeneration.isSafariVersion($0) ? $0 : nil }
        // Fail-closed: anything but an explicit "allowed" is protected.
        localRequests = (try? c.decodeIfPresent(LocalRequests.self, forKey: .localRequests)) ?? .protected
        languageOverride = (try? c.decodeIfPresent(String.self, forKey: .languageOverride))
            .flatMap { LocalePlaces.isLanguageTag($0) ? $0 : nil }
        localeSource = try? c.decodeIfPresent(LocaleSource.self, forKey: .localeSource)
        menusInAppLanguage = (try? c.decodeIfPresent(Bool.self, forKey: .menusInAppLanguage)) ?? false
        // One a later build wrote that this one cannot read is dropped (the camera as before),
        // never a reason to fail the profile.
        cameraSubstitution = (try? c.decodeIfPresent(CameraSubstitution.self, forKey: .cameraSubstitution)) ?? .off
    }

    /// Explicit so that `historyRetentionDays: nil` ("keep forever") is written as JSON null
    /// and not confused with "field absent" (→ default) when decoding.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if format > 1 { try c.encode(format, forKey: .format) }
        try c.encodeIfPresent(startURL, forKey: .startURL)
        try c.encodeIfPresent(userAgent, forKey: .userAgent)
        try c.encodeIfPresent(proxy, forKey: .proxy)
        if checkPrivateRelayAtLaunch { try c.encode(true, forKey: .checkPrivateRelayAtLaunch) }
        try c.encode(geolocation, forKey: .geolocation)
        try c.encodeIfPresent(timeZoneIdentifier, forKey: .timeZoneIdentifier)
        try c.encode(webRTCPolicy, forKey: .webRTCPolicy)
        // Written only when it is on: a profile with one of the three policies is written as before.
        if webRTCAutomatic { try c.encode(true, forKey: .webRTCAutomatic) }
        try c.encode(ephemeral, forKey: .ephemeral)
        try c.encode(safeBrowsingEnabled, forKey: .safeBrowsingEnabled)
        try c.encode(historyEnabled, forKey: .historyEnabled)
        try c.encode(historyRetentionDays, forKey: .historyRetentionDays)
        try c.encodeIfPresent(deviceGenerationID, forKey: .deviceGenerationID)
        try c.encode(matchProxyLocation, forKey: .matchProxyLocation)
        try c.encodeIfPresent(lastProxyLocation, forKey: .lastProxyLocation)
        try c.encode(warnOnProxyIPChange, forKey: .warnOnProxyIPChange)
        try c.encode(passwordAutoFill, forKey: .passwordAutoFill)
        try c.encode(passwordNeverSaveSites, forKey: .passwordNeverSaveSites)
        try c.encode(syncCookies, forKey: .syncCookies)
        // Written only when it is off: a profile that keeps snapshots is written as before.
        if !cookieRecovery { try c.encode(false, forKey: .cookieRecovery) }
        try c.encodeIfPresent(settingsModifiedAt, forKey: .settingsModifiedAt)
        try c.encodeIfPresent(searchEngine, forKey: .searchEngine)
        // Written only when there is something: a profile without them is written as before.
        if !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
        try c.encodeIfPresent(avatar, forKey: .avatar)
        try c.encodeIfPresent(windowSize, forKey: .windowSize)
        try c.encodeIfPresent(safariVersion, forKey: .safariVersion)
        if localRequests != .protected { try c.encode(localRequests, forKey: .localRequests) }
        try c.encodeIfPresent(languageOverride, forKey: .languageOverride)
        try c.encodeIfPresent(localeSource, forKey: .localeSource)
        try c.encode(menusInAppLanguage, forKey: .menusInAppLanguage)
        // Written only when it is on: a profile that never substituted the camera is written as before.
        if cameraSubstitution.isActive { try c.encode(cameraSubstitution, forKey: .cameraSubstitution) }
    }

    public var historyPolicy: HistoryStore.Policy {
        HistoryStore.Policy(retentionDays: historyRetentionDays)
    }

    public func validate() throws {
        guard notes.count <= Self.maximumNotesLength else {
            throw CoreError.invalidConfiguration("profile notes exceed the character limit")
        }
        if let startURL {
            guard let scheme = startURL.scheme?.lowercased(), ["http", "https", "about"].contains(scheme) else {
                throw CoreError.invalidConfiguration("start URL must be http(s) or about:")
            }
        }
        if let userAgent {
            guard !userAgent.isEmpty, userAgent.count <= 512,
                  userAgent.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) else {
                throw CoreError.invalidConfiguration("user agent must be 1–512 printable ASCII characters")
            }
        }
        if let timeZoneIdentifier {
            guard TimeZone(identifier: timeZoneIdentifier) != nil else {
                throw CoreError.invalidConfiguration("unknown time zone \(timeZoneIdentifier)")
            }
        }
        if let historyRetentionDays, !(1...3650).contains(historyRetentionDays) {
            throw CoreError.invalidConfiguration("history retention must be 1–3650 days")
        }
        guard !checkPrivateRelayAtLaunch || proxy == nil else {
            throw CoreError.invalidConfiguration("Private Relay requires a profile without a proxy")
        }
        try proxy?.validate()
        try geolocation.validate()
        if let languageOverride, !LocalePlaces.isLanguageTag(languageOverride) {
            throw CoreError.invalidConfiguration("a language is a tag such as de-DE")
        }
        if let safariVersion, !DeviceGeneration.isSafariVersion(safariVersion) {
            throw CoreError.invalidConfiguration("a Safari version is written like 26.0 or 26.0.1")
        }
        if let windowSize, !windowSize.isValid {
            throw CoreError.invalidConfiguration("window size must be \(WindowSize.minimumWidth)–\(WindowSize.maximumWidth) × \(WindowSize.minimumHeight)–\(WindowSize.maximumHeight) points")
        }
        try cameraSubstitution.validate()
    }
}

public struct ProxySettings: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// HTTP CONNECT tunnel. Used for both http:// and https:// traffic.
        case httpConnect
        case socks5
        /// A VLESS, VMess, Trojan or Shadowsocks server, named by its share link (`link`). No page
        /// talks to it: the app runs a relay for the profile (Xray), and the profile goes through
        /// that relay as through a SOCKS5 proxy on 127.0.0.1 (`ProxyRoutes`, docs/TUNNEL.md, "Links").
        /// `host` and `port` are the link's server, for showing and comparing.
        case xray
        case pptp

        var carriesUDP: Bool { self != .httpConnect }
    }

    public var kind: Kind
    public var host: String
    public var port: Int
    public var username: String?
    public var password: String?
    /// Wrap the connection to the proxy itself in TLS (HTTPS proxy). httpConnect only.
    public var tlsToProxy: Bool
    /// Domains that bypass the proxy. Empty by default: everything goes via the proxy.
    public var excludedDomains: [String]
    /// An OpenVPN connection instead of a proxy server (docs/OPENVPN.md): `host` and `port` are then
    /// its first server's, `kind` SOCKS5 — what the profile is given at a launch, the tunnel's local
    /// port — and `username`/`password` its auth-user-pass. Nil for every other proxy, and not
    /// written then: a version without it reads the settings as before.
    public var openVPN: OpenVPNSettings?
    /// An explicit choice for a SOCKS5 service that rotates its public IP between connections.
    public var rotatingWebRTCExit: Bool?
    public var allowsRotatingWebRTCExit: Bool { kind == .socks5 && localRelay == nil && rotatingWebRTCExit == true }

    /// Set only when the user explicitly permits a PPTP connection without MPPE.
    public var pptpAllowsUnencrypted: Bool?
    /// `.xray` only: the share link as it was pasted (`ShareLink`). It holds the server's secret — a
    /// user id or a password — so it is kept as `password` is: in the encrypted settings and proxy
    /// list, never logged, and given to the relay alone.
    public var link: String?

    public init(kind: Kind, host: String, port: Int, username: String? = nil, password: String? = nil,
                tlsToProxy: Bool = false, excludedDomains: [String] = [], openVPN: OpenVPNSettings? = nil,
                link: String? = nil, pptpAllowsUnencrypted: Bool? = nil) {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.tlsToProxy = tlsToProxy
        self.excludedDomains = excludedDomains
        self.openVPN = openVPN
        self.link = link
        self.pptpAllowsUnencrypted = pptpAllowsUnencrypted
    }

    /// The endpoint alone, for display without a proxy's login or password.
    public var displayAddress: String { "\(displayHost):\(port)" }

    public var displayHost: String { host.contains(":") ? "[\(host)]" : host }

    /// The proxy a share link names: its server as `host` and `port`, the link itself kept whole.
    public init(shareLink text: String, excludedDomains: [String] = []) throws {
        let parsed = try ShareLink.parse(text)
        self.init(kind: .xray, host: parsed.host, port: parsed.port, excludedDomains: excludedDomains,
                  link: ShareLink.trimmed(text))
    }

    /// `.xray`: the link, read. Nil for the other kinds, and for a link that does not read.
    public var shareLink: ShareLink? {
        guard kind == .xray, let link else { return nil }
        return try? ShareLink.parse(link)
    }

    /// Whether the protocol or its local relay can carry UDP. The launch still tests the connection.
    public var carriesUDP: Bool { kind.carriesUDP }

    /// What may be shown and logged of the proxy: "VLESS host:port" for a link — never its secret —
    /// and "host:port" for the others.
    public var redactedAddress: String {
        let address = (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
        guard kind == .xray else { return address }
        return (shareLink?.scheme.displayName ?? "Xray") + " " + address
    }

    /// The relays the app runs on this Mac for a proxy a profile does not reach as it is.
    public enum LocalRelay: String, CaseIterable, Sendable {
        /// A share link's (`Kind.xray`): Xray, in a sandbox that lets it reach the link's server alone.
        case xray
        /// An OpenVPN connection's (`openVPN`): OpenVPN and its tun program, loopback only.
        case openVPN
        case pptp
    }

    /// The relay a launch starts for this proxy before anything asks it, or nil for a proxy reached
    /// as it is. Either relay is, to the profile, SOCKS5 on 127.0.0.1 with a login made for the launch
    /// (`ProxyRoutes`); with none running, nothing reaches such a proxy at all
    /// (`ProxyRoutes.connectable` is nil). It is also what a version from before them cannot read
    /// (`ProfileConfiguration.format`, docs/UPDATES.md R4).
    public var localRelay: LocalRelay? {
        if kind == .xray { return .xray }
        if kind == .pptp { return .pptp }
        return openVPN != nil ? .openVPN : nil
    }

    public func validate() throws {
        // Anything else (scheme, port, credentials, spaces, newlines) is not resolvable by
        // NWEndpoint.Host and would make every load of the profile fail. See ProxyHostField.
        guard Self.isValidHost(host) else {
            throw CoreError.invalidConfiguration("proxy host must be a bare host name or IP address, not “\(host)”")
        }
        guard (1...65535).contains(port) else { throw CoreError.invalidConfiguration("proxy port out of range") }
        if tlsToProxy && kind != .httpConnect {
            throw CoreError.invalidConfiguration("TLS to proxy is only supported for HTTP CONNECT proxies")
        }
        if (username == nil) != (password == nil) {
            throw CoreError.invalidConfiguration("proxy username and password must both be set or both empty")
        }
        if kind == .pptp {
            guard let username, let password,
                  (1...255).contains(username.utf8.count), (1...255).contains(password.utf8.count),
                  !username.utf8.contains(0), !password.utf8.contains(0), !Self.isIPv6(host),
                  openVPN == nil, link == nil, excludedDomains.isEmpty else {
                throw CoreError.invalidConfiguration("PPTP requires an IPv4 host and a user name and password")
            }
        } else if pptpAllowsUnencrypted != nil {
            throw CoreError.invalidConfiguration("the PPTP encryption setting requires a PPTP connection")
        }
        try validateOpenVPN()
        guard kind == .xray else {
            if link != nil { throw CoreError.invalidConfiguration("only a VLESS, VMess, Trojan or Shadowsocks proxy has a link") }
            return
        }
        // The link is the proxy: what it names is what the relay connects to, and host and port only
        // show it. A link that does not read, or names another server, is never half used.
        guard let link else { throw CoreError.invalidConfiguration("a VLESS, VMess, Trojan or Shadowsocks proxy needs its link") }
        let parsed = try ShareLink.parse(link)
        guard parsed.host.lowercased() == host.lowercased(), parsed.port == port else {
            throw CoreError.invalidConfiguration("the proxy's server is not the one its link names")
        }
        guard username == nil, password == nil, !tlsToProxy else {
            throw CoreError.invalidConfiguration("a link's proxy has its credentials in the link")
        }
    }
}

public enum GeolocationSetting: Codable, Equatable, Sendable {
    /// Every geolocation request fails with PERMISSION_DENIED. Default.
    case deny
    /// Return fixed coordinates. Note: the page can still infer location from the
    /// egress IP; set a matching proxy.
    case fixed(latitude: Double, longitude: Double, accuracyMeters: Double)

    /// The accuracy the profile editor offers, in metres (its picker's slider and circle).
    public static let accuracyRange: ClosedRange<Double> = 5...500

    /// A number as the editor's fields read it — "55,75" with a decimal comma too — when it is a
    /// finite one: `Double` reads "nan" and "inf" as well, which no field means.
    public static func number(fromField text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")),
              value.isFinite else { return nil }
        return value
    }

    /// The editor's Accuracy field as a page is told it: held to `accuracyRange`, as the picker
    /// shows it, so the map and the profile say the same; nil when it is not a finite number.
    public static func accuracy(fromField text: String) -> Double? {
        number(fromField: text).map { min(max($0, accuracyRange.lowerBound), accuracyRange.upperBound) }
    }

    public func validate() throws {
        if case let .fixed(latitude, longitude, accuracy) = self {
            guard (-90...90).contains(latitude), (-180...180).contains(longitude),
                  accuracy > 0, accuracy.isFinite else {
                throw CoreError.invalidConfiguration("geolocation out of range")
            }
        }
    }
}

/// A TURN relay a profile's pages are given as their only ICE server (`WebRTCRelays`).
public struct WebRTCRelay: Equatable, Sendable {
    public var urls: [String]
    public var username: String
    public var credential: String

    public init(urls: [String], username: String, credential: String) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

public enum WebRTCRouting: Equatable, Sendable {
    /// No proxy: WebKit's own WebRTC as the stored policy says.
    case native(WebRTCPolicy)
    /// Switched off in the engine.
    case off
    /// Present as Safari has it — the engine's interfaces, codecs, capabilities, offers — and
    /// connecting nowhere: the page's script gives the engine relay-only with no ICE server, so it
    /// gathers no candidate and sends nothing (as Safari on a network that lets no UDP through).
    case silent
    /// Relay-only through the app's TURN server on 127.0.0.1 and the profile's SOCKS5 proxy.
    case relay(WebRTCRelay)
}

/// The WebRTC choice the editor offers: Automatic (`ProfileConfiguration.webRTCAutomatic`), or one
/// of the three stored policies.
public enum WebRTCMode: String, CaseIterable, Sendable {
    case automatic, disabled, relayOnly, unrestricted

    public init(_ policy: WebRTCPolicy) {
        switch policy {
        case .disabled: self = .disabled
        case .relayOnly: self = .relayOnly
        case .unrestricted: self = .unrestricted
        }
    }

    /// The stored policy it is; nil for Automatic.
    public var policy: WebRTCPolicy? {
        switch self {
        case .automatic: return nil
        case .disabled: return .disabled
        case .relayOnly: return .relayOnly
        case .unrestricted: return .unrestricted
        }
    }
}

public enum WebRTCPolicy: String, Codable, CaseIterable, Sendable {
    /// Remove RTCPeerConnection & friends from the page. Strongest option. Breaks WebRTC sites.
    case disabled
    /// Force `iceTransportPolicy: "relay"`: no host/srflx candidates are gathered, so the
    /// local and STUN-discovered public IP are not exposed to the page. Requires the site to
    /// provide TURN, and the TURN server sees this Mac's address. With a proxy, WebRTC instead
    /// goes through the app's relay, or is off (`webRTCRouting`).
    case relayOnly
    /// WebKit default (host candidates are mDNS-obfuscated by WebKit, but STUN
    /// requests go out over UDP *outside* the proxy and reveal the real public IP).
    case unrestricted
}
