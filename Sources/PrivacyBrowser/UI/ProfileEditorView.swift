import BrowserCore
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Editable, string-based mirror of `ProfileConfiguration` for form binding.
struct ProfileDraft: Equatable {
    enum GeoMode: String, CaseIterable, Identifiable {
        case deny, fixed
        var id: String { rawValue }
        var labelKey: String { self == .deny ? "editor.geo.deny" : "editor.geo.fixed" }
    }

    /// The connection choice in the profile editor.
    enum ProxyMode: String, CaseIterable, Identifiable {
        /// Directly.
        case direct
        /// Through a proxy of the list.
        case saved
        /// Through a proxy typed or pasted here.
        case new
        /// Ask WebKit for Private Relay and check the route before opening tabs.
        case privateRelay
        var id: String { rawValue }

        var labelKey: String {
            switch self {
            case .direct: return "editor.proxy.mode.none"
            case .saved: return "editor.proxy.mode.saved"
            case .new: return "editor.proxy.mode.new"
            case .privateRelay: return "editor.proxy.mode.privateRelay"
            }
        }
    }

    var name = ""
    var startURL = ""
    var deviceGenerationID = DeviceGenerations.defaultID
    var customUserAgent = false
    var userAgent = ""
    var proxyMode: ProxyMode = .direct
    /// "New": the proxy as typed or pasted, one line.
    var proxyLine = ProxyLine()
    /// "From the list": the entry chosen, as the list had it then (`refreshSavedProxy`).
    var savedProxy: ProxyListEntry?
    /// The profile's own: a proxy of the list carries none.
    var proxyExcludedDomains = ""
    var geoMode: GeoMode = .deny
    var latitude = ""
    var longitude = ""
    var accuracy = "50"
    /// Where the time zone and language come from; Manual and Random use `timeZone` and
    /// `language` ("" for language: this Mac's).
    var localeMode = LocaleSource.connection
    var timeZone = TimeZone.current.identifier
    var language = ""
    var matchProxyLocation = true
    /// One of the two follows the connection and the other is chosen: what a fix of the profile's
    /// check leaves (`ProfileCheck.applying`), and what the three choices cannot say. Kept as it is
    /// stored, beside what the form shows for it, and written back while neither is touched — a
    /// save of something else must not put this Mac's own time zone into the profile.
    struct LocaleMix: Equatable {
        var mode: LocaleSource
        var timeZone: String?
        var language: String?
        var shownTimeZone: String
        var shownLanguage: String
    }
    var localeMix: LocaleMix?
    /// Carried through unchanged (a cache for launching; see ProfileConfiguration).
    var lastProxyLocation: ProxyLocation?
    var warnOnProxyIPChange = ProfileConfiguration().warnOnProxyIPChange
    var menusInAppLanguage = false
    var webRTC: WebRTCMode = .disabled
    /// What a page's camera (and, with it, the microphone) is handed; `.off` by default
    /// (`CameraSubstitution`). Bound field by field in the editor's Camera part.
    var camera = CameraSubstitution.off
    /// The resolution and frame rate as the editor holds them, parsed on Save.
    var cameraWidth = "1280"
    var cameraHeight = "720"
    var cameraFrameRate = "30"
    /// Video trim, in seconds, as the editor holds them (0 end = to the end).
    var cameraVideoStart = "0"
    var cameraVideoEnd = "0"
    /// The name of a freshly chosen image or video, for the editor to show; nil when none was
    /// chosen this session (its bytes may still be set, from the stored profile).
    var cameraImageName: String?
    var cameraVideoName: String?
    var ephemeral = false
    var safeBrowsing = false
    var historyEnabled = true
    /// 0 = keep forever.
    var historyRetentionDays = 90
    var passwordAutoFill = true
    var syncCookies = true
    /// Keep snapshots of the cookies and put back what the store loses (docs/COOKIE_RECOVERY.md).
    var cookieRecovery = true
    var searchEngine = SearchEngine.standard
    /// The person's own labels and notes, and the glyph's colour and letters (nil, empty: the defaults).
    var tags: [String] = []
    var pendingTag = ""
    var notes = ""
    var avatarColor: Int?
    var avatarLetters = ""

    /// The glyph as these choices make it; nil: the default look.
    var avatarStyle: ProfileAvatarStyle? {
        ProfileAvatarStyle(color: avatarColor, letters: avatarLetters).normalized
    }

    /// The Safari version the profile names in its User-Agent; nil: this Mac's (Auto).
    var safariVersion: String?
    var localRequests = LocalRequests.protected
    /// Cookies to import when the editor saves: pasted as text, or a file read
    /// (`CookieImporter`), with what reading them found.
    var cookieText = ""
    var cookieFileName: String?
    var cookieReport: CookieImportReport?
    /// The pasted text (trimmed) `cookieReport` was read from: nil for a file's, or none.
    var cookieReportText: String?

    /// The window size as the editor holds it (`WindowSize`).
    enum WindowChoice: Hashable {
        /// As the app opens windows: this Mac as it is.
        case app
        case mac(MacScreen)
        case custom
    }
    var windowChoice = WindowChoice.app
    var windowWidth = ""
    var windowHeight = ""
    /// The size was chosen at random when the profile was made (Settings → New Profiles).
    var windowSizeIsRandom = false

    /// The size chosen, nil for none or for numbers that are not a window.
    var windowSize: WindowSize? {
        switch windowChoice {
        case .app: return nil
        case .mac(let screen): return .mac(screen: screen)
        case .custom:
            guard let width = Int(windowWidth.trimmingCharacters(in: .whitespaces)),
                  let height = Int(windowHeight.trimmingCharacters(in: .whitespaces)) else { return nil }
            let size = WindowSize.custom(width: width, height: height)
            return size.isValid ? size : nil
        }
    }

