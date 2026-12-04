import AppKit
import BrowserCore
import SwiftUI
import UniformTypeIdentifiers

/// The profile editor's body: a header with the profile's glyph and where it exits, one screen of
/// every setting in parts — an index on the left jumps to one — and a footer with Cancel
/// and Save. Pure presentation over a `ProfileDraft` binding, so it can be rendered with sample
/// data (`--render-ui-snapshots`).
struct ProfileEditorForm: View {
    /// The editor's parts, in the order the screen shows them.
    enum Topic: String, CaseIterable, Identifiable {
        case profile, connection, identity, window, location, camera, privacy, data
        var id: String { rawValue }

        var titleKey: String {
            switch self {
            case .profile: return "editor.topic.profile"
            case .connection: return "editor.topic.connection"
            case .identity: return "editor.topic.identity"
            case .window: return "editor.topic.window"
            case .location: return "editor.topic.location"
            case .camera: return "editor.topic.camera"
            case .privacy: return "editor.topic.privacy"
            case .data: return "editor.topic.data"
            }
        }

        var symbol: String {
            switch self {
            case .profile: return "person.crop.square"
            case .connection: return "network"
            case .identity: return "safari"
            case .window: return "macwindow"
            case .location: return "location"
            case .camera: return "camera"
            case .privacy: return "hand.raised"
            case .data: return "externaldrive"
            }
        }
    }

    @Binding var draft: ProfileDraft
    /// The part the index marks, and the one the screen opens on.
    @Binding var topic: Topic
    var isNew: Bool
    /// Keeps the glyph's colour the same as in the Profiles list.
    var avatarID: UUID
    var error: String?
    /// The network guard is ready: WebRTC can go through a SOCKS5 proxy (`NetworkGuard`).
    var guardReady: Bool
    /// Where the network guard stands, for what WebRTC comes to (`WebRTCGate.outlook`); nil: ready
    /// or not installed, as `guardReady` says.
    var guardState: NetworkGuardState? = nil
    var onCancel: () -> Void = {}
    var onSave: () -> Void = {}
    var onTemplates: (() -> Void)?
    var onCreateAndLaunch: () -> Void = {}
    var onGuardSettings: () -> Void = {}
    /// The proxy list, for "From the list"; proxies whose type no check has found yet cannot be
    /// chosen (they are given to no profile).
    var savedProxies: [ProxyListEntry] = []
    /// A check run from the editor (Check, or Save finding a type) is under way.
    var checkingProxy = false
    var onCheckProxy: () -> Void = {}
    /// Add to the list, beside the connection's choice — a proxy, a link, OpenVPN — the profile
    /// then using what was added (`ProfileEditorView`).
    var onAddProxy: (ProxyAddChoice) -> Void = { _ in }
    /// The tags of the other profiles, offered under the tag field.
    var knownTags: [String] = []
    /// This Mac's screen less its menu bar and Dock: a window size larger than it is said to be.
    var visibleScreen: CGSize?
    var onChooseCookieFile: () -> Void = {}
    var onDropCookieFile: (URL) -> Void = { _ in }
    /// Pick an image or a video for the substituted camera (the host view reads the file).
    var onChooseCameraImage: () -> Void = {}
    var onChooseCameraVideo: () -> Void = {}
    /// The system virtual camera's install state, for the delivery choice (`SystemCamera`).
    @ObservedObject private var systemCamera = SystemCamera.shared
    /// Opens the separate camera preview window (`CameraPreviewWindowController`).
    var onOpenCameraPreview: () -> Void = {}
    /// Whether the plan opens camera substitution (pro and team). When false the camera section shows
    /// only that it is a paid feature, and nothing of it can be set (docs/CAMERA.md).
    var cameraAllowed: Bool = true
    /// Settings › Account, from the camera's "a plan's feature" (nil: no way there, the snapshots).
    var onOpenAccount: (() -> Void)?
    /// Saved, and its cookies being imported: Save waits.
    var isSaving = false
    /// The profile's settings could not be read: Save would put the form's defaults in their place.
    var saveRefused = false
    /// The versions of the profile's settings kept beside them (R4, R2): shown at the top of its
    /// first part, each to use or to remove — none goes but by the person's hand.
    var keptVersions: [KeptSettings] = []
    var onUseVersion: (String) -> Void = { _ in }
    var onRemoveVersion: (String) -> Void = { _ in }
    /// What sites see of the profile as it is saved (an existing profile; nil for a new one).
    var onWhatSitesSee: (() -> Void)?

