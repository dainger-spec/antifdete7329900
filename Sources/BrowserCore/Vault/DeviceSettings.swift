import Foundation

/// Settings that belong to this device and vault, not to a profile, and are never synced:
/// where to sync to, the outcome of the last sync, and the local automation API's. Stored as `settings.bin`,
/// AES-GCM with `HKDF(VMK, "device-settings")` — the sync token and folder location are
/// therefore only readable after unlock.
public struct DeviceSettings: Codable, Equatable, Sendable {
    /// Stored as Swift codes an enum: `{"folder": {"bookmark", "path"}}`, `{"server": {"baseURL",
    /// "token"}}`, `{"account": {}}` — a case added does not change how the others read.
    public enum SyncTarget: Codable, Equatable, Sendable {
        /// A folder chosen by the user. `bookmark` is a security-scoped bookmark (needed to
        /// regain access inside the App Sandbox after relaunch); `path` is for display only.
        case folder(bookmark: Data, path: String)
        /// A server implementing docs/SYNC_SERVER_API.md: the person's own, its address and token typed in.
        case server(baseURL: URL, token: String)
        /// The Lumen account's server (`PBAccountServerURL`), reached with this Mac's device token
        /// (`AccountRecord.deviceToken`, the account server's CONTRACT §16.1; `AccountSync`). Only the
        /// choice is kept here: the address is the build's, and the token stays the license's — it goes
        /// with a sign-out, and the sync waits for the next sign-in.
        case account
    }

    public struct SyncStatus: Codable, Equatable, Sendable {
        public var date: Date
        public var pushed: Int
        public var pulled: Int
        public var merged: Int
        public var conflicts: Int
        public var deferred: Int
        public var error: String?
        /// Whose master password the sync location holds (`SyncReport.passwordHeader`); nil when
        /// it is this Mac's, or in a status from before it was kept.
        public var passwordHeader: SyncReport.PasswordHeader?
        /// Of the deferred: refused by the server for the plan's sync space (507), and for their size
        /// (413). Nil when none, and in a status from before they were kept.
        public var overQuota: Int?
        public var tooLarge: Int?
        /// The Lumen server holds sync on this device until then (`403 sync_on_hold`, CONTRACT §16.1):
        /// it is not asked again before.
        public var heldUntil: Date?
        /// Optional so settings written before these counts were kept still open.
        public var unreadable: Int?
        public var settingsToReview: Int?
        /// Nil for older records and failed attempts. Empty means no local profile files were seen.
        public var copies: [String: SyncReport.CopyCounts]?
        fileprivate var previousSuccess: Date?
        // The server's registration ID for this Mac. Stored only with the
        // encrypted local result. Older results have no known registration.
        fileprivate var registrationID: String?

        fileprivate func forRegistration(_ id: String?, now: Date) -> Self? {
            guard let id, registrationID != id else { return self }
            // An older build could already have received a binding pause.
            // Respect it until expiry without attributing its counts or time
            // of last success to the current registration.
            guard registrationID == nil, let heldUntil, heldUntil > now else { return nil }
            return Self(date: date, error: error ?? "", heldUntil: heldUntil)
        }

        public enum Issue: Equatable, Sendable {
            case failed, quota, size, unreadable, deferred, conflicts, review
        }

        /// A run can finish without throwing and still leave work on this Mac.
        /// Counts overlap (quota and size are also deferred), so never add them up.
        public var issue: Issue? {
            if error != nil { return .failed }
            if (overQuota ?? 0) > 0 { return .quota }
            if (tooLarge ?? 0) > 0 { return .size }
            if (unreadable ?? 0) > 0 { return .unreadable }
            if deferred > 0 { return .deferred }
            if conflicts > 0 { return .conflicts }
            if (settingsToReview ?? 0) > 0 || passwordHeader == .differentElsewhere { return .review }
            if copies?.values.contains(where: { $0.confirmed < $0.local }) == true { return .review }
            return nil
        }

        public var lastSuccess: Date? { issue == nil ? date : previousSuccess }

        public init(date: Date = Date(), report: SyncReport) {
            self.date = date
            copies = report.countedAllProfiles ? report.copies : nil
            pushed = report.pushed.count
            pulled = report.pulled.count
            merged = report.merged.count
            conflicts = report.resolvedConflicts.count
            deferred = report.deferred.count
            error = nil
            passwordHeader = report.passwordHeader == .same ? nil : report.passwordHeader
            overQuota = report.deferredOverQuota.isEmpty ? nil : report.deferredOverQuota.count
            tooLarge = report.deferredTooLarge.isEmpty ? nil : report.deferredTooLarge.count
            unreadable = report.unreadable.isEmpty ? nil : report.unreadable.count
            let review = Set(report.settingsVersionsToReview + report.restoredSettings)
            settingsToReview = review.isEmpty ? nil : review.count
        }

        public init(date: Date = Date(), error: String, heldUntil: Date? = nil) {
            self.date = date
            pushed = 0; pulled = 0; merged = 0; conflicts = 0; deferred = 0
            self.error = error
            self.heldUntil = heldUntil
        }
    }