    mutating func setWindowSize(_ size: WindowSize?) {
        switch size {
        case nil: windowChoice = .app
        case .mac(let screen)?: windowChoice = .mac(screen)
        case let .custom(width, height)?:
            windowChoice = .custom
            windowWidth = String(width)
            windowHeight = String(height)
        }
    }

    struct RetentionChoice: Hashable {
        var days: Int
        var labelKey: String
    }

    static let retentionChoices = [
        RetentionChoice(days: 7, labelKey: "editor.retain.week"),
        RetentionChoice(days: 30, labelKey: "editor.retain.month"),
        RetentionChoice(days: 90, labelKey: "editor.retain.quarter"),
        RetentionChoice(days: 365, labelKey: "editor.retain.year"),
        RetentionChoice(days: 0, labelKey: "editor.retain.forever"),
    ]

    init() {}

    /// `savedProxies`: the list's proxies — a profile whose proxy is one of them, reached the same
    /// way (`ProxyList.sameConnection`), opens on "From the list" with it chosen.
    init(name: String, configuration c: ProfileConfiguration, savedProxies: [ProxyListEntry] = []) {
        self.name = name
        startURL = c.startURL?.absoluteString ?? ""
        if c.checkPrivateRelayAtLaunch { proxyMode = .privateRelay }
        deviceGenerationID = c.deviceGenerationID ?? DeviceGenerations.defaultID
        customUserAgent = c.userAgent != nil
        userAgent = c.userAgent ?? ""
        if let proxy = c.proxy {
            proxyLine = ProxyLine(proxy: proxy)
            proxyExcludedDomains = proxy.excludedDomains.joined(separator: ", ")
            if let entry = savedProxies.first(where: { $0.kindKnown && ProxyList.sameConnection($0.proxy, proxy) }) {
                proxyMode = .saved
                savedProxy = entry
            } else {
                proxyMode = .new
            }
        }
        if case let .fixed(lat, lon, acc) = c.geolocation {
            geoMode = .fixed
            latitude = String(lat)
            longitude = String(lon)
            accuracy = String(acc)
        }
        localeMode = c.effectiveLocaleSource
        timeZone = c.timeZoneIdentifier ?? TimeZone.current.identifier
        language = c.languageOverride ?? ""
        matchProxyLocation = c.matchProxyLocation
        // With a proxy it does not follow and nothing of its own: this Mac's time zone and
        // languages, which is a choice of its own — Manual, with this Mac's values.
        if localeMode == .connection && !c.matchProxyLocation && c.proxy != nil { localeMode = .manual }
        // One follows the connection, the other is chosen (`LocaleMix`). The one that follows is
        // shown as where the connection was last seen to come out — not as this Mac's own, which
        // a save would then write.
        if c.matchProxyLocation, localeMode != .connection, c.timeZoneIdentifier == nil || c.languageOverride == nil {
            let remembered: ProxyLocation? = c.lastProxyLocation.flatMap { location -> ProxyLocation? in
                guard let proxy = c.proxy else { return location }
                return location.proxyEndpoint == ProxyLocation.endpoint(of: proxy) ? location : nil
            }
            if c.timeZoneIdentifier == nil, let remembered { timeZone = remembered.timeZoneIdentifier }
            if c.languageOverride == nil, let remembered { language = remembered.webLanguage }
            localeMix = LocaleMix(mode: localeMode, timeZone: c.timeZoneIdentifier, language: c.languageOverride,
                                  shownTimeZone: timeZone, shownLanguage: language)
        }
        lastProxyLocation = c.lastProxyLocation
        warnOnProxyIPChange = c.warnOnProxyIPChange
        menusInAppLanguage = c.menusInAppLanguage
        webRTC = c.webRTCMode
        camera = c.cameraSubstitution
        cameraWidth = String(c.cameraSubstitution.width)
        cameraHeight = String(c.cameraSubstitution.height)
        cameraFrameRate = String(c.cameraSubstitution.frameRate)
        cameraVideoStart = String(format: "%g", c.cameraSubstitution.playback.startOffset)
        cameraVideoEnd = String(format: "%g", c.cameraSubstitution.playback.endOffset)
        ephemeral = c.ephemeral
        safeBrowsing = c.safeBrowsingEnabled
        historyEnabled = c.historyEnabled
        historyRetentionDays = c.historyRetentionDays ?? 0
        passwordAutoFill = c.passwordAutoFill
        syncCookies = c.syncCookies
        cookieRecovery = c.cookieRecovery
        searchEngine = c.searchEngine ?? .standard
        tags = c.tags
        notes = c.notes
        avatarColor = c.avatar?.color
        avatarLetters = c.avatar?.letters ?? ""
        setWindowSize(c.windowSize)
        safariVersion = c.safariVersion
        localRequests = c.localRequests
    }

    /// Compare the editable values. A launch warning or the parser finishing the same paste
    /// is a status update. A different file, even with the same name, is an edit.
    func hasEdits(since original: Self) -> Bool {
        var baseline = original
        baseline.proxyLocationLookupFailed = proxyLocationLookupFailed
        baseline.cookieReportText = cookieReportText
        if cookieFileName == nil, original.cookieFileName == nil { baseline.cookieReport = cookieReport }
        return self != baseline
    }

    var hasProxy: Bool { proxyMode == .saved || proxyMode == .new }