    static let size = CGSize(width: 822, height: 686)
    @State private var visibleTopic: Topic?
    @State private var fields: [ProfileField] = []
    @State private var findingField = false
    @State private var highlight: ProfileField?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                HStack(spacing: 0) {
                    EditorSidebar(name: draft.name.isEmpty ? L("editor.name") : draft.name,
                                  detail: ProfileRowItem.appearsAs(DeviceGenerations.resolved(id: draft.deviceGenerationID),
                                                                   safariVersion: draft.safariVersion, hostSafariVersion: HostSafari.version),
                                  items: Topic.allCases, selected: visibleTopic ?? topic,
                                  title: { L($0.titleKey) }, symbol: { $0.symbol }, select: { part in
                                      withAnimation(Theme.appearAnimation) { scroll.scrollTo(part.id, anchor: .top) }
                                  }, icon: {
                                      ProfileAvatar(name: draft.name.isEmpty ? "?" : draft.name, id: avatarID,
                                                    size: 42, style: draft.avatarStyle)
                                  }, actions: {
                                      Button { findingField = true } label: {
                                          HStack {
                                              Label(L("editor.find"), systemImage: "magnifyingglass")
                                              Spacer()
                                              KeyCap(keys: "⌘F", small: true)
                                          }
                                      }
                                      .buttonStyle(.lumenGhost)
                                      .editorShortcut(KeyboardShortcut("f", modifiers: .command))
                                      .padding(.horizontal, 12)
                                      .padding(.bottom, 8)
                                      #if DEBUG
                                      .background(SettingsFlowCheck.mark(.findField))
                                      #endif
                                      if let onWhatSitesSee {
                                          Button(action: onWhatSitesSee) {
                                              Label(L("profiles.row.whatSitesSee"), systemImage: "eye")
                                          }
                                          .buttonStyle(.lumenGhost)
                                          .help(L("editor.whatSitesSee.help"))
                                          .padding(10)
                                      }
                                  })
                        .frame(width: 232)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(Topic.allCases) { part in
                                VStack(alignment: .leading, spacing: 16) {
                                    if part == .profile { header } else { EditorSectionTitle(title: L(part.titleKey)) }
                                    sectionContent(part)
                                }
                                .editorAnchor(part.id)
                            }
                        }
                        .padding(.horizontal, 26)
                        .padding(.bottom, 28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .environment(\.highlightedProfileField, highlight)
                    .onPreferenceChange(ProfileFields.self) { fields = $0 }
                    .trackEditorSection { id in
                        guard let part = Topic(rawValue: id), visibleTopic != part else { return }
                        // The initial geometry can arrive before the requested section is scrolled into view.
                        if visibleTopic == nil && part == .profile && topic != .profile { return }
                        visibleTopic = part
                        if topic != part { topic = part }
                    }
                    .onAppear {
                        let initial = topic
                        guard initial != .profile else { return }
                        DispatchQueue.main.async { scroll.scrollTo(initial.id, anchor: .top) }
                    }
                    .onChange(of: topic) {
                        // Validation can request a section. Scrolling itself must never start a second jump.
                        guard topic != visibleTopic else { return }
                        withAnimation(Theme.appearAnimation) { scroll.scrollTo(topic.id, anchor: .top) }
                    }
                }
                .sheet(isPresented: $findingField) {
                    CommandPaletteView(commands: fields.map { field in
                        field.command(available: fields) {
                            highlight = field
                            withAnimation(reduceMotion ? nil : Theme.appearAnimation) {
                                scroll.scrollTo(field, anchor: .center)
                            }
                        }
                    }, findingField: true, onClose: { findingField = false })
                }
                .task(id: highlight) {
                    guard highlight != nil else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    highlight = nil
                }
            }
            footer
        }
        .sheetFrame(width: Self.size.width, height: Self.size.height)
        .editorExit(onCancel)
        .editorSurface()
        .tint(Theme.accentFill)
    }

    @ViewBuilder
    private func sectionContent(_ part: Topic) -> some View {
        switch part {
        case .profile: profile
        case .connection: connection
        case .identity: identity
        case .window: windowPart
        case .location: location
        case .camera: camera
        case .privacy: privacy
        case .data: data
        }
    }

    // MARK: Header and footer

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(isNew ? L("editor.title.new") : L("editor.title.edit"))
                    .lumenHeadingTitle()
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let onTemplates {
                    Button(action: onTemplates) {
                        Label(L("template.open"), systemImage: "square.on.square")
                    }
                    .buttonStyle(.lumenSecondary)
                    .disabled(checkingProxy || isSaving || saveRefused)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.templates))
                    #endif
                }
            }
            subtitle
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        HStack(spacing: 6) {
            if draft.hasProxy, let location = draft.knownProxyLocation, let code = location.countryCode {
                CountryFlag(code: code, size: 12)
                Text(verbatim: "\(CountryNames.name(for: code)) · \(location.timeZoneIdentifier)")
            } else if draft.hasProxy {
                Image(systemName: "network").font(.system(size: 11))
                Text(L("editor.subtitle.proxy"))
            } else if isNew {
                Text(L("editor.subtitle.new"))
            } else {
                Image(systemName: "arrow.right").font(.system(size: 10, weight: .medium))
                Text(L("editor.subtitle.direct"))
            }
        }
        .font(.lumenSecondary)
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 8) {
                if let error {
                    // Up to four lines: the longer reasons (a proxy whose type no check found) were
                    // cut at two, mid-sentence.
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.danger)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else if checkingProxy || isSaving {
                    // Save waits for a check, or for the pasted cookies to go in: said, not a dead button.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L(isSaving ? "editor.footer.savingCookies" : "editor.footer.checking"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textSecondary)
                    }
                } else {
                    Text(L(isNew ? "editor.footer.note.new" : "editor.footer.note"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(L("common.cancel"), action: onCancel)
                    .buttonStyle(.lumenGhost)
                    .editorShortcut(.cancelAction)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.cancelEditor))
                    #endif
                if isNew {
                    Button(action: onCreateAndLaunch) {
                        Label(L("editor.createAndLaunch"), systemImage: "play.fill")
                    }
                    .buttonStyle(.lumenSecondary)
                    .disabled(checkingProxy || isSaving || saveRefused)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.createAndLaunch))
                    #endif
                }
                // Return keeps its existing action.
                Button(L(isNew ? "editor.create" : "common.save"), action: onSave)
                    .buttonStyle(.lumenPrimary)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.saveEditor))
                    #endif
                    .editorShortcut(.defaultAction)
                    .disabled(checkingProxy || isSaving || saveRefused)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .frame(minHeight: 60)
        }
    }

    // MARK: Profile

    private var profile: some View {
        VStack(alignment: .leading, spacing: 15) {
            if !keptVersions.isEmpty {
                keptVersionsPart
                EditorDivider()
            }
            EditorField(L("editor.name")) {
                TextField(L("editor.name"), text: $draft.name, prompt: Text(verbatim: ""))
                    .onSubmit(onSave)
                    .lumenField()
            }
            .profileField("editor.name", .profile)
            EditorField(L("editor.avatar")) {
                AvatarChoice(draft: $draft, avatarID: avatarID)
            }
            .profileField("editor.avatar", .profile)
            EditorField(L("editor.tags")) {
                TagEditor(tags: $draft.tags, suggestions: knownTags, text: $draft.pendingTag)
            }
            .profileField("editor.tags", .profile)
            EditorField(L("editor.notes")) {
                LumenNoteEditor(text: $draft.notes, label: L("editor.notes"), placeholder: L("editor.notes.placeholder"))
                if draft.notes.nonblankNote.count > ProfileConfiguration.maximumNotesLength {
                    EditorNote(ProfileDraft.noteLimitMessage, tone: .warning)
                }
                EditorNote(L("editor.labels.note"))
            }
            .profileField("editor.notes", .profile)
            HStack(alignment: .top, spacing: 18) {
                EditorField(L("editor.startURL")) {
                    TextField(L("editor.startURL"), text: $draft.startURL, prompt: Text(verbatim: ""))
                        .lumenField(draft.searchEngine.defaultStartURL?.absoluteString ?? "https://example.com", isEmpty: draft.startURL.isEmpty)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.startAddress))
                        #endif
                }
                .profileField("editor.startURL", .profile)
                EditorField(L("editor.search")) {
                    EditorChoice(label: L("editor.search"), selection: $draft.searchEngine,
                                 symbol: { _ in "magnifyingglass" },
                                 options: SearchEngine.allCases.map { ($0, $0.name) })
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.searchEngine))
                        #endif
                    EditorNote(L("editor.search.note"))
                }
                .profileField("editor.search", .profile)
                .frame(width: 226)
            }
            EditorToggle(L("editor.ephemeral.title"), detail: L("editor.ephemeral.detail"), isOn: $draft.ephemeral)
                .profileField("editor.ephemeral.title", .profile)
        }
    }

    /// Each kept version: where it is from, when its settings were changed and kept, its proxy,
    /// and what can be done with it. One that does not open is shown as such, with nothing to do.
    private var keptVersionsPart: some View {
        VStack(alignment: .leading, spacing: 10) {
            EditorGroupTitle(L("editor.versions.title"))
                .profileField("editor.versions.title", .profile)
            if keptVersions.count > KeptSettings.reviewAbove {
                EditorNote(String(format: L("editor.versions.review"), keptVersions.count), tone: .warning)
            } else {
                EditorNote(L("editor.versions.note"))
            }
            ForEach(keptVersions, id: \.file) { version in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.versionOrigin(version))
                            .font(.lumenBody)
                            .foregroundStyle(Theme.textPrimary)
                        Text(Self.versionDetail(version))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if version.configuration != nil {
                        Button(L("editor.versions.use")) { onUseVersion(version.file) }
                            .buttonStyle(.lumenSecondary)
                        Button(L("editor.versions.remove")) { onRemoveVersion(version.file) }
                            .buttonStyle(.lumenSecondary)
                    }
                }
            }
        }
    }

    static func versionOrigin(_ version: KeptSettings) -> String {
        switch version.origin {
        case .thisMac: return version.device.map { String(format: L("editor.versions.thisMacNamed"), $0) } ?? L("editor.versions.thisMac")
        case .otherDevice: return L("editor.versions.otherDevice")
        case .restored: return L("editor.versions.restored")
        case .replaced: return L("editor.versions.replaced")
        case .unknown: return L("editor.versions.unknown")
        }
    }

    /// "Changed Oct 31, 14:02 · kept Nov 1, 09:10 · through proxy.example:1080".
    static func versionDetail(_ version: KeptSettings) -> String {
        guard let configuration = version.configuration else { return L("editor.versions.unreadable") }
        let changed = version.editedAt.map { $0.shown(date: .abbreviated, time: .shortened) } ?? L("editor.versions.neverChanged")
        let exit: String
        if configuration.checkPrivateRelayAtLaunch {
            exit = L("editor.proxy.mode.privateRelay")
        } else if let proxy = configuration.proxy {
            exit = String(format: L("editor.versions.proxy"), proxy.displayAddress)
        } else {
            exit = L("editor.versions.direct")
        }
        return String(format: L("editor.versions.detail"), changed, version.keptAt.shown(date: .abbreviated, time: .shortened), exit)
    }

    // MARK: Identity

    private var identity: some View {
        let generation = DeviceGenerations.resolved(id: draft.deviceGenerationID)
        return VStack(alignment: .leading, spacing: 14) {
            EditorRow(L("editor.generation")) {
                // This Mac's Safari, by its version (the catalog name said "macOS 26" on a Mac with
                // Safari 27). The iPhone and iPad views are gone (the owner, 16 November): there is
                // nothing else to choose.
                Text(generation.matchesEngine ? String(format: L("gen.macos.host"), HostSafari.version) : L(generation.nameKey))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
            }
            .profileField("editor.generation", .identity)
            if generation.matchesEngine && !draft.customUserAgent {
                safariVersionChoice
            }
            EditorDivider()
            EditorToggle(L("editor.ua.useCustom"), isOn: $draft.customUserAgent)
                .profileField("editor.ua.useCustom", .identity)
            if draft.customUserAgent {
                EditorField(L("editor.ua.field")) {
                    TextField(L("editor.ua.field"), text: $draft.userAgent, prompt: Text(verbatim: ""), axis: .vertical)
                        .lineLimit(2...4)
                        .lumenField("Mozilla/5.0 (…)", isEmpty: draft.userAgent.isEmpty, height: nil)
                }
                .profileField("editor.ua.field", .identity)
            } else {
                EditorField(L("editor.ua.effective")) {
                    Text(generation.userAgent(hostSafariVersion: draft.safariVersion ?? HostSafari.version))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Theme.field))
                }
                .profileField("editor.ua.effective", .identity)
            }
        }
    }

    /// The Safari version the profile names: Auto (this Mac's), or one of the recent ones, marked
    /// by how far it is from the engine — which does not change.
    @ViewBuilder
    private var safariVersionChoice: some View {
        let versions = SafariVersions.recent
            + (draft.safariVersion.map { SafariVersions.recent.contains($0) ? [] : [$0] } ?? [])
        EditorField(L("editor.safari.version")) {
            EditorChoice(label: L("editor.safari.version"), selection: $draft.safariVersion,
                         symbol: { $0 == nil ? "wand.and.stars" : "safari" },
                         options: [(nil, String(format: L("editor.safari.auto"), HostSafari.version))]
                             + versions.map { (Optional($0), Self.versionName($0)) })
        }
        .profileField("editor.safari.version", .identity)
        EditorNote(String(format: L("editor.safari.honest"), HostSafari.version))
        if let named = draft.safariVersion {
            switch SafariVersions.distance(of: named, fromHost: HostSafari.version) {
            case .far: EditorNote(String(format: L("editor.safari.far"), named, HostSafari.version), tone: .warning)
            case .close: EditorNote(String(format: L("editor.safari.close"), named, HostSafari.version))
            case .same: EmptyView()
            }
        }
    }

    /// "26.4", or "26.4 — far from the engine, risky".
    static func versionName(_ version: String) -> String {
        SafariVersions.distance(of: version, fromHost: HostSafari.version) == .far
            ? String(format: L("editor.safari.risky"), version) : version
    }

    /// What the WebRTC choice comes to for this profile at its next launch, with its proxy as the
    /// form has it now and the network guard as it stands (`WebRTCGate.outlook`). A proxy whose type
    /// is not known yet is taken for one that carries no UDP.
    private var webRTCOutlook: WebRTCOutlook {
        var proxy: ProxySettings?
        if draft.hasProxy {
            proxy = draft.chosenProxy ?? ProxySettings(kind: .httpConnect, host: "proxy.invalid", port: 1)
            proxy?.excludedDomains = draft.proxyExcludedDomains.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return WebRTCGate.outlook(mode: draft.webRTC, proxy: proxy, ownProcess: ProfileProcess.isEnabled,
                                  guardState: guardState ?? (guardReady ? .ready : .notInstalled))
    }

    /// The outlook in words: what happens, said plainly, beginning with "Now:" (the inspector says
    /// the same, shorter: `ProfileInspectorView`).
    static func webRTCOutlookText(_ outlook: WebRTCOutlook) -> String {
        switch outlook {
        case .native(.unrestricted): return L("editor.webrtc.now.likeSafari")
        case .native(.relayOnly): return L("editor.webrtc.now.relayNoProxy")
        case .native(.disabled), .silentByChoice: return L("editor.webrtc.now.silent")
        case .throughProxy: return L("editor.webrtc.now.throughProxy")
        case .silentHTTPProxy: return L("editor.webrtc.now.silentHTTP")
        case .removed(.guardNotInBuild?): return L("editor.webrtc.now.removedNoGuardInBuild")
        case .removed(.notOwnProcess?): return L("editor.webrtc.now.removedNotOwnProcess")
        case .removed(_?): return L("editor.webrtc.now.removedGuard")
        case .removed(nil): return L("editor.webrtc.now.removed")
        case .removedBypass: return L("editor.webrtc.now.removedBypass")
        }
    }

    /// The network guard's settings help: it is in this build, the profile runs in its own process,
    /// and only the guard keeps WebRTC out of the pages.
    static func webRTCOutlookLeadsToGuard(_ outlook: WebRTCOutlook) -> Bool {
        guard case .removed(let reason?) = outlook else { return false }
        return reason != .guardNotInBuild && reason != .notOwnProcess
    }

    /// Said as a warning: WebRTC taken out of the pages, which a site can tell.
    static func webRTCOutlookWarns(_ outlook: WebRTCOutlook) -> Bool {
        switch outlook {
        case .removed, .removedBypass: return true
        case .native, .throughProxy, .silentByChoice, .silentHTTPProxy: return false
        }
    }

    // MARK: Connection

    private var connection: some View {
        VStack(alignment: .leading, spacing: 14) {
            EditorField(L("editor.proxy.connection")) {
                HStack(spacing: 10) {
                    LumenSegmented(selection: $draft.proxyMode,
                                   options: ProfileDraft.ProxyMode.allCases.map { (value: $0, title: L($0.labelKey)) })
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(L("editor.proxy.connection"))
                    Spacer(minLength: 8)
                    // A proxy, a link (VLESS, VMess, Trojan, Shadowsocks) or OpenVPN — the same
                    // choices as the Proxies section's Add; what is added is this profile's.
                    ProxyAddButton(title: L("editor.proxy.add"), prominent: false, choose: onAddProxy)
                }
            }
            .profileField("editor.proxy.connection", .connection)
            #if DEBUG
            .background(SettingsFlowCheck.mark(.connectionField))
            #endif
            switch draft.proxyMode {
            case .direct:
                EditorNote(L("editor.proxy.none.note"))
            case .privateRelay:
                EditorRow(L("connection.privateRelay")) {
                    Button(L("editor.privateRelay.settings")) { SystemOpen.openICloudSettings() }
                        .buttonStyle(.lumenSecondary)
                        .accessibilityIdentifier("LumenOpenICloudSettings")
                }
                .profileField("connection.privateRelay", .connection)
                EditorNote(L("editor.privateRelay.note"))
                EditorNote(L("editor.privateRelay.scope"), tone: .warning)
            case .saved:
                savedProxyChoice
            case .new:
                EditorField(L("proxyLine.field")) {
                    ProxyLineField(line: $draft.proxyLine, checking: checkingProxy, onCheck: onCheckProxy)
                }
                .profileField("proxyLine.field", .connection)
                EditorNote(L("editor.proxy.new.note"))
            }
            if draft.hasProxy {
                EditorField(L("editor.proxy.bypass")) {
                    TextField(L("editor.proxy.bypass"), text: $draft.proxyExcludedDomains, prompt: Text(verbatim: ""))
                        .lumenField("localhost, example.com", isEmpty: draft.proxyExcludedDomains.isEmpty)
                }
                .profileField("editor.proxy.bypass", .connection)
                ProxyLocationCard(draft: $draft)
                if draft.localeMode == .connection {
                    EditorNote(L("editor.tz.fromProxy.note"))
                }
                EditorToggle(L("editor.proxy.warnIPChange"), detail: L("editor.proxy.warnIPChange.note"),
                             isOn: $draft.warnOnProxyIPChange)
                    .profileField("editor.proxy.warnIPChange", .connection)
            }
            EditorDivider()
            EditorField(L("editor.webrtc")) {
                EditorChoice(label: L("editor.webrtc"), selection: $draft.webRTC,
                             symbol: { value in
                                 switch value {
                                 case .automatic: return "wand.and.stars"
                                 case .disabled: return "nosign"
                                 case .relayOnly: return "arrow.triangle.branch"
                                 case .unrestricted: return "globe"
                                 }
                             },
                             options: [
                                 (.automatic, L("editor.webrtc.automatic")),
                                 (.disabled, L("editor.webrtc.disabled")),
                                 (.relayOnly, L("editor.webrtc.relay")),
                                 (.unrestricted, L("editor.webrtc.unrestricted")),
                             ])
            }
            .profileField("editor.webrtc", .connection)
            // What it comes to now, for this profile: its proxy's type, the network guard.
            EditorNote(Self.webRTCOutlookText(webRTCOutlook), tone: Self.webRTCOutlookWarns(webRTCOutlook) ? .warning : .plain)
            if Self.webRTCOutlookLeadsToGuard(webRTCOutlook) {
                Button(L("editor.webrtc.guardSettings"), action: onGuardSettings)
                    .buttonStyle(.link)
                    .foregroundStyle(Theme.accent)
            }
            if draft.hasProxy { EditorNote(L("editor.network.footer")) }
        }
    }

    // MARK: Window

    private var windowPart: some View {
        VStack(alignment: .leading, spacing: 14) {
            EditorField(L("editor.window.size")) {
                EditorChoice(label: L("editor.window.size"), selection: $draft.windowChoice,
                             symbol: { value in
                                 switch value {
                                 case .app: return "display"
                                 case .mac: return "laptopcomputer"
                                 case .custom: return "slider.horizontal.3"
                                 }
                             },
                             options: [(.app, L("editor.window.app"))]
                                 + MacScreen.allCases.map { (.mac($0), Self.presetName($0)) }
                                 + [(.custom, L("editor.window.custom"))],
                             detailSeparator: " — ", groupBySymbol: true)
            }
            .profileField("editor.window.size", .window)
            if draft.windowChoice == .custom {
                HStack(spacing: 8) {
                    TextField(L("editor.window.width"), text: $draft.windowWidth, prompt: Text(verbatim: ""))
                        .lumenField("1280", isEmpty: draft.windowWidth.isEmpty)
                        .frame(width: 96)
                    Text(verbatim: "×").foregroundStyle(Theme.textSecondary)
                    TextField(L("editor.window.height"), text: $draft.windowHeight, prompt: Text(verbatim: ""))
                        .lumenField("800", isEmpty: draft.windowHeight.isEmpty)
                        .frame(width: 96)
                    Text(L("editor.window.points"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                }
                if draft.windowSizeIsRandom {
                    EditorNote(L("editor.window.random"))
                }
            }
            if let warning = windowWarning {
                EditorNote(warning, tone: .warning)
            }
            EditorNote(L("editor.window.note"))
        }
    }

    /// "14.2″ MacBook Pro — 1512 × 945": a preset by its Mac and the window it gives.
    static func presetName(_ screen: MacScreen) -> String {
        let frame = WindowSize.mac(screen: screen).frame
        return String(format: L("editor.window.preset"), screen.diagonal, screen.family, frame.width, frame.height)
    }

    /// Said when the size cannot be had: numbers that are not a window, or a window larger than
    /// this Mac's screen allows — with the size it will really be.
    private var windowWarning: String? {
        if draft.windowChoice == .custom && draft.windowSize == nil && !(draft.windowWidth.isEmpty && draft.windowHeight.isEmpty) {
            return String(format: L("editor.window.error"), WindowSize.minimumWidth, WindowSize.maximumWidth,
                          WindowSize.minimumHeight, WindowSize.maximumHeight)
        }
        guard let size = draft.windowSize, let visible = visibleScreen else { return nil }
        let frame = size.frame
        guard CGFloat(frame.width) > visible.width || CGFloat(frame.height) > visible.height else { return nil }
        let fitted = WindowSizing.fitted(size, in: visible)
        return String(format: L("editor.window.tooLarge"), Int(visible.width), Int(visible.height),
                      Int(fitted.width), Int(fitted.height))
    }

    // MARK: Location and language

    private var location: some View {
        VStack(alignment: .leading, spacing: 14) {
            EditorField(L("editor.geo")) {
                HStack(spacing: 8) {
                    if draft.geoMode == .fixed {
                        Button(L("editor.geo.reset")) { draft.resetGeolocation() }
                            .buttonStyle(.lumenGhost)
                            .help(L("editor.geo.reset.help"))
                    }
                    EditorChoice(label: L("editor.geo"), selection: $draft.geoMode,
                                 symbol: { $0 == .deny ? "location.slash" : "mappin.and.ellipse" },
                                 options: ProfileDraft.GeoMode.allCases.map { ($0, L($0.labelKey)) })
                }
            }
            .profileField("editor.geo", .location)
            if draft.geoMode == .fixed {
                LocationPicker(latitude: $draft.latitude, longitude: $draft.longitude, accuracy: $draft.accuracy,
                               proxyPlace: draft.proxyPlace)
                HStack(alignment: .top, spacing: 12) {
                    EditorField(L("editor.geo.lat")) { TextField(L("editor.geo.lat"), text: $draft.latitude, prompt: Text(verbatim: "")).lumenField("52.52", isEmpty: draft.latitude.isEmpty) }
                        .profileField("editor.geo.lat", .location)
                    EditorField(L("editor.geo.lon")) { TextField(L("editor.geo.lon"), text: $draft.longitude, prompt: Text(verbatim: "")).lumenField("13.405", isEmpty: draft.longitude.isEmpty) }
                        .profileField("editor.geo.lon", .location)
                    EditorField(L("editor.geo.accuracy")) { TextField(L("editor.geo.accuracy"), text: $draft.accuracy, prompt: Text(verbatim: "")).lumenField("50", isEmpty: draft.accuracy.isEmpty) }
                        .frame(width: 120)
                        .profileField("editor.geo.accuracy", .location)
                }
                EditorNote(L("editor.geo.search.privacy"))
            }
            EditorNote(L("editor.geo.engine.note"))
            EditorDivider()
            localeChoice
            EditorNote(L("editor.location.footer"))
        }
    }

    /// Time zone and language: from the connection, chosen, or a place picked at random. The three
    /// choices are wider than a row has room for beside their title (which was squeezed into a
    /// column a word wide, "langu-age"): they go under it.
    @ViewBuilder
    private var localeChoice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("editor.locale"))
                .font(.lumenLabel)
                .foregroundStyle(Theme.textPrimary)
                .profileField("editor.locale", .location)
            LumenSegmented(selection: localeMode,
                           options: [(value: LocaleSource.connection, title: L("editor.locale.connection")),
                                     (value: LocaleSource.manual, title: L("editor.locale.manual")),
                                     (value: LocaleSource.random, title: L("editor.locale.random"))])
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("editor.locale"))
        }
        switch draft.localeMode {
        case .connection:
            if draft.proxyMode == .privateRelay {
                EditorNote(L("editor.privateRelay.locale"))
            } else {
                EditorNote(L(draft.hasProxy ? "editor.locale.connection.proxy" : "editor.locale.connection.direct"))
            }
        case .manual:
            EditorField(L("editor.tz")) {
                EditorChoice(label: L("editor.tz"), selection: $draft.timeZone,
                             symbol: { _ in "clock" },
                             options: ProfileEditorForm.timeZones.map { ($0, $0) })
            }
            .profileField("editor.tz", .location)
            EditorField(L("editor.language")) {
                EditorChoice(label: L("editor.language"), selection: $draft.language,
                             symbol: { $0.isEmpty ? "desktopcomputer" : "globe" },
                             options: [("", L("editor.language.thisMac"))]
                                 + Self.languageChoices(including: draft.language).map { ($0, Self.languageName($0)) })
            }
            .profileField("editor.language", .location)
        case .random:
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("editor.locale.randomChosen"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                    Text(verbatim: randomSummary)
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                }
                Spacer(minLength: 12)
                Button(L("editor.locale.pickAnother")) { draft.pickRandomPlace() }
                    .buttonStyle(.lumenSecondary)
            }
        }
        if let mismatch = localeMismatch {
            EditorNote(mismatch, tone: .warning)
        }
        EditorNote(L("editor.language.note"))
        EditorToggle(L("editor.menusInAppLanguage"), detail: L("editor.menusInAppLanguage.detail"), isOn: $draft.menusInAppLanguage)
            .profileField("editor.menusInAppLanguage", .location)
        if draft.menusInAppLanguage {
            EditorNote(L("editor.menusInAppLanguage.on"), tone: .warning)
        }
    }

    /// Switching to Random picks a place at once.
    private var localeMode: Binding<LocaleSource> {
        Binding(get: { draft.localeMode },
                set: { mode in
                    if mode == .random { draft.pickRandomPlace() } else { draft.localeMode = mode }
                })
    }

    /// "Germany · Europe/Berlin · de-DE".
    private var randomSummary: String {
        let country = draft.randomPlace.map { CountryNames.name(for: $0.country) }
        return ([country, draft.timeZone, draft.language.isEmpty ? nil : draft.language] as [String?])
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Said when a time zone of the profile's own is not where its proxy was last seen to come out.
    private var localeMismatch: String? {
        guard draft.localeMode != .connection, draft.hasProxy, let location = draft.knownProxyLocation,
              location.timeZoneIdentifier != draft.timeZone else { return nil }
        let place = location.countryCode.map(CountryNames.name(for:)) ?? location.timeZoneIdentifier
        return String(format: L("editor.locale.mismatch"), draft.timeZone, place)
    }

    /// The languages offered, with the one chosen even when it is not among them.
    static func languageChoices(including chosen: String) -> [String] {
        let all = LocalePlaces.languages
        return chosen.isEmpty || all.contains(chosen) ? all : all + [chosen]
    }

    /// "Deutsch (Deutschland) — de-DE" in the app's language — the interface's, not the Mac's: with
    /// `Locale.current` a Russian editor on a Mac set to English listed "German (Germany)".
    static func languageName(_ tag: String) -> String {
        let name = Localization.locale.localizedString(forIdentifier: tag) ?? tag
        return name == tag ? tag : "\(name) — \(tag)"
    }

    // MARK: Privacy

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 14) {
            EditorField(L("editor.local")) {
                LumenSegmented(selection: $draft.localRequests,
                               options: [(value: LocalRequests.protected, title: L("editor.local.protected")),
                                         (value: LocalRequests.allowed, title: L("editor.local.allowed"))])
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(L("editor.local"))
            }
            .profileField("editor.local", .privacy)
            if draft.localRequests == .allowed && !draft.hasProxy {
                EditorNote(L("editor.local.allowedWarning"), tone: .warning)
            }
            EditorNote(L("editor.local.note"))
            EditorDivider()
            EditorToggle(L("editor.safeBrowsing"), isOn: $draft.safeBrowsing)
                .profileField("editor.safeBrowsing", .privacy)
            EditorNote(L("editor.privacy.footer"))
        }
    }

    // MARK: Camera

    @ViewBuilder
    private var camera: some View {
        if cameraAllowed {
            VStack(alignment: .leading, spacing: 14) {
                EditorField(L("editor.camera.mode")) {
                    EditorChoice(label: L("editor.camera.mode"), selection: $draft.camera.mode,
                                 symbol: { value in
                                     switch value {
                                     case .off: return "camera"
                                     case .block: return "nosign"
                                     case .substitute: return "photo.on.rectangle"
                                     }
                                 },
                                 options: [
                                     (.off, L("editor.camera.mode.off")),
                                     (.block, L("editor.camera.mode.block")),
                                     (.substitute, L("editor.camera.mode.substitute")),
                                 ])
                }
                .profileField("editor.camera.mode", .camera)
                switch draft.camera.mode {
                case .off:
                    EditorNote(L("editor.camera.off.note"))
                case .block:
                    EditorNote(L("editor.camera.block.note"))
                case .substitute:
                    cameraSubstitution
                }
                EditorNote(L("editor.camera.footer"))
            }
        } else {
            cameraPlanLocked
        }
    }

    /// Shown in place of the camera settings when the plan does not open them: the camera is a feature
    /// of the professional and team plans (docs/CAMERA.md). A stored camera stays stored but, below
    /// those plans, is turned off at launch, so nothing here is set.
    private var cameraPlanLocked: some View {
        VStack(alignment: .leading, spacing: 10) {
            EditorGroupTitle(L("editor.camera.plan.title"))
                .profileField("editor.camera.plan.title", .camera)
            EditorNote(L("editor.camera.plan.note"))
            // Where the plan is seen and changed, one click away: the note alone left the person
            // to find it.
            if let onOpenAccount {
                Button(L("editor.camera.plan.open"), action: onOpenAccount)
                    .buttonStyle(.lumenSecondary)
            }
        }
    }

    private var cameraSubstitution: some View {
        VStack(alignment: .leading, spacing: 14) {
            CameraPreviewView(camera: draft.camera)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                EditorNote(L("editor.camera.preview.note"))
                Spacer(minLength: 8)
                Button(L("editor.camera.preview.open")) { onOpenCameraPreview() }
                    .buttonStyle(.lumenSecondary)
                    .fixedSize()
            }
            EditorNote(L("editor.camera.plan.requirement"))
            EditorField(L("editor.camera.delivery")) {
                EditorChoice(label: L("editor.camera.delivery"), selection: $draft.camera.delivery,
                             symbol: { $0 == .systemCamera ? "desktopcomputer" : "safari" },
                             options: [
                                 (.jsShim, L("editor.camera.delivery.shim")),
                                 (.systemCamera, L("editor.camera.delivery.system")),
                             ])
            }
            .profileField("editor.camera.delivery", .camera)
            cameraSourceControls
            cameraDeviceControls
            if draft.camera.delivery == .systemCamera { systemCameraSection }
            cameraCropAndFilters
            cameraPlaybackSection
        }
    }

    /// Crop and the filters — both deliveries draw these (the system camera in its extension).
    @ViewBuilder
    private var cameraCropAndFilters: some View {
        EditorDivider()
        EditorGroupTitle(L("editor.camera.crop"))
        cameraCrop
        EditorDivider()
        EditorGroupTitle(L("editor.camera.filters"))
            .profileField("editor.camera.filters", .camera)
        cameraFilters
    }

    /// Delivery through the system virtual camera: its install state and what to do about it. Until
    /// it is installed and on, a profile set to it gets no camera, and Save refuses it
    /// (`ProfileEditorView.save`), so every state but "on" says what to do.
    @ViewBuilder
    private var systemCameraSection: some View {
        EditorDivider()
        EditorGroupTitle(L("editor.camera.system"))
            .profileField("editor.camera.system", .camera)
        EditorNote(L("editor.camera.system.note"))
        EditorNote(L("editor.camera.system.formats"))
        switch systemCamera.state {
        case .notInBuild:
            EditorNote(L("editor.camera.system.notInBuild"), tone: .warning)
        case .active:
            EditorNote(L("editor.camera.system.active"))
            if !systemCamera.devicePresent {
                EditorNote(L("editor.camera.system.notRunning"), tone: .warning)
            }
            if systemCamera.cameraAccessDenied {
                EditorNote(L("editor.camera.system.accessDenied"), tone: .warning)
                Button(L("editor.camera.system.accessSettings")) { SystemOpen.openSystemSettingsForCamera() }
                    .buttonStyle(.lumenSecondary)
            }
        case .restartNeeded:
            EditorNote(L("editor.camera.system.restart"), tone: .warning)
            systemCameraInstallRow
        case .failed(let reason):
            EditorNote(L("editor.camera.system.notActive"), tone: .warning)
            EditorNote(String(format: L("editor.camera.system.failed"), reason), tone: .warning)
            EditorNote(L("editor.camera.system.steps"))
            systemCameraInstallRow
        default:
            EditorNote(L("editor.camera.system.notActive"), tone: .warning)
            EditorNote(L("editor.camera.system.steps"))
            systemCameraInstallRow
        }
    }

    private var systemCameraInstallRow: some View {
        HStack(spacing: 10) {
            Button(L("editor.camera.system.install")) { systemCamera.install() }
                .buttonStyle(.lumenSecondary)
            Button(L("editor.camera.system.settings")) { systemCamera.openSystemSettings() }
                .buttonStyle(.lumenGhost)
            if systemCamera.state == .installing || systemCamera.state == .awaitingApproval {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var cameraSourceControls: some View {
        EditorField(L("editor.camera.source")) {
            EditorChoice(label: L("editor.camera.source"), selection: $draft.camera.source,
                         symbol: { value in
                             switch value {
                             case .color: return "paintpalette"
                             case .bars: return "chart.bar"
                             case .image: return "photo"
                             case .video: return "film"
                             }
                         },
                         options: [
                             (.color, L("editor.camera.source.color")),
                             (.bars, L("editor.camera.source.bars")),
                             (.image, L("editor.camera.source.image")),
                             (.video, L("editor.camera.source.video")),
                         ])
        }
        .profileField("editor.camera.source", .camera)
        if draft.camera.source == .image {
            cameraMediaRow(name: draft.cameraImageName, hasData: draft.camera.imageData != nil,
                           choose: onChooseCameraImage, clear: { draft.clearCameraImage() })
        }
        if draft.camera.source == .video {
            cameraMediaRow(name: draft.cameraVideoName, hasData: draft.camera.videoData != nil,
                           choose: onChooseCameraVideo, clear: { draft.clearCameraVideo() })
            EditorNote(String(format: L("editor.camera.video.note"), CameraSubstitution.maxMediaBytes / (1024 * 1024)))
        }
        // Media chosen before the editor kept them within what syncs (a video of up to 12 MB): kept,
        // and the camera works here as before, but the profile's settings wait at every sync.
        if draft.camera.mediaBytes > CameraSubstitution.maxMediaBytes {
            EditorNote(String(format: L("editor.camera.media.tooLargeToSync"), CameraSubstitution.maxMediaBytes / (1024 * 1024)),
                       tone: .warning)
        }
        EditorField(L("editor.camera.color")) {
            ColorPicker(L("editor.camera.color"), selection: cameraColor, supportsOpacity: false)
                .labelsHidden()
                .fixedSize()
        }
        .profileField("editor.camera.color", .camera)
        // Size and rate are the JavaScript shim's: the system camera offers a built-in camera's
        // sizes and the page picks (`editor.camera.system.formats`).
        if draft.camera.delivery == .jsShim {
            cameraSizeFields
        }
        EditorField(L("editor.camera.fit")) {
            EditorChoice(label: L("editor.camera.fit"), selection: $draft.camera.fit,
                         symbol: { value in
                             switch value {
                             case .cover: return "crop"
                             case .contain: return "rectangle.inset.filled"
                             case .stretch: return "arrow.left.and.right"
                             }
                         },
                         options: [
                             (.cover, L("editor.camera.fit.cover")),
                             (.contain, L("editor.camera.fit.contain")),
                             (.stretch, L("editor.camera.fit.stretch")),
                         ])
        }
        .profileField("editor.camera.fit", .camera)
    }

    private var cameraSizeFields: some View {
        HStack(alignment: .top, spacing: 12) {
            EditorField(L("editor.camera.width")) {
                TextField(L("editor.camera.width"), text: $draft.cameraWidth, prompt: Text(verbatim: ""))
                    .lumenField("1280", isEmpty: draft.cameraWidth.isEmpty)
            }
            .profileField("editor.camera.width", .camera)
            .frame(width: 110)
            EditorField(L("editor.camera.height")) {
                TextField(L("editor.camera.height"), text: $draft.cameraHeight, prompt: Text(verbatim: ""))
                    .lumenField("720", isEmpty: draft.cameraHeight.isEmpty)
            }
            .profileField("editor.camera.height", .camera)
            .frame(width: 110)
            EditorField(L("editor.camera.frameRate")) {
                TextField(L("editor.camera.frameRate"), text: $draft.cameraFrameRate, prompt: Text(verbatim: ""))
                    .lumenField("30", isEmpty: draft.cameraFrameRate.isEmpty)
            }
            .profileField("editor.camera.frameRate", .camera)
            .frame(width: 110)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var cameraDeviceControls: some View {
        // Facing, the microphone and screen sharing are what the JavaScript shim answers a page;
        // with the system camera the page asks macOS, and they are as in Safari.
        let shim = draft.camera.delivery == .jsShim
        if shim {
            EditorField(L("editor.camera.facing")) {
                EditorChoice(label: L("editor.camera.facing"), selection: $draft.camera.facing,
                             symbol: { value in
                                 switch value {
                                 case .user: return "person"
                                 case .environment: return "mountain.2"
                                 case .unset: return "minus.circle"
                                 }
                             },
                             options: [
                                 (.user, L("editor.camera.facing.user")),
                                 (.environment, L("editor.camera.facing.environment")),
                                 (.unset, L("editor.camera.facing.unset")),
                             ])
            }
            .profileField("editor.camera.facing", .camera)
        }
        EditorToggle(L("editor.camera.mirror"), isOn: $draft.camera.mirror)
            .profileField("editor.camera.mirror", .camera)
        EditorField(L("editor.camera.label")) {
            HStack(spacing: 8) {
                TextField(L("editor.camera.label"), text: $draft.camera.deviceLabel,
                          prompt: Text(verbatim: "FaceTime HD Camera"))
                    .lumenField("FaceTime HD Camera", isEmpty: draft.camera.deviceLabel.isEmpty)
                Button(matchDeviceTitle) { matchDeviceCamera() }
                    .buttonStyle(.lumenSecondary)
                    .fixedSize()
            }
        }
        .profileField("editor.camera.label", .camera)
        EditorNote(L("editor.camera.label.note"))
        if shim {
            EditorField(L("editor.camera.audio")) {
                EditorChoice(label: L("editor.camera.audio"), selection: $draft.camera.audio,
                             symbol: { value in
                                 switch value {
                                 case .real: return "mic"
                                 case .silent: return "speaker.slash"
                                 case .off: return "mic.slash"
                                 }
                             },
                             options: [
                                 (.real, L("editor.camera.audio.real")),
                                 (.silent, L("editor.camera.audio.silent")),
                                 (.off, L("editor.camera.audio.off")),
                             ])
            }
            .profileField("editor.camera.audio", .camera)
            EditorToggle(L("editor.camera.screenShare"), detail: L("editor.camera.screenShare.detail"),
                         isOn: $draft.camera.alsoScreenShare)
                .profileField("editor.camera.screenShare", .camera)
        }
    }

    /// The source look: brightness/contrast/saturation and the rest, as sliders. The list drives a
    /// single ForEach, so the block stays one view however many sliders there are.
    private var cameraFilters: some View {
        let f = $draft.camera.filters
        let rows: [(key: String, value: Binding<Double>, range: ClosedRange<Double>, suffix: String)] = [
            ("editor.camera.filter.brightness", f.brightness, 0...2, "%"),
            ("editor.camera.filter.contrast", f.contrast, 0...2, "%"),
            ("editor.camera.filter.saturation", f.saturation, 0...2, "%"),
            ("editor.camera.filter.blur", f.blur, 0...20, "px"),
            ("editor.camera.filter.hue", f.hueRotate, 0...360, "°"),
            ("editor.camera.filter.sepia", f.sepia, 0...1, "%"),
            ("editor.camera.filter.invert", f.invert, 0...1, "%"),
            ("editor.camera.filter.opacity", f.opacity, 0...1, "%"),
        ]
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(rows.indices, id: \.self) { index in
                cameraSlider(rows[index].key, rows[index].value, range: rows[index].range, suffix: rows[index].suffix)
            }
            EditorToggle(L("editor.camera.filter.grayscale"), isOn: $draft.camera.filters.grayscale)
                .profileField("editor.camera.filter.grayscale", .camera)
            HStack {
                Spacer(minLength: 0)
                Button(L("editor.camera.filter.reset")) { draft.camera.filters = .none }
                    .buttonStyle(.lumenGhost)
                    .disabled(draft.camera.filters.isIdentity)
            }
        }
    }

    @ViewBuilder
    private var cameraCrop: some View {
        EditorToggle(L("editor.camera.crop.enabled"), detail: L("editor.camera.crop.detail"),
                     isOn: $draft.camera.crop.enabled)
            .profileField("editor.camera.crop.enabled", .camera)
        if draft.camera.crop.enabled {
            cameraSlider("editor.camera.crop.x", $draft.camera.crop.x, range: 0...1, suffix: "%")
            cameraSlider("editor.camera.crop.y", $draft.camera.crop.y, range: 0...1, suffix: "%")
            cameraSlider("editor.camera.crop.width", $draft.camera.crop.width, range: 0...1, suffix: "%")
            cameraSlider("editor.camera.crop.height", $draft.camera.crop.height, range: 0...1, suffix: "%")
        }
    }

    @ViewBuilder
    private var cameraPlaybackSection: some View {
        if draft.camera.source == .video {
            EditorDivider()
            EditorGroupTitle(L("editor.camera.playback"))
            cameraPlayback
        }
    }

    private var cameraPlayback: some View {
        VStack(alignment: .leading, spacing: 10) {
            EditorToggle(L("editor.camera.playback.loop"), isOn: $draft.camera.playback.loop)
                .profileField("editor.camera.playback.loop", .camera)
            EditorToggle(L("editor.camera.playback.paused"), detail: L("editor.camera.playback.paused.detail"),
                         isOn: $draft.camera.playback.paused)
                .profileField("editor.camera.playback.paused", .camera)
            cameraSlider("editor.camera.playback.rate", $draft.camera.playback.rate, range: 0.25...4, suffix: "×")
            HStack(alignment: .top, spacing: 12) {
                EditorField(L("editor.camera.playback.start")) {
                    TextField(L("editor.camera.playback.start"), text: $draft.cameraVideoStart, prompt: Text(verbatim: ""))
                        .lumenField("0", isEmpty: draft.cameraVideoStart.isEmpty)
                }
                .profileField("editor.camera.playback.start", .camera)
                .frame(width: 120)
                EditorField(L("editor.camera.playback.end")) {
                    TextField(L("editor.camera.playback.end"), text: $draft.cameraVideoEnd, prompt: Text(verbatim: ""))
                        .lumenField("0", isEmpty: draft.cameraVideoEnd.isEmpty)
                }
                .profileField("editor.camera.playback.end", .camera)
                .frame(width: 120)
                Spacer(minLength: 0)
            }
            EditorNote(L("editor.camera.playback.note"))
        }
    }

    /// One labelled slider with a value readout; the readout is a number, not localised text.
    private func cameraSlider(_ titleKey: String, _ value: Binding<Double>,
                              range: ClosedRange<Double>, suffix: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(L(titleKey)).font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Text(verbatim: Self.sliderReadout(value.wrappedValue, suffix: suffix))
                    .font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range).controlSize(.small)
        }
    }

    /// A slider's number for display (not localised text): a percentage, pixels, degrees, a speed.
    static func sliderReadout(_ value: Double, suffix: String) -> String {
        switch suffix {
        case "%": return "\(Int((value * 100).rounded()))%"
        case "px": return "\(Int(value.rounded())) px"
        case "°": return "\(Int(value.rounded()))°"
        case "×": return String(format: "%.2g×", value)
        default: return String(format: "%g", value)
        }
    }

    /// A chosen image or video, with Choose / Replace and Remove.
    @ViewBuilder
    private func cameraMediaRow(name: String?, hasData: Bool, choose: @escaping () -> Void, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button(hasData ? L("editor.camera.media.replace") : L("editor.camera.media.choose"), action: choose)
                .buttonStyle(.lumenSecondary)
            if hasData {
                Text(verbatim: name ?? L("editor.camera.media.stored"))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button(L("editor.camera.media.remove"), action: clear)
                    .buttonStyle(.lumenGhost)
            } else {
                Text(L("editor.camera.media.none"))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer(minLength: 0)
        }
    }

    /// The "match" button's title: this Mac.
    private var matchDeviceTitle: String { L("editor.camera.matchMac") }

    /// Fills the camera's name and resolution to match this Mac's (`HostCamera`). The name follows
    /// the profile's own language, never this Mac's — so a profile that claims, say, the US does not
    /// get this Mac's Russian camera name (the owner, 11 November).
    private func matchDeviceCamera() {
        if let builtin = HostCamera.builtin() {
            draft.cameraWidth = String(builtin.width)
            draft.cameraHeight = String(builtin.height)
        }
        draft.camera.deviceLabel = Self.macCameraName(forLanguage: draft.language)
    }

    /// A believable built-in-camera name in the profile's own language. "FaceTime HD Camera" is a
    /// real, common Mac camera name shown identically on every Mac whatever its language, so it leaks
    /// none; a Russian profile gets the localised "Камера (…)" macOS shows there. `language` is the
    /// profile's override ("" means this Mac's language — then the neutral name, which never misleads).
    static func macCameraName(forLanguage language: String) -> String {
        language.lowercased().hasPrefix("ru") ? "Камера (MacBook Air)" : "FaceTime HD Camera"
    }

    /// The substituted camera's colour as a SwiftUI `Color`, kept in the draft as "#RRGGBB".
    private var cameraColor: Binding<Color> {
        Binding(get: { Self.color(fromHex: draft.camera.colorHex) },
                set: { draft.camera.colorHex = Self.hex(from: $0) })
    }

    static func color(fromHex hex: String) -> Color {
        guard CameraSubstitution.isColorHex(hex) else { return Color(red: 0.12, green: 0.13, blue: 0.19) }
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    static func hex(from color: Color) -> String {
        let native = NSColor(color).usingColorSpace(.sRGB) ?? .black
        let r = Int((native.redComponent * 255).rounded())
        let g = Int((native.greenComponent * 255).rounded())
        let b = Int((native.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    static let timeZones = TimeZone.knownTimeZoneIdentifiers.sorted()

    /// "From the list": the list's proxies to choose one from, Check for the one chosen, and what
    /// its last check found.
    @ViewBuilder
    private var savedProxyChoice: some View {
        let usable = savedProxies.filter(\.kindKnown)
        if usable.isEmpty {
            EditorNote(L(savedProxies.isEmpty ? "editor.proxy.saved.empty" : "editor.proxy.saved.noneKnown"))
        } else {
            SavedProxyList(entries: usable, selection: Binding(
                get: { draft.savedProxy?.id },
                set: { id in if let entry = usable.first(where: { $0.id == id }) { draft.choose(entry) } }))
            if let chosen = draft.savedProxy.flatMap({ chosen in usable.first { $0.id == chosen.id } }) {
                HStack(spacing: 8) {
                    Text(String(format: L("editor.proxy.saved.chosen"), chosen.displayName))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button(action: onCheckProxy) {
                        Label(L("proxyLine.check"), systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.lumenSecondary)
                    .disabled(checkingProxy)
                    .help(L("editor.proxy.saved.check.help"))
                }
                if checkingProxy {
                    ProxyLineCheckView(proxy: chosen.proxy, result: nil, checking: true)
                } else if let check = chosen.lastCheck {
                    ProxyLineCheckView(proxy: chosen.proxy, result: check)
                }
            } else if draft.savedProxy != nil {
                EditorNote(L("editor.proxy.saved.gone"), tone: .warning)
            }
            let hidden = savedProxies.count - usable.count
            if hidden > 0 {
                EditorNote(String(format: L("editor.proxy.saved.hidden"), hidden))
            }
        }
    }

    // MARK: Data

    private var data: some View {
        VStack(alignment: .leading, spacing: 14) {
            EditorGroupTitle(L("editor.cookies"))
                .profileField("editor.cookies", .data)
            CookiePaste(draft: $draft, onChooseFile: onChooseCookieFile, onDropFile: onDropCookieFile)
            EditorNote(L(isNew ? "editor.cookies.note.new" : "editor.cookies.note.existing"))
            EditorToggle(L("editor.cookies.snapshots"), isOn: $draft.cookieRecovery)
                .disabled(draft.ephemeral)
                .profileField("editor.cookies.snapshots", .data)
            EditorNote(L(draft.ephemeral ? "editor.cookies.snapshots.footer.ephemeral" : "editor.cookies.snapshots.footer"))
            EditorDivider()
            EditorGroupTitle(L("editor.section.history"))
            EditorToggle(L("editor.history.record"), isOn: $draft.historyEnabled)
                .profileField("editor.history.record", .data)
            if draft.historyEnabled {
                EditorField(L("editor.history.keep")) {
                    EditorChoice(label: L("editor.history.keep"), selection: $draft.historyRetentionDays,
                                 symbol: { _ in "clock.arrow.circlepath" },
                                 options: ProfileDraft.retentionChoices.map { ($0.days, L($0.labelKey)) })
                }
                .profileField("editor.history.keep", .data)
            }
            EditorNote(L("editor.history.footer"))
            EditorDivider()
            EditorGroupTitle(L("editor.section.passwords"))
            EditorToggle(L("editor.passwords.autoFill"), isOn: $draft.passwordAutoFill)
                .profileField("editor.passwords.autoFill", .data)
            EditorNote(L("editor.passwords.footer"))
            EditorDivider()
            EditorGroupTitle(L("editor.section.sync"))
            EditorToggle(L("editor.sync.cookies"), isOn: $draft.syncCookies)
                .disabled(draft.ephemeral)
                .profileField("editor.sync.cookies", .data)
            EditorNote(L(draft.ephemeral ? "editor.sync.footer.ephemeral" : "editor.sync.footer"))
        }
    }
}

// MARK: - The glyph and the tags

/// The glyph's colour — the one the profile's id gives, or one of the palette — and up to two
/// letters of its own instead of the name's first.
private struct AvatarChoice: View {
    @Binding var draft: ProfileDraft
    let avatarID: UUID
    /// The choice of a ready glyph is open (`AvatarGlyphPicker`).
    @State private var picking = false

    var body: some View {
        HStack(spacing: 5) {
            swatch(nil)
            ForEach(0..<ProfileAvatarStyle.colorCount, id: \.self) { index in swatch(index) }
            Spacer(minLength: 16)
            // Ready ones by section — crypto and currency signs, emoji, flags — beside
            // the field for one's own letters (the owner, 12 November).
            Button {
                picking = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "face.smiling").font(.system(size: 12))
                    Text(L("editor.avatar.pick")).font(.system(size: 12))
                }
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.rowSelected))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                AvatarGlyphPicker(draft: $draft, avatarID: avatarID, close: { picking = false })
            }
            TextField(L("editor.avatar.letters"), text: letters, prompt: Text(verbatim: ""))
                .lumenField(L("editor.avatar.letters"), isEmpty: draft.avatarLetters.isEmpty)
                .frame(width: 130)
        }
    }

    /// At most two characters, no spaces, as `ProfileAvatarStyle` keeps them.
    private var letters: Binding<String> {
        Binding(get: { draft.avatarLetters },
                set: { draft.avatarLetters = String($0.filter { !$0.isWhitespace }.prefix(ProfileAvatarStyle.maximumLetters)) })
    }

    private func swatch(_ index: Int?) -> some View {
        let colors = index.map { ProfileAvatar.palette[$0] } ?? ProfileAvatar.colors(for: avatarID)
        let selected = draft.avatarColor == index
        let label = index.map { String(format: L("editor.avatar.color"), $0 + 1) } ?? L("editor.avatar.automatic")
        return Button {
            draft.avatarColor = index
        } label: {
            EditorSwatch(tint: Color(hex: colors.text), selected: selected, automatic: index == nil)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Tags as chips, each with a button that removes it, a field that adds what is typed (Return,
/// or a comma), and the other profiles' tags offered under it.
private struct TagEditor: View {
    @Binding var tags: [String]
    var suggestions: [String]
    @Binding var text: String
    /// The tags' colours (the vault's): each chip with its dot.
    @Environment(\.tagColors) private var tagColors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !tags.isEmpty {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        TagChip(text: tag, color: tagColors.color(of: tag)) { tags.removeAll { $0 == tag } }
                    }
                }
            }
            TextField(L("editor.tags"), text: $text, prompt: Text(verbatim: ""))
                .lumenField(L("editor.tags.placeholder"), isEmpty: text.isEmpty)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.editorTags))
                #endif
                .onSubmit(add)
                .onChange(of: text) { _, typed in
                    if typed.contains(",") { add() }
                }
                .disabled(tags.count >= ProfileTags.maximumCount && text.isEmpty)
            if ProfileTags.committing(text, to: tags) == nil {
                Text(L("collection.tagLimit")).font(.lumenSecondary).foregroundStyle(Theme.warning)
            }
            let offered = suggestions.filter { !ProfileTags.contains(tags, $0) }
            if !offered.isEmpty && tags.count < ProfileTags.maximumCount {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L("editor.tags.suggestions"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(offered.prefix(12), id: \.self) { tag in
                            Button { tags = ProfileTags.normalized(tags + [tag]) } label: {
                                TagChip(text: tag, color: tagColors.color(of: tag))
                            }
                            .buttonStyle(.plain)
                            .help(String(format: L("editor.tags.addSuggested"), tag))
                        }
                    }
                }
            }
        }
    }

    /// What is typed, split at commas, added after the tags there are (each once).
    private func add() {
        guard let result = ProfileTags.committing(text, to: tags) else { return }
        tags = result
        text = ""
    }
}