    public var syncTarget: SyncTarget? {
        didSet {
            guard oldValue != syncTarget else { return }
            // A result belongs to its destination. Keep an active server hold across
            // a temporary switch to a folder, without applying it to the folder.
            if oldValue == .account {
                pausedAccountSync = (lastSync?.heldUntil ?? .distantPast) > Date() ? lastSync : nil
            }
            lastSync = nil
            if syncTarget == .account {
                if (pausedAccountSync?.heldUntil ?? .distantPast) > Date() { lastSync = pausedAccountSync }
                pausedAccountSync = nil
            }
        }
    }
    private var pausedAccountSync: SyncStatus?
    public var lastSync: SyncStatus?

    /// macOS resolved this exact bookmark and asked us to refresh it, for example
    /// after a rename. The directory still owns its history. A newly chosen
    /// destination goes through the ordinary syncTarget setter instead.
    public mutating func renewFolderBookmark(for original: SyncTarget, bookmark: Data, path: String) {
        guard case .folder = original, syncTarget == original else { return }
        let history = lastSync
        syncTarget = .folder(bookmark: bookmark, path: path)
        lastSync = history
    }

    /// A signed-out device can still show its historical result. Once connected,
    /// show only a comparison made for this registration. Folder history is independent.
    public func syncStatus(registrationID: String?, now: Date = Date()) -> SyncStatus? {
        syncTarget == .account ? lastSync?.forRegistration(registrationID, now: now) : lastSync
    }

    /// A server pause still applies to this account if the user selected a
    /// folder while waiting. Keep it away from the folder's results.
    public mutating func rememberAccountHold(_ status: SyncStatus, registrationID: String? = nil, now: Date = Date()) {
        let current = (syncTarget == .account ? lastSync : pausedAccountSync)?.forRegistration(registrationID, now: now)
        guard let until = status.heldUntil, until > now, until > (current?.heldUntil ?? .distantPast) else { return }
        if syncTarget == .account {
            recordSync(status, for: .account, registrationID: registrationID)
        } else {
            var result = status
            result.registrationID = registrationID
            pausedAccountSync = result
        }
    }

    /// A running sync may finish after a different destination has been selected.
    public mutating func recordSync(_ status: SyncStatus, for target: SyncTarget, registrationID: String? = nil) {
        guard target == syncTarget else { return }
        var result = status
        result.registrationID = target == .account ? registrationID : nil
        result.previousSuccess = result.issue == nil ? nil : syncStatus(registrationID: registrationID)?.lastSuccess
        lastSync = result
    }
    /// The local automation API (`AutomationHTTP`): nil until it is first set up.
    public var automation: AutomationSettings?
    /// The profiles that had a window when the app last quit, for the next unlock to start again
    /// (the app's Settings → Startup); used once, and kept only while that setting asks for it.
    public var reopenAtUnlock: [UUID]?
    public var startupProjectID: UUID?

    /// Local to this vault on this Mac. Keep the order in which the person
    /// pinned profiles. Renaming, sorting and filtering never rewrite it.
    public private(set) var pinnedProfiles: [UUID] = []
    var filterData: Data?
    var templateData: Data?
    var projectData: Data?
    var tagRenameData: Data?

    public mutating func setPinned(_ pinned: Bool, profiles ids: [UUID]) {
        if pinned {
            var seen = Set(pinnedProfiles)
            for id in ids where seen.insert(id).inserted { pinnedProfiles.append(id) }
        } else {
            let removed = Set(ids)
            pinnedProfiles.removeAll { removed.contains($0) }
        }
    }

    public init(syncTarget: SyncTarget? = nil, lastSync: SyncStatus? = nil, automation: AutomationSettings? = nil,
                reopenAtUnlock: [UUID]? = nil) {
        self.syncTarget = syncTarget
        self.lastSync = lastSync
        self.automation = automation
        self.reopenAtUnlock = reopenAtUnlock
    }

    private enum CodingKeys: String, CodingKey {
        case format, syncTarget, lastSync, pausedAccountSync, automation, reopenAtUnlock, startupProjectID, pinnedProfiles, filterData, templateData, projectData, tagRenameData
    }

    /// The newest format of `settings.bin` this version reads and writes.
    static let supportedFormat = 3

    // 0.1.34 and 0.1.35 accept unknown keys and drop them on their next
    // settings write. Both already refuse to replace a newer document. Use
    // that guard only when the document contains fields they cannot retain.
    var format: Int {
        if !pinnedProfiles.isEmpty || filterData != nil || templateData != nil || projectData != nil
            || startupProjectID != nil || tagRenameData != nil || pausedAccountSync != nil {
            return 3
        }
        if let status = lastSync, status.unreadable != nil || status.settingsToReview != nil
            || status.copies != nil || status.previousSuccess != nil || status.registrationID != nil {
            return 3
        }
        return syncTarget == .account ? 2 : 1
    }