    /// Reads what was pasted as a cookie export, as Import Cookies reads a file.
    mutating func readCookieText() {
        let text = cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
        cookieFileName = nil
        cookieReport = text.isEmpty ? nil : CookieImporter.read(Data(text.utf8))
        cookieReportText = text
    }

    /// `readCookieText` in two halves, for the editor, which reads off the main thread
    /// (`CookiePaste`): what changes at once, and the text to read — nil when there is none.
    mutating func cookieTextChanged() -> String? {
        let text = cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
        cookieFileName = nil
        guard !text.isEmpty else {
            cookieReport = nil
            cookieReportText = text
            return nil
        }
        return text
    }

    /// What reading `text` found, taken while `text` is still what is pasted.
    mutating func takeCookieReport(_ report: CookieImportReport, readFrom text: String) {
        guard cookieFileName == nil, cookieText.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
        cookieReport = report
        cookieReportText = text
    }

    /// Pasted text that was not read as it is now (its reading is still under way), else nil.
    var unreadCookieText: String? {
        guard cookieFileName == nil else { return nil }
        let text = cookieText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text == (cookieReportText ?? "") ? nil : text
    }

    /// A cookie file read instead of pasted text.
    mutating func takeCookieFile(named name: String, report: CookieImportReport) {
        cookieText = ""
        cookieFileName = name
        cookieReport = report
        cookieReportText = nil
    }

    mutating func clearCookies() {
        cookieText = ""
        cookieFileName = nil
        cookieReport = nil
        cookieReportText = nil
    }

    /// The place a random choice picked, when the time zone and language are one.
    var randomPlace: LocalePlaces.Place? { LocalePlaces.place(timeZone: timeZone, language: language) }

    /// Random: another place's time zone and language.
    mutating func pickRandomPlace() {
        var generator = SystemRandomNumberGenerator()
        let place = LocalePlaces.random(using: &generator, otherThan: localeMode == .random ? randomPlace : nil)
        timeZone = place.timeZone
        language = place.language
        localeMode = .random
    }

    /// Geolocation back to Deny, its coordinates forgotten.
    mutating func resetGeolocation() {
        geoMode = .deny
        latitude = ""
        longitude = ""
        accuracy = "50"
    }

    /// The camera substitution the profile is to use, with its numbers parsed and a device secret
    /// made when it is first turned on. Throws, in words for the person, when a number is not one.
    func makeCamera() throws -> CameraSubstitution {
        var cam = camera
        cam.deviceLabel = String(cam.deviceLabel.prefix(CameraSubstitution.maxDeviceLabelLength))
        guard cam.isActive else { return .off }
        guard let width = Int(cameraWidth.trimmingCharacters(in: .whitespaces)),
              let height = Int(cameraHeight.trimmingCharacters(in: .whitespaces)),
              let rate = Int(cameraFrameRate.trimmingCharacters(in: .whitespaces)) else {
            throw DraftProblem(L("editor.camera.error.numbers"))
        }
        cam.width = width
        cam.height = height
        cam.frameRate = rate
        cam.playback.startOffset = max(0, Double(cameraVideoStart.trimmingCharacters(in: .whitespaces)) ?? 0)
        cam.playback.endOffset = max(0, Double(cameraVideoEnd.trimmingCharacters(in: .whitespaces)) ?? 0)
        if cam.deviceSecret.isEmpty { cam.deviceSecret = CameraSubstitution.newDeviceSecret() }
        return cam
    }

    /// A chosen image for the substituted camera (its bytes, read by the host view).
    mutating func takeCameraImage(named name: String, data: Data, type: String) {
        camera.imageData = data
        camera.imageType = type
        camera.source = .image
        cameraImageName = name
    }

    /// A chosen video for the substituted camera.
    mutating func takeCameraVideo(named name: String, data: Data, type: String) {
        camera.videoData = data
        camera.videoType = type
        camera.source = .video
        cameraVideoName = name
    }

    mutating func clearCameraImage() {
        camera.imageData = nil
        camera.imageType = nil
        cameraImageName = nil
    }

    mutating func clearCameraVideo() {
        camera.videoData = nil
        camera.videoType = nil
        cameraVideoName = nil
    }

    /// The proxy the profile is to use, when it is chosen and its type is known.
    var chosenProxy: ProxySettings? {
        switch proxyMode {
        case .direct, .privateRelay: return nil
        case .saved: return savedProxy?.usableProxy
        case .new: return proxyLine.proxy
        }
    }

    /// "From the list": `entry`. What its last check found about where it exits becomes what the
    /// profile knows, as when the list assigns it (`ProfileConfiguration.assigning`).
    mutating func choose(_ entry: ProxyListEntry) {
        savedProxy = entry
        remember(entry.lastCheck, for: entry.proxy)
    }

    /// Keeps where `proxy` exits as `check` found it — the header, the location card and the time
    /// zone show it before the first launch — as a launch's lookup through it would remember it:
    /// the exit IP only while the profile asks to be warned when it changes.
    mutating func remember(_ check: ProxyCheckResult?, for proxy: ProxySettings) {
        guard var location = check?.location(for: proxy) else { return }
        if !warnOnProxyIPChange { location.exitIP = nil }
        lastProxyLocation = location
        // A check that just found the exit answers the launch's failed lookup: the card shows the
        // fresh place, so the warning beside it would contradict it (a customer's editor).
        proxyLocationLookupFailed = false
    }