// MARK: - Cookies

/// Cookies for the profile as the editor saves it: an export pasted as text (JSON or
/// cookies.txt), a file dropped here, or one chosen — read as Import Cookies reads a file.
private struct CookiePaste: View {
    @Binding var draft: ProfileDraft
    var onChooseFile: () -> Void
    var onDropFile: (URL) -> Void
    @State private var targeted = false
    @State private var reading: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let name = draft.cookieFileName {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text").foregroundStyle(Theme.textSecondary)
                    Text(name)
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button(L("editor.cookies.clear")) { draft.clearCookies() }
                        .buttonStyle(.lumenGhost)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Theme.field))
            } else {
                TextField(L("editor.cookies"), text: $draft.cookieText, prompt: Text(verbatim: ""), axis: .vertical)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(3...6)
                    .lumenField(L("editor.cookies.placeholder"), isEmpty: draft.cookieText.isEmpty, height: nil)
                    .onChange(of: draft.cookieText) { _, _ in readPastedText() }
            }
            HStack(spacing: 10) {
                Button(action: onChooseFile) {
                    Label(L("cookies.chooseFile"), systemImage: "doc")
                }
                .buttonStyle(.lumenSecondary)
                if let report = draft.cookieReport {
                    Text(String(format: L("cookies.summary"), report.cookies.count, report.entriesFound))
                        .font(.lumenSecondary)
                        .foregroundStyle(report.cookies.isEmpty ? Theme.warning : Theme.textSecondary)
                    if !report.failures.isEmpty {
                        Text(String(format: L("cookies.problemsTitle"), report.failures.count))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.warning)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius + 2, style: .continuous)
            .strokeBorder(targeted ? Theme.accent : .clear, lineWidth: 2))
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { onDropFile(url) }
            }
            return true
        }
    }

    /// What was pasted, read as Import Cookies reads a file: off the main thread, a moment after the
    /// last change. A long paste (the importer takes 32 MiB) read on every keystroke held up the
    /// window (audit 3, #21). Saving reads it at once if its reading is not over
    /// (`ProfileDraft.unreadCookieText`).
    private func readPastedText() {
        reading?.cancel()
        guard let text = draft.cookieTextChanged() else { return }
        reading = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let report = await Task.detached(priority: .userInitiated) { CookieImporter.read(Data(text.utf8)) }.value
            guard !Task.isCancelled else { return }
            draft.takeCookieReport(report, readFrom: text)
        }
    }
}