    public init(from decoder: Decoder) throws {
        // A newer one is refused before this, by the file (`EncryptedDocumentFile.supportedFormat`).
        let c = try decoder.container(keyedBy: CodingKeys.self)
        syncTarget = try c.decodeIfPresent(SyncTarget.self, forKey: .syncTarget)
        lastSync = try c.decodeIfPresent(SyncStatus.self, forKey: .lastSync)
        pausedAccountSync = try c.decodeIfPresent(SyncStatus.self, forKey: .pausedAccountSync)
        automation = try c.decodeIfPresent(AutomationSettings.self, forKey: .automation)
        startupProjectID = try c.decodeIfPresent(UUID.self, forKey: .startupProjectID)
        reopenAtUnlock = try c.decodeIfPresent([UUID].self, forKey: .reopenAtUnlock)
        tagRenameData = try c.decodeIfPresent(Data.self, forKey: .tagRenameData)
        projectData = try c.decodeIfPresent(Data.self, forKey: .projectData)
        templateData = try c.decodeIfPresent(Data.self, forKey: .templateData)
        filterData = try c.decodeIfPresent(Data.self, forKey: .filterData)
        // A malformed optional display preference must not hide the other settings.
        let pins = (try? c.decode([String].self, forKey: .pinnedProfiles)) ?? []
        setPinned(true, profiles: pins.compactMap(UUID.init(uuidString:)))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if format > 1 { try c.encode(format, forKey: .format) }
        try c.encodeIfPresent(syncTarget, forKey: .syncTarget)
        try c.encodeIfPresent(lastSync, forKey: .lastSync)
        try c.encodeIfPresent(pausedAccountSync, forKey: .pausedAccountSync)
        try c.encodeIfPresent(automation, forKey: .automation)
        try c.encodeIfPresent(startupProjectID, forKey: .startupProjectID)
        try c.encodeIfPresent(reopenAtUnlock, forKey: .reopenAtUnlock)
        try c.encodeIfPresent(tagRenameData, forKey: .tagRenameData)
        try c.encodeIfPresent(projectData, forKey: .projectData)
        try c.encodeIfPresent(templateData, forKey: .templateData)
        try c.encodeIfPresent(filterData, forKey: .filterData)
        if !pinnedProfiles.isEmpty { try c.encode(pinnedProfiles, forKey: .pinnedProfiles) }
    }
}

extension DeviceSettings {
    static func file(for vault: UnlockedVault) throws -> EncryptedDocumentFile<DeviceSettings> {
        EncryptedDocumentFile(url: vault.root.appendingPathComponent("settings.bin"), key: try vault.settingsKey,
                              aad: "device-settings:v1:\(vault.vaultID.uuidString)", supportedFormat: supportedFormat)
    }

    public static func load(from vault: UnlockedVault) throws -> DeviceSettings {
        try file(for: vault).load() ?? DeviceSettings()
    }

    /// Earlier local previews already wrote extended settings under markers
    /// 1 and 2. Upgrade them once at interactive unlock, while the vault is
    /// held. Ordinary reads (including restore verification) stay read-only.
    /// A failed marker write must never send a readable file down the damaged
    /// settings path. Keep it usable and try again at the next unlock or save.
    public static func loadAtUnlock(from vault: UnlockedVault, protectionFailed: () -> Void) throws -> DeviceSettings {
        let file = try file(for: vault)
        guard let url = file.url, FileManager.default.fileExists(atPath: url.path) else { return DeviceSettings() }
        let observed = try SecureFile.Observation(url)
        let json = try file.open(SecureFile.read(url))
        try DocumentFormat.check(json, supported: supportedFormat, what: url.lastPathComponent)
        let settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: json)
        guard settings.format == 3, DocumentFormat.declared(in: json) != 3 else { return settings }
        do {
            // Keep unrecognised fields, including nested documents that this
            // build cannot edit. Check the decoded result before publication.
            guard var object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
                throw CoreError.corruptData("Device settings")
            }
            object["format"] = 3
            let upgraded = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let sealed = try AEAD.seal(upgraded, key: file.key, aad: file.aad)
            guard try file.decode(sealed) == settings else { throw CoreError.corruptData("Device settings") }
            try observed.write(sealed)
        } catch is SecureFile.Changed {
            protectionFailed()
            return try load(from: vault)
        } catch {
            protectionFailed()
        }
        return settings
    }

    public func save(to vault: UnlockedVault) throws {
        try Self.file(for: vault).save(self)
    }

    /// Moves a `settings.bin` that could not be read aside — `settings.bin.unreadable`, then
    /// `.unreadable-2`, … — so that saving new settings never writes over it: it holds the sync
    /// target, the server's token and the automation token. Returns where it went (nil: no file).
    @discardableResult
    public static func moveUnreadableAside(in vault: UnlockedVault) throws -> URL? {
        let file = vault.root.appendingPathComponent("settings.bin")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        // Another writer may have replaced the damaged file since unlock.
        let document = try Self.file(for: vault)
        try DocumentFormat.guardOverwrite(of: file, supported: supportedFormat, what: file.lastPathComponent,
                                          open: document.open)
        return try SecureFile.moveAside(file, suffix: "unreadable")
    }
}