    /// The proxy of the chosen mode (nil: none). Throws, in words for the person, when "From the
    /// list" has none chosen, or the line is not one proxy, or its type is not known yet.
    func makeProxy() throws -> ProxySettings? {
        var proxy: ProxySettings
        switch proxyMode {
        case .direct, .privateRelay:
            return nil
        case .saved:
            guard let entry = savedProxy else { throw DraftProblem(L("editor.proxy.error.noneChosen")) }
            guard let usable = entry.usableProxy else { throw DraftProblem(L("editor.proxy.error.kindUnknown")) }
            proxy = usable
        case .new:
            switch proxyLine.reading {
            case .empty: throw DraftProblem(L("editor.proxy.error.empty"))
            case .problem(let message): throw DraftProblem(message)
            case .kindUnknown: throw DraftProblem(L("editor.proxy.error.kindUnknown"))
            case .proxy(let read, _): proxy = read
            }
        }
        proxy.excludedDomains = proxyExcludedDomains.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return proxy
    }

    /// "New" holds a proxy without a scheme whose type no check has found yet: Save checks it first.
    var needsKindCheck: Bool {
        guard proxyMode == .new, case .kindUnknown = proxyLine.reading else { return false }
        return true
    }

    /// At the profile's last launch no geolocation service answered through its proxy (the
    /// manager knows; not saved): the location card says so.
    var proxyLocationLookupFailed = false

    /// What the last lookup through the proxy found, while these fields still describe that proxy
    /// (`ProxyLocation.endpoint(of:)`): nil once host, port or credentials name another one.
    /// "City, Country" of where the chosen proxy exits — its last check's city, else its time zone's
    /// — for the map's "Proxy's city" (`LocationPicker`). Nil without a proxy or anything known.
    var proxyPlace: String? {
        let check: ProxyCheckResult?
        switch proxyMode {
        case .direct, .privateRelay: return nil
        case .saved: check = savedProxy?.lastCheck
        case .new: check = proxyLine.currentCheck?.result
        }
        let zone = check?.timeZoneIdentifier ?? knownProxyLocation?.timeZoneIdentifier
        let zoneCity = zone.flatMap { $0.split(separator: "/").last }.map { $0.replacingOccurrences(of: "_", with: " ") }
        guard let place = check?.city ?? zoneCity else { return nil }
        let country = (check?.countryCode ?? knownProxyLocation?.countryCode)
            .map { Locale(identifier: "en_US").localizedString(forRegionCode: $0) ?? $0 }
        return [place, country].compactMap { $0 }.joined(separator: ", ")
    }

    var knownProxyLocation: ProxyLocation? {
        guard let location = lastProxyLocation, let proxy = chosenProxy else { return nil }
        return location.proxyEndpoint == ProxyLocation.endpoint(of: proxy) ? location : nil
    }

    static var noteLimitMessage: String {
        String(format: L("editor.notes.limit"), ProfileConfiguration.maximumNotesLength)
    }

    func makeConfiguration() throws -> ProfileConfiguration {
        var configuration = ProfileConfiguration()
        var trimmedURL = startURL.trimmingCharacters(in: .whitespaces)
        if !trimmedURL.isEmpty {
            // "example.com", as a person types an address: https, as the address bar would.
            if !trimmedURL.contains("://"), !trimmedURL.lowercased().hasPrefix("about:") { trimmedURL = "https://" + trimmedURL }
            // Said as it is: wrapped as a core error it read "Invalid settings (Start URL is not a valid URL)".
            guard let url = URL(string: trimmedURL) else { throw DraftProblem(L("editor.error.startURL")) }
            configuration.startURL = url
        }
        configuration.deviceGenerationID = deviceGenerationID
        if customUserAgent {
            configuration.userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        }
        configuration.proxy = try makeProxy()
        configuration.checkPrivateRelayAtLaunch = proxyMode == .privateRelay
        if geoMode == .fixed {
            // "55,75": a decimal comma, as it is written in Russian, reads as a point. Finite numbers
            // only; the accuracy held to what the picker shows (5–500 m), so the map and the page agree.
            guard let lat = GeolocationSetting.number(fromField: latitude), let lon = GeolocationSetting.number(fromField: longitude),
                  let acc = GeolocationSetting.accuracy(fromField: accuracy) else {
                throw DraftProblem(L("editor.error.coords"))
            }
            configuration.geolocation = .fixed(latitude: lat, longitude: lon, accuracyMeters: acc)
        }
        switch localeMode {
        case .connection:
            configuration.timeZoneIdentifier = nil
            configuration.languageOverride = nil
            configuration.matchProxyLocation = true
        case .manual, .random:
            configuration.timeZoneIdentifier = timeZone
            configuration.languageOverride = language.isEmpty ? nil : language
            configuration.matchProxyLocation = false
            // Untouched, a profile in which one of the two follows the connection stays so.
            if let mix = localeMix, mix.mode == localeMode, mix.shownTimeZone == timeZone, mix.shownLanguage == language {
                configuration.timeZoneIdentifier = mix.timeZone
                configuration.languageOverride = mix.language
                configuration.matchProxyLocation = true
            }
        }
        // Manual and the connection are said by the fields themselves; only Random is written.
        configuration.localeSource = localeMode == .random ? .random : nil
        configuration.lastProxyLocation = lastProxyLocation
        configuration.warnOnProxyIPChange = warnOnProxyIPChange
        configuration.menusInAppLanguage = menusInAppLanguage
        configuration.webRTCMode = webRTC
        configuration.cameraSubstitution = try makeCamera()
        configuration.ephemeral = ephemeral
        configuration.safeBrowsingEnabled = safeBrowsing
        configuration.historyEnabled = historyEnabled
        configuration.historyRetentionDays = historyRetentionDays == 0 ? nil : historyRetentionDays
        // The "Never for This Website" list is the browser's; saving keeps the stored one
        // (ProfileConfiguration.keepingStoredState).
        configuration.passwordAutoFill = passwordAutoFill
        configuration.syncCookies = syncCookies
        configuration.cookieRecovery = cookieRecovery
        // The standard engine is stored as none, as every profile from before the choice has it:
        // saving such a profile unchanged is no edit.
        configuration.searchEngine = searchEngine == .standard ? nil : searchEngine
        guard let committedTags = ProfileTags.committing(pendingTag, to: tags) else {
            throw DraftProblem(L("collection.tagLimit"))
        }
        configuration.tags = committedTags
        configuration.notes = notes.nonblankNote
        configuration.avatar = avatarStyle
        if windowChoice == .custom && windowSize == nil {
            throw DraftProblem(String(format: L("editor.window.error"), WindowSize.minimumWidth,
                                      WindowSize.maximumWidth, WindowSize.minimumHeight, WindowSize.maximumHeight))
        }
        configuration.windowSize = windowSize
        configuration.safariVersion = safariVersion
        configuration.localRequests = localRequests
        try configuration.validate()
        return configuration
    }
}