// MARK: - Proxies of the list

/// The list's proxies to choose one from, the ones that answered first (fastest first), each with
/// what its last check found: its state, where it exits, its type and how slow it is.
private struct SavedProxyList: View {
    let entries: [ProxyListEntry]
    @Binding var selection: UUID?
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if entries.count > 6 {
                LumenSearchField(text: $search, prompt: L("editor.proxy.saved.search"))
            }
            ScrollViewReader { scroller in
                List(selection: $selection) {
                    ForEach(visible) { entry in
                        SavedProxyRow(entry: entry)
                            .tag(entry.id)
                            .id(entry.id)
                            .listRowBackground(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selection == entry.id ? Theme.rowSelected : Color.clear))
                            .background(SystemListHighlightOff().accessibilityHidden(true))
                    }
                }
                .overlay {
                    if visible.isEmpty {
                        Text(L("proxies.noMatches")).font(.lumenBody).foregroundStyle(Theme.textSecondary)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.raisedInset)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                .frame(height: 196)
                .onAppear {
                    if let selection { scroller.scrollTo(selection, anchor: .center) }
                }
            }
        }
    }

    private var visible: [ProxyListEntry] {
        let ordered = ProxyCheckText.pickingOrder(entries)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ordered }
        return ordered.filter { entry in
            [entry.label, entry.address, entry.proxy.username ?? "", entry.lastCheck?.city ?? "",
             entry.lastCheck?.countryCode.map(CountryNames.name(for:)) ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
}

private struct SavedProxyRow: View {
    let entry: ProxyListEntry

    var body: some View {
        HStack(spacing: 10) {
            ProxyStatusIcon(state: entry.state(checking: false))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayName)
                    .font(.lumenLabel)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !entry.detailLine.isEmpty {
                    Text(entry.detailLine)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ProxyExitLabel(check: entry.lastCheck)
                .frame(width: 130, alignment: .leading)
            Text(entry.kindName)
                .font(.lumenBody)
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 56, alignment: .leading)
            Text(ProxyCheckText.latency(entry.lastCheck))
                .font(.lumenBody)
                .foregroundStyle(ProxyCheckText.isSlow(entry.lastCheck) ? Theme.warning : Theme.textSecondary)
                .monospacedDigit()
                .frame(width: 56, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The location card

/// Where the proxy exits, as the last lookup through it found (flag, country, time zone, when),
/// with the switch that makes the profile run in that time zone.
private struct ProxyLocationCard: View {
    @Binding var draft: ProfileDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            card
            if draft.proxyLocationLookupFailed {
                Label(L("editor.location.lookupFailed"), systemImage: "exclamationmark.triangle.fill")
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var card: some View {
        HStack(alignment: .center, spacing: 12) {
            if let location = draft.knownProxyLocation, let code = location.countryCode {
                CountryFlag(code: code, size: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: L("editor.location.exitsIn"), CountryNames.name(for: code)))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                    Text(verbatim: location.timeZoneIdentifier + " · "
                         + String(format: L("editor.location.checked"), location.resolvedAt.shownRelative))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                }
            } else {
                Image(systemName: "network")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("editor.location.unknown"))
                        .font(.lumenLabel)
                        .foregroundStyle(Theme.textPrimary)
                    Text(L("editor.location.unknown.detail"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if draft.localeMode == .connection {
                Text(L("editor.location.followsProxy"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
            } else {
                Text(String(format: L("editor.location.fixedZone"), draft.timeZone))
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raisedInset))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Rows

/// A field's caption stays above its control in every editor.
struct EditorField<Content: View>: View {
    let label: String
    let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A setting with a switch on the right: its title, and what it does below.
/// A switch with its title and, under it, what it does — the editor's, and the proxy sheet's.
struct EditorToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isLumenEditor) private var inEditor

    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.lumenLabel)
                    .foregroundStyle(isEnabled ? Theme.textPrimary : (inEditor ? Theme.textTertiary : Theme.textDisabled))
                if let detail {
                    Text(detail)
                        .font(.lumenSecondary)
                        .foregroundStyle(!isEnabled && inEditor ? Theme.textTertiary : Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.lumenSwitch)
        .controlSize(.small)
    }
}

/// A caption that also stays visible to VoiceOver for read-only values and actions.
private struct EditorRow<Control: View>: View {
    let title: String
    let control: Control

    init(_ title: String, @ViewBuilder control: () -> Control) {
        self.title = title
        self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.rim)
            control
        }
    }
}

/// A sentence of explanation under a setting.
private struct EditorNote: View {
    enum Tone { case plain, warning }
    let text: String
    var tone: Tone = .plain

    init(_ text: String, tone: Tone = .plain) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Group {
            if tone == .warning {
                Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            } else {
                Text(text).foregroundStyle(Theme.textTertiary)
            }
        }
        .font(.lumenSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EditorGroupTitle: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.lumenSection)
            .foregroundStyle(Theme.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct EditorDivider: View {
    var body: some View {
        Rectangle().fill(Theme.divider).frame(height: 1).padding(.vertical, 2)
    }
}