/// What is wrong with a draft, in words for the person (shown as it is, without a prefix).
struct DraftProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension ProfileDraft {
    /// What stops Save, in the person's words, and the part of the editor where it is mended. The
    /// core's checks (`ProfileConfiguration.validate`) say what is wrong in English, for logs and
    /// tests: shown as they were, a Russian editor said «Недопустимые настройки (geolocation out of
    /// range).». Those a person can reach from the form are said here; any other keeps the core's
    /// detail behind a sentence of the interface's language.
    static func saveProblem(_ error: Error) -> (text: String, topic: ProfileEditorForm.Topic?) {
        if case CoreError.vaultNotFound = error { return (L("editor.error.unlockToSave"), nil) }
        guard case let .invalidConfiguration(detail)? = error as? CoreError else { return (errorText(error), nil) }
        let known: [(prefix: String, topic: ProfileEditorForm.Topic, text: () -> String)] = [
            ("profile notes exceed", .profile, { noteLimitMessage }),
            ("start URL must be", .profile, { L("editor.error.startURL.scheme") }),
            ("user agent must be", .identity, { L("editor.error.userAgent") }),
            ("geolocation out of range", .location, { L("editor.error.coords.range") }),
            ("camera resolution must be", .camera, {
                String(format: L("editor.camera.error.size"), CameraSubstitution.minDimension, CameraSubstitution.maxDimension)
            }),
            ("camera frame rate must be", .camera, {
                String(format: L("editor.camera.error.frameRate"), CameraSubstitution.minFrameRate, CameraSubstitution.maxFrameRate)
            }),
            ("the camera is set to an image", .camera, { L("editor.camera.error.noImage") }),
            ("the camera is set to a video", .camera, { L("editor.camera.error.noVideo") }),
            ("the camera playback is out of range", .camera, { L("editor.camera.error.playback") }),
            ("proxy port out of range", .connection, { L("editor.proxy.error.port") }),
            ("proxy username and password", .connection, { L("editor.proxy.error.credentials") }),
            ("proxy host must be", .connection, { L("editor.proxy.error.host") }),
        ]
        if let match = known.first(where: { detail.hasPrefix($0.prefix) }) { return (match.text(), match.topic) }
        return (String(format: L("editor.error.invalid"), detail), nil)
    }
}

struct ProfileEditorView: View {
    enum Target: Identifiable {
        case new
        case existing(ProfileSummary)
        var id: String {
            switch self {
            case .new: return "new"
            case .existing(let summary): return summary.id.uuidString
            }
        }
    }

    let target: Target
    let onCreated: (_ id: UUID, _ launch: Bool) -> Void
    // The sheet stays alive during dismissal. A second click must never create
    // another profile, even when the first save needed no asynchronous work.
    @State private var committed = false
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var draft = ProfileDraft()
    @State private var loadedDraft: ProfileDraft?
    @State private var tagConflict: TagEditConflict?
    @State private var showingTemplates = false
    @State private var confirmingDiscard = false
    @State private var error: String?
    @State private var loaded = false
    @State private var showingGuard = false
    @State private var showingWhatSitesSee = false
    @State private var topic: ProfileEditorForm.Topic

    init(target: Target, initialTopic: ProfileEditorForm.Topic = .profile,
         onCreated: @escaping (UUID, Bool) -> Void) {
        self.target = target
        self.onCreated = onCreated
        _topic = State(initialValue: initialTopic)
    }

    /// A check run from the editor: Check, or Save finding a proxy's type.
    @State private var checking = false
    @State private var pendingSaveCheck: Task<Void, Never>?
    /// Add to the list, from the connection's part (`ProxyAddSheet`).
    @State private var addingProxy: ProxyAddRequest?
    @State private var choosingCookieFile = false
    @State private var choosingCameraImage = false
    @State private var choosingCameraVideo = false
    /// Feeds the separate camera preview window live (`CameraPreviewWindowController`).
    @StateObject private var cameraMirror = CameraMirror()
    /// The cookies pasted are being imported after Save: no second Save meanwhile.
    @State private var savingCookies = false
    /// The profile's settings could not be read: the form shows defaults, not them, and is never
    /// saved over them (R1). The Profiles list does not open the editor then; this is for settings
    /// that went bad while it was opening.
    @State private var settingsUnreadable = false
    /// The versions of the settings kept beside them (R4, R2), and the one the person asked to remove.
    @State private var keptVersions: [KeptSettings] = []
    @State private var removingVersion: String?
    @ObservedObject private var networkGuard = NetworkGuard.shared

    /// The glyph colour of a profile not created yet (it has no id).
    private static let newProfileAvatarID = UUID(uuid: (0x4C, 0x55, 0x4D, 0x45, 0x4E, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))

    var body: some View {
        Group {
            // The list as it changes: a check from here shows in its rows.
            if let proxies = model.proxyList {
                ObservingProxyList(proxies: proxies) { form(saved: $0.entries) }
            } else {
                form(saved: [])
            }
        }
        .onAppear(perform: load)
        // AppKit can otherwise dismiss the sheet directly while a text view
        // owns Escape, bypassing the footer button and the unsaved draft check.
        .interactiveDismissDisabled()
        .disabled(committed)
        .onDisappear(perform: cancelPendingSaveCheck)
        // Esc or Cancel with something changed asks first: one Esc lost a whole new profile — its
        // proxy, its pasted cookies, its notes.
        .confirmationDialog(L("editor.discard.title"), isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button(L("common.save"), action: save)
                .disabled(checking || savingCookies || settingsUnreadable)
            Button(L("editor.discard.confirm"), role: .destructive) { dismiss() }
            Button(L("editor.discard.keep"), role: .cancel) {}
        }
        .onChange(of: draft.camera) { cameraMirror.camera = draft.camera }
        // The launch's lookup answered after all while the editor is open: its warning goes.
        .onReceive(model.manager?.$proxyLocationUnknown.eraseToAnyPublisher() ?? Empty<Set<UUID>, Never>().eraseToAnyPublisher()) { unknown in
            if case .existing(let summary) = target, draft.proxyLocationLookupFailed, !unknown.contains(summary.id) {
                draft.proxyLocationLookupFailed = false
            }
        }
        .sheet(isPresented: $showingTemplates) {
            ProfileTemplateView(draft: $draft, isNew: target.isNew)
        }
        .sheet(item: $tagConflict) { conflict in
            TagConflictView(conflict: conflict) { chosen in
                // A later Save compares against precisely the version just shown.
                loadedDraft?.tags = conflict.current
                draft.tags = chosen
                draft.pendingTag = ""
                topic = .profile
                tagConflict = nil
            }
        }
        .sheet(isPresented: $showingGuard) { NetworkGuardSettingsView() }
        .sheet(item: $addingProxy) { request in
            if let proxies = model.proxyList {
                ProxyAddSheet(proxies: proxies, request: request, onAdded: useAddedProxy)
            }
        }
        .sheet(isPresented: $showingWhatSitesSee) {
            if case .existing(let profile) = target {
                WhatSitesSeeView(name: profile.name, snapshot: WhatSitesSee(profileID: profile.id, manager: { model.manager },
                                                                            launch: { await model.launch($0) }))
            }
        }
        .fileImporter(isPresented: $choosingCookieFile, allowedContentTypes: [.json, .plainText, .text, .data]) { result in
            if case let .success(url) = result { readCookieFile(url) }
        }
        .fileImporter(isPresented: $choosingCameraImage, allowedContentTypes: [.image]) { result in
            if case let .success(url) = result { readCameraMedia(url, isVideo: false) }
        }
        .fileImporter(isPresented: $choosingCameraVideo, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]) { result in
            if case let .success(url) = result { readCameraMedia(url, isVideo: true) }
        }
        .alert(L("editor.versions.removeTitle"), isPresented: Binding(get: { removingVersion != nil },
                                                                      set: { if !$0 { removingVersion = nil } })) {
            Button(L("editor.versions.remove"), role: .destructive) {
                if let file = removingVersion { removeVersion(file) }
                removingVersion = nil
            }
            Button(L("common.cancel"), role: .cancel) { removingVersion = nil }
        } message: {
            Text(L("editor.versions.removeMessage"))
        }
    }

    /// An image or video chosen for the substituted camera: its bytes are read into the draft (the
    /// app reads the file; the profile's pages never touch the disk). Too large, or unreadable, and
    /// the camera part shows why. Both are kept in the profile's settings, whichever is the source,
    /// and synced with them: an image up to `maxImageBytes`, and the two together no more than one
    /// sync object holds (`CameraSubstitution.maxMediaBytes`, `mediaFitsSync`) — before, a video of
    /// up to 12 MB was taken, and the profile's settings then never synced.
    private func readCameraMedia(_ url: URL, isVideo: Bool) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let limit = isVideo ? CameraSubstitution.maxMediaBytes : min(CameraSubstitution.maxImageBytes, CameraSubstitution.maxMediaBytes)
        let tooLarge = String(format: L("editor.camera.error.tooLarge"), CameraSubstitution.maxImageBytes / (1024 * 1024),
                              CameraSubstitution.maxMediaBytes / (1024 * 1024))
        // A file far over it is not read at all.
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            error = tooLarge
            return
        }
        do {
            let data = try Data(contentsOf: url)
            var camera = draft.camera
            if isVideo { camera.videoData = data } else { camera.imageData = data }
            guard data.count <= limit, camera.mediaFitsSync else {
                error = tooLarge
                return
            }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? (isVideo ? "video/mp4" : "image/jpeg")
            if isVideo { draft.takeCameraVideo(named: url.lastPathComponent, data: data, type: type) }
            else { draft.takeCameraImage(named: url.lastPathComponent, data: data, type: type) }
            error = nil
        } catch {
            self.error = String(format: L("editor.camera.error.read"), url.lastPathComponent)
        }
    }

    /// Opens the separate live preview window, which follows these settings and writes the crop and
    /// adjustments back.
    private func openCameraPreview() {
        cameraMirror.camera = draft.camera
        let cameraBinding = $draft.camera
        CameraPreviewWindowController.shared.present(mirror: cameraMirror) { camera in
            cameraBinding.wrappedValue = camera
        }
    }

    /// A cookie file chosen or dropped, read as Import Cookies reads one.
    private func readCookieFile(_ url: URL) {
        Task {
            let report = await model.readCookieFile(url)
            draft.takeCookieFile(named: url.lastPathComponent, report: report)
        }
    }

    private func form(saved: [ProxyListEntry]) -> some View {
        ProfileEditorForm(draft: $draft, topic: $topic, isNew: target.isNew, avatarID: avatarID, error: error,
                          guardReady: networkGuard.state == .ready, guardState: networkGuard.state,
                          onCancel: cancel, onSave: save, onTemplates: { showingTemplates = true }, onCreateAndLaunch: { save(launch: true) },
                          onGuardSettings: { showingGuard = true },
                          savedProxies: saved, checkingProxy: checking, onCheckProxy: checkProxy,
                          onAddProxy: { addingProxy = ProxyAddRequest(choice: $0) },
                          knownTags: knownTags, visibleScreen: WindowSizing.visibleScreen,
                          onChooseCookieFile: { choosingCookieFile = true }, onDropCookieFile: readCookieFile,
                          onChooseCameraImage: { choosingCameraImage = true },
                          onChooseCameraVideo: { choosingCameraVideo = true },
                          onOpenCameraPreview: openCameraPreview,
                          cameraAllowed: model.allowsCamera,
                          onOpenAccount: {
                              model.settingsSection = .account
                              openSettings()
                          },
                          isSaving: savingCookies, saveRefused: settingsUnreadable,
                          keptVersions: keptVersions, onUseVersion: useVersion, onRemoveVersion: { removingVersion = $0 },
                          onWhatSitesSee: target.isNew ? nil : { showingWhatSitesSee = true })
    }

    /// The tags of every profile, each once, for the tag field to offer.
    private var knownTags: [String] {
        var seen = Set<String>()
        return model.details.values.flatMap(\.tags)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .filter { seen.insert($0.lowercased()).inserted }
    }

    private var avatarID: UUID {
        if case .existing(let summary) = target { return summary.id }
        return Self.newProfileAvatarID
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if case .existing(let summary) = target {
            do {
                draft = ProfileDraft(name: summary.name, configuration: try model.configuration(for: summary.id),
                                     savedProxies: model.proxyList?.entries ?? [])
                draft.proxyLocationLookupFailed = model.manager?.proxyLocationUnknown.contains(summary.id) ?? false
                keptVersions = model.keptSettings(for: summary.id)
            } catch {
                settingsUnreadable = true
                self.error = String(format: L("editor.error.decrypt"), errorText(error))
            }
        } else {
            draft.name = String(format: L("editor.defaultName"), model.profiles.count + 1)
            // Settings → New Profiles.
            if !model.settings.newProfileMatchesConnection {
                draft.localeMode = .manual
            }
            draft.searchEngine = model.settings.newProfileSearchEngine
            draft.localRequests = model.settings.newProfileBlocksLocalRequests ? .protected : .allowed
            // WebRTC the way the connection goes (Settings → New Profiles), or off as before.
            draft.webRTC = model.settings.newProfileWebRTCAutomatic ? .automatic : .disabled
            if model.settings.newProfileRandomWindowSize, let visible = WindowSizing.visibleScreen {
                var generator = SystemRandomNumberGenerator()
                draft.setWindowSize(WindowSize.randomSafe(fitting: (Int(visible.width), Int(visible.height)), using: &generator))
                draft.windowSizeIsRandom = true
            }
        }
        loadedDraft = draft
    }

    /// Cancel: at once when nothing was changed since the form was loaded, after a question when
    /// something was.
    private func cancel() {
        guard !committed else { return }
        cancelPendingSaveCheck()
        if let loadedDraft, draft.hasEdits(since: loadedDraft) {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    /// "Use this version": the kept version becomes the profile's settings at once, the settings it
    /// replaces kept in its place; the form shows them. What the form held unsaved goes with it.
    private func useVersion(_ file: String) {
        guard case .existing(let summary) = target else { return }
        cancelPendingSaveCheck()
        do {
            try model.useKeptSettings(file, for: summary.id)
            draft = ProfileDraft(name: summary.name, configuration: try model.configuration(for: summary.id),
                                 savedProxies: model.proxyList?.entries ?? [])
            loadedDraft = draft
            keptVersions = model.keptSettings(for: summary.id)
            error = nil
        } catch {
            self.error = errorText(error)
        }
    }

    /// Removes a kept version once the person said so in the alert.
    private func removeVersion(_ file: String) {
        guard case .existing(let summary) = target else { return }
        do {
            try model.removeKeptSettings(file, for: summary.id)
            keptVersions = model.keptSettings(for: summary.id)
        } catch {
            self.error = errorText(error)
        }
    }

    /// Check: a proxy of the list through the list — what it finds is the entry's, as a check in
    /// the Proxies section — or the line of "New" on its own (nothing is added to the list).
    private func checkProxy() {
        guard !checking else { return }
        switch draft.proxyMode {
        case .direct, .privateRelay:
            return
        case .saved:
            guard let entry = draft.savedProxy else { return }
            checking = true
            Task {
                let result: ProxyCheckResult
                if let proxies = model.proxyList {
                    result = await proxies.checkProfileProxy(entry.proxy)
                } else {
                    result = await ProxyChecker.check(entry.proxy)
                }
                checking = false
                refreshSavedProxy()
                // Still the one chosen: where it exits is what the profile knows now.
                if let chosen = draft.savedProxy, chosen.id == entry.id { draft.remember(result, for: chosen.proxy) }
            }
        case .new:
            guard let proxy = draft.proxyLine.checkable else { return }
            checking = true
            Task {
                let result = await ProxyChecker.check(proxy)
                checking = false
                take(result, for: proxy)
            }
        }
    }

    /// A check of the line's proxy: kept by the line, and — while the line still names that proxy —
    /// where it exits is what the profile knows now.
    private func take(_ result: ProxyCheckResult, for proxy: ProxySettings) {
        draft.proxyLine.check = ProxyLine.Check(proxy: proxy, result: result)
        if draft.proxyLine.currentCheck?.proxy == proxy, let resolved = draft.proxyLine.proxy {
            draft.remember(result, for: resolved)
        }
    }

    /// What was just added to the list, for this profile: chosen from the list — or, a proxy whose
    /// type no check has found yet (it cannot be chosen there), as its line under New, which Save
    /// checks first.
    private func useAddedProxy(_ id: UUID) {
        guard let entry = model.proxyList?.list.entry(id) else { return }
        if entry.kindKnown {
            draft.proxyMode = .saved
            draft.choose(entry)
        } else {
            draft.proxyMode = .new
            draft.proxyLine = ProxyLine(proxy: entry.proxy, kindKnown: false)
        }
    }

    /// "From the list" holds the entry as it was when chosen: a check since may have found another
    /// type, and the list may have lost it.
    private func refreshSavedProxy() {
        guard let chosen = draft.savedProxy, let proxies = model.proxyList else { return }
        draft.savedProxy = proxies.list.entry(chosen.id)
    }

    private func cancelPendingSaveCheck() {
        guard let pendingSaveCheck else { return }
        pendingSaveCheck.cancel()
        self.pendingSaveCheck = nil
        checking = false
    }

    private func finish(_ id: UUID, launch: Bool) {
        if target.isNew { onCreated(id, launch) }
        dismiss()
    }

    private func save() { save(launch: false) }

    private func save(launch: Bool) {
        guard !committed, !checking, !savingCookies, !settingsUnreadable else { return }
        error = nil
        guard ProfileTags.committing(draft.pendingTag, to: draft.tags) != nil else {
            topic = .profile
            error = L("collection.tagLimit")
            return
        }
        // A profile set to the system camera is not saved until the camera is installed and on: it
        // would get no camera, which reads as broken (the owner, 11 November). The form goes to the
        // Camera part, where the steps are. Below the plan the camera is off at launch whatever it
        // holds, so nothing is refused there.
        if model.allowsCamera, draft.camera.usesSystemCamera, SystemCamera.shared.state != .active {
            topic = .camera
            error = L("editor.camera.system.error.notActive")
            return
        }
        // A line without a scheme whose type no check has found: Save checks it first — both
        // handshakes are tried, and the one that answers is the type. A proxy that answers neither
        // way is not saved; the field says why.
        if draft.needsKindCheck, let proxy = draft.proxyLine.checkable {
            checking = true
            let submitted = draft
            pendingSaveCheck = Task {
                let result = await ProxyChecker.check(proxy)
                guard !Task.isCancelled else { return }
                pendingSaveCheck = nil
                checking = false
                let editedSinceSave = draft.hasEdits(since: submitted)
                guard draft.proxyMode == .new, draft.proxyLine.checkable == proxy else { return }
                take(result, for: proxy)
                guard !editedSinceSave else { return }
                guard !draft.needsKindCheck else {
                    if draft.proxyLine.currentCheck?.proxy == proxy { error = L("editor.proxy.error.kindNotFound") }
                    return
                }
                // The type is known now; a proxy that does not work is not saved unseen: the check
                // is under the field, and Save again saves it as it is.
                guard result.isAlive else {
                    error = L("editor.proxy.error.notWorking")
                    return
                }
                save(launch: launch)
            }
            return
        }
        if draft.proxyMode == .saved { refreshSavedProxy() }
        do {
            let configuration = try draft.makeConfiguration()
            let id: UUID
            switch target {
            case .new:
                id = try model.createProfile(name: draft.name, configuration: configuration)
            case .existing(let summary):
                try model.updateProfile(summary.id, name: draft.name, configuration: configuration, originalTags: loadedDraft?.tags)
                id = summary.id
            }
            committed = true
            // Pasted a moment ago, and its reading (off the main thread) not over: read now.
            if draft.unreadCookieText != nil { draft.readCookieText() }
            // The cookies pasted or dropped: into the profile now if it runs, else queued
            // (encrypted) for its next launch, before its first page loads — as Import Cookies.
            if let cookies = draft.cookieReport?.cookies, !cookies.isEmpty {
                savingCookies = true
                Task {
                    do {
                        _ = try await model.importCookies(cookies, into: id)
                        finish(id, launch: launch)
                    } catch {
                        // Leave the saved profile stopped so the user can fix the import.
                        model.showError(String(format: L("editor.cookies.error"), errorText(error)))
                        finish(id, launch: false)
                    }
                }
                return
            }
            finish(id, launch: launch)
        } catch let conflict as TagEditConflict {
            tagConflict = conflict
        } catch {
            // Said in the person's words, with the part of the form where it is mended in view.
            let problem = ProfileDraft.saveProblem(error)
            self.error = problem.text
            if let part = problem.topic { topic = part }
        }
    }
}

private extension ProfileEditorView.Target {
    var isNew: Bool { if case .new = self { return true } else { return false } }
}

/// Shows `content` again whenever the proxy list changes.
struct ObservingProxyList<Content: View>: View {
    @ObservedObject var proxies: ProxyListModel
    @ViewBuilder let content: (ProxyListModel) -> Content

    var body: some View { content(proxies) }
}
