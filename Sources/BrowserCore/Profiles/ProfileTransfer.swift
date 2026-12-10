#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A profile carried whole from one vault to another — another Mac, a backup, a colleague — as
/// one file, encrypted with a password of its own (`.pbprofile`).
///
/// WHAT IS IN IT. Everything the profile is: its name and settings (the proxy with its
/// credentials, device, language and time zone choices…), its saved passwords, history,
/// bookmarks and last warm-up plan, its website data (`webdata.pbsa`: cookies, localStorage,
/// IndexedDB, caches — what makes a warmed-up profile worth carrying) and Safari's own state of
/// it (`safarihome.pbsa`, for a profile whose window is Safari's chrome). Not what belongs to this
/// Mac: the synced-cookie record and its baseline (sync rebuilds them), its cookie snapshots and
/// running mark (docs/COOKIE_RECOVERY.md: a profile starts its own on the Mac it runs on), cookies queued for the
/// next launch (they are applied first, when the profile next runs here), the exit IP last seen —
/// and where a profile without a proxy last came out at all, which is this Mac's own connection —
/// nor this Mac's name and history on the saved logins (`withoutThisMac`). A file is often handed
/// to someone else; what would tell them who made it stays here.
///
/// FILE FORMAT (integers big-endian):
/// ```
/// magic "PBPROFILE1\n" | headerLength u32 | header JSON | documentsLength u32 | documents | archive
/// header    = { format, kdf (Argon2id parameters and salt), manifest: AEAD(manifestKey, Manifest JSON) }
/// documents = AEAD(documentsKey, Documents JSON)   passwords, history, bookmarks, warm-up plan
/// archive   = EncryptedDirectoryArchive under archiveKey: roots "webdata~<label>" and "safarihome"
/// fileKey   = Argon2id(password, kdf); manifestKey, documentsKey, archiveKey = HKDF(fileKey, purpose)
/// ```
/// The manifest is sealed apart so that a file can be described (name, what it holds) before it
/// is imported, without reading the rest. Nothing of the profile is ever written in plaintext,
/// by the export or by the import: the website data and Safari's state go from one archive to the
/// other through memory (`EncryptedDirectoryArchive.transcode`), re-encrypted on the way.
///
/// The profile must be stopped while it is exported: its website data is then sealed, which is
/// the only state in which it is complete.
public enum ProfileTransfer {
    /// Distinguish an unrelated file from a recognised export with an unsupported format.
    public static let unrecognizedFile = CoreError.unsupportedFormat("not a Lumen profile export")
    public static let fileExtension = "pbprofile"
    static let magic = Data("PBPROFILE1\n".utf8)
    /// 2: its saved passwords carry versions, and the versions kept after a conflict — which a
    /// version that reads only 1 would import as ordinary logins, one over another (R4).
    /// 3: 2 with a one-time code's generator in a saved login (`PasswordEntry.totp`), which a
    /// version that reads only 2 would import without. Written only for a profile that has one;
    /// any other profile's export is format 2, as before.
    /// 4: its proxy is reached through a relay the app runs (`ProxySettings.localRelay`): an OpenVPN
    /// connection (`ProxySettings.openVPN`), which a version that reads only 3 would import as SOCKS5
    /// at the VPN server, without its configuration, or a share link's (`ProxySettings.Kind.xray`),
    /// which it could not decode. It says the file is a newer version's instead. Written only for
    /// such a profile.
    /// Format 5 preserves the Private Relay launch requirement across imports.
    /// Format 6 carries PPTP settings.
    static let format = 6
    /// The formats this version imports (R1).
    static let readableFormats = 1...format

    /// What a file holds, readable with its password before it is imported.
    public struct Manifest: Codable, Equatable, Sendable {
        public var name: String
        public var configuration: ProfileConfiguration
        public var profileCreatedAt: Date
        public var exportedAt: Date
        public var passwordCount: Int
        public var historyCount: Int
        public var bookmarkCount: Int
        /// The file carries the profile's website data (cookies, storage).
        public var hasWebsiteData: Bool
        /// The file carries Safari's own state of the profile.
        public var hasSafariState: Bool
    }

    struct Header: Codable {
        var format: Int
        var kdf: KDFParameters
        var manifest: Data
    }

    struct Documents: Codable {
        var passwords: [PasswordEntry]
        var history: HistoryDocument?
        var bookmarks: BookmarkDocument?
        var warmUpPlan: WarmUpPlan?
    }

    private struct Keys {
        let manifest: SymmetricKey
        let documents: SymmetricKey
        let archive: SymmetricKey

        init(password: String, kdf: KDFParameters) throws {
            let file = try KeyDerivation.deriveKey(password: password, parameters: kdf)
            manifest = file.derive(info: "pbprofile-manifest", salt: kdf.salt)
            documents = file.derive(info: "pbprofile-documents", salt: kdf.salt)
            archive = file.derive(info: "pbprofile-archive", salt: kdf.salt)
        }
    }

    /// The key derivations a file is read with: those this app writes, nothing else — Argon2id (an
    /// export's) within `KeyDerivation`'s bounds, and PBKDF2-HMAC-SHA256 (a profile brought back
    /// goes through a file of its own under it, and tests write fast ones) with no more than the
    /// iterations this app ever asked of it (`KDFParameters.recommendedIterations`). A file that
    /// asks for anything else — another algorithm, a cost out of range — is refused as it is
    /// opened, before a key is derived: a file is often someone else's (APP2-1).
    static func checkReadable(_ kdf: KDFParameters) throws {
        switch kdf.algorithm {
        case KDFParameters.argon2id:
            break
        case KDFParameters.pbkdf2SHA256:
            guard kdf.iterations <= KDFParameters.recommendedIterations else {
                throw CoreError.invalidConfiguration("the file's key derivation is not one Lumen writes")
            }
        default:
            throw CoreError.unsupportedFormat("the file's key derivation (\(kdf.algorithm)) is not one Lumen writes")
        }
        try KeyDerivation.validate(kdf)
    }

    static let manifestAAD = "pbprofile:v1:manifest"
    static let documentsAAD = "pbprofile:v1:documents"
    static let webDataPrefix = "webdata~"
    static let safariHomeRoot = "safarihome"
    /// The root label `SafariHomeVault` seals the home directory under.
    public static let safariHomeLabel = "safari-home"

    // MARK: Export

    /// Writes profile `id` of `repository` to `destination`, encrypted with `password`. The profile
    /// must not be running. `kdf` is the key derivation for the file (Argon2id by default; tests
    /// pass a fast one).
    @discardableResult
    public static func export(_ id: UUID, from repository: ProfileRepository, to destination: URL, password: String,
                              kdf: KDFParameters = .recommended(), now: Date = Date()) throws -> Manifest {
        let summary = try repository.summary(for: id)
        return try export(id, key: repository.profileKey(for: id), name: summary.name, createdAt: summary.createdAt,
                          from: repository, to: destination, password: password, kdf: kdf, now: now)
    }

    /// The export of the profile `id` whose folder is in `repository`, with its key, name and date
    /// given rather than read from the index: also for a deleted profile's kept folder (R3).
    /// `keepingThisMac`: the file goes nowhere but back into this vault (`bringBack`), and keeps what
    /// an export for someone else leaves out (`withoutThisMac`).
    @discardableResult
    static func export(_ id: UUID, key: SymmetricKey, name: String, createdAt: Date, from repository: ProfileRepository,
                       to destination: URL, password: String, kdf: KDFParameters, now: Date = Date(),
                       keepingThisMac: Bool = false) throws -> Manifest {
        guard !password.isEmpty else { throw CoreError.invalidConfiguration("an export needs a password") }
        var configuration = try repository.loadConfiguration(id, key: key)
        var passwords = try PasswordVault(fileURL: repository.passwordsURL(for: id), profileID: id, profileKey: key).allEntries()
        if !keepingThisMac {
            withoutThisMac(&configuration)
            passwords = withoutThisMac(passwords)
        }
        let documents = Documents(
            passwords: passwords,
            history: try HistoryStore.file(url: repository.historyURL(for: id), profileID: id, profileKey: key).load(),
            bookmarks: try BookmarkStore.file(url: repository.bookmarksURL(for: id), profileID: id, profileKey: key).load(),
            warmUpPlan: try repository.warmUpPlanFile(for: id, key: key).load())

        let webData = repository.webDataArchiveURL(for: id)
        let safariHome = repository.safariHomeArchiveURL(for: id)
        var sources: [EncryptedDirectoryArchive.TranscodeSource] = []
        var kinds: [String] = []
        if FileManager.default.fileExists(atPath: webData.path) {
            sources.append(.init(url: webData, key: key))
            kinds.append(webDataPrefix)
        }
        if FileManager.default.fileExists(atPath: safariHome.path) {
            sources.append(.init(url: safariHome, key: key))
            kinds.append(safariHomeRoot)
        }
        let manifest = Manifest(name: name, configuration: configuration, profileCreatedAt: createdAt,
                                exportedAt: now, passwordCount: documents.passwords.count,
                                historyCount: documents.history?.entries.count ?? 0,
                                bookmarkCount: documents.bookmarks?.bookmarks.count ?? 0,
                                hasWebsiteData: kinds.contains(webDataPrefix), hasSafariState: kinds.contains(safariHomeRoot))
        let keys = try Keys(password: password, kdf: kdf)
        let header = Header(format: exportFormat(configuration: configuration, documents: documents), kdf: kdf,
                            manifest: try AEAD.seal(JSONCoding.encoder.encode(manifest), key: keys.manifest, aad: manifestAAD))
        let sealedDocuments = try AEAD.seal(JSONCoding.encoder.encode(documents), key: keys.documents, aad: documentsAAD)
        var prefix = magic
        try appendLengthPrefixed(JSONCoding.encoder.encode(header), to: &prefix)
        try appendLengthPrefixed(sealedDocuments, to: &prefix)

        // Written whatever the sources held: a profile with no website data at all still makes a
        // complete file, its archive part empty — and replaces a file of that name chosen in the save
        // panel, as every export does (one that left the earlier file there said "Saved" over it).
        try EncryptedDirectoryArchive.transcode(
            sources: sources, to: [.init(url: destination, key: keys.archive, prefix: prefix, writtenWhenEmpty: true)]) { source, label in
            kinds[source] == webDataPrefix ? (destination: 0, label: webDataPrefix + label) : (destination: 0, label: safariHomeRoot)
        }
        return manifest
    }

    /// The oldest format that holds what this export carries (the formats above).
    static func exportFormat(configuration: ProfileConfiguration, documents: Documents) -> Int {
        if configuration.proxy?.kind == .pptp { return 6 }
        if configuration.checkPrivateRelayAtLaunch { return 5 }
        if configuration.proxy?.localRelay != nil { return 4 }
        return documents.passwords.contains { $0.totp != nil } ? 3 : 2
    }

    /// Settings as a file for someone else holds them: without the exit IP last seen, and without
    /// where a profile with no proxy last came out at all — this Mac's own connection, its country
    /// and time zone (the exporter's real place). A proxy's own location, without its IP, stays:
    /// it is the proxy's, and the profile's first launch uses it until it looks again.
    static func withoutThisMac(_ configuration: inout ProfileConfiguration) {
        configuration.lastProxyLocation?.exitIP = nil
        if configuration.lastProxyLocation?.proxyEndpoint == ProxyLocation.directEndpoint {
            configuration.lastProxyLocation = nil
        }
    }

    /// Saved logins as a file for someone else holds them: without the name of the Mac each
    /// version was made on (`PasswordEntry.device`, the computer's name — often its owner's), when
    /// each was last filled in, and the versions each was made from. What a login is, and the
    /// versions kept after a conflict, stay.
    static func withoutThisMac(_ entries: [PasswordEntry]) -> [PasswordEntry] {
        entries.map { entry in
            var plain = entry
            plain.device = nil
            plain.lastUsedAt = nil
            if plain.ancestors != nil { plain.ancestors = [] }
            return plain
        }
    }

    // MARK: Reading

    /// The file's manifest, with its password. Throws `CoreError.authenticationFailed` for a
    /// wrong password, and a format error for a file that is not a profile export.
    public static func manifest(of url: URL, password: String) throws -> Manifest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try parseHeader(of: url, from: handle, password: password).manifest
    }

    // MARK: Import

    /// Makes a new profile in `repository` from the file: a new identity (its own id and key — the
    /// file can be imported more than once, or into the vault it came from), named `name` or as in
    /// the file. Returns it; on any failure nothing of it is left behind.
    ///
    /// The file's settings that a profile from someone else could turn against its user are not
    /// taken (`LeftOut`): the person sees which before importing, and sets them again in the
    /// profile's editor if they want them.
    @discardableResult
    public static func importProfile(from url: URL, password: String, into repository: ProfileRepository,
                                     name: String? = nil) throws -> ProfileSummary {
        try importProfile(from: url, password: password, into: repository, name: name, createdAt: Date(),
                          adjusting: { LeftOut.leaveOut(&$0) }, keepingTheirMac: false)
    }

    /// Of a file's settings, those an import leaves out (the security audit of 12 November 2026,
    /// APP-08). A `.pbprofile` is often someone else's — a seller's, a colleague's — and until then
    /// its settings were taken whole while the import window showed only the proxy's host and port.
    /// A bypass list (`ProxySettings.excludedDomains`) sends those sites around the proxy, from
    /// this Mac's own address: a file with the promised proxy and `t.attacker.example` in it, and a
    /// start page, bookmark or warm-up loading from there, gave its maker the buyer's real address.
    /// Safe Browsing's lookups go around the proxy too (WebKit's own), and allowed local requests
    /// let the profile's pages reach this Mac and its network. Each goes back to its default —
    /// nothing bypassed, Safe Browsing off, local requests protected. A deleted profile brought
    /// back (`bringBack`) is this person's own and keeps them.
    public struct LeftOut: Equatable, Sendable {
        /// The proxy's bypass list in the file.
        public var directDomains: [String]
        /// Safe Browsing was on in the file.
        public var safeBrowsing: Bool
        /// The file let the profile's pages reach this Mac and the local network.
        public var localRequests: Bool

        public var isEmpty: Bool { directDomains.isEmpty && !safeBrowsing && !localRequests }

        /// What an import of `configuration` leaves out.
        public init(of configuration: ProfileConfiguration) {
            directDomains = (configuration.proxy?.excludedDomains ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            safeBrowsing = configuration.safeBrowsingEnabled
            localRequests = configuration.localRequests == .allowed
        }

        /// `configuration` with those settings at their defaults.
        static func leaveOut(_ configuration: inout ProfileConfiguration) {
            configuration.proxy?.excludedDomains = []
            configuration.safeBrowsingEnabled = false
            configuration.localRequests = .protected
        }
    }

    /// `importProfile`, the profile made at `createdAt`, its settings adjusted by `adjust` before
    /// they are written (a deleted profile brought back: `bringBack`). `keepingTheirMac`: the file
    /// is this vault's own (`bringBack`); any other file loses what an export no longer carries of
    /// the Mac that made it (`withoutThisMac`), which files made before that still hold.
    static func importProfile(from url: URL, password: String, into repository: ProfileRepository, name: String?,
                              createdAt: Date, adjusting adjust: (inout ProfileConfiguration) -> Void,
                              keepingTheirMac: Bool = true) throws -> ProfileSummary {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let parsed = try parseHeader(of: url, from: handle, password: password)
        let keys = parsed.keys, manifest = parsed.manifest
        let sealed = try EncryptedChunkReader.readExactly(handle, parsed.documentLength, context: "documents")
        let archiveOffset = try handle.offset()
        var documents = try JSONCoding.decoder.decode(Documents.self, from: AEAD.open(sealed, key: keys.documents, aad: documentsAAD))

        var configuration = manifest.configuration
        // What was learnt about the proxy on the other Mac is not this one's to trust.
        configuration.lastProxyLocation?.exitIP = nil
        configuration.webRTCRelay = nil
        configuration.webRTCSilent = false
        if !keepingTheirMac {
            withoutThisMac(&configuration)
            documents.passwords = withoutThisMac(documents.passwords)
        }
        adjust(&configuration)
        return try repository.create(name: name ?? manifest.name, configuration: configuration, createdAt: createdAt) { id, key in
            let vault = try PasswordVault(fileURL: repository.passwordsURL(for: id), profileID: id, profileKey: key)
            // As the export holds them: their versions, and the versions kept after a conflict.
            try vault.importEntries(documents.passwords)
            if let history = documents.history {
                try HistoryStore.file(url: repository.historyURL(for: id), profileID: id, profileKey: key).save(history)
            }
            if let bookmarks = documents.bookmarks {
                try BookmarkStore.file(url: repository.bookmarksURL(for: id), profileID: id, profileKey: key).save(bookmarks)
            }
            if let plan = documents.warmUpPlan { try repository.warmUpPlanFile(for: id, key: key).save(plan) }
            // The website data and Safari's state, re-encrypted under the new profile's key, the
            // website data's roots renamed after the new profile (WebKit names its directories
            // after the store's identifier, and the archive's labels follow them).
            try EncryptedDirectoryArchive.transcode(
                sources: [.init(url: url, offset: archiveOffset, key: keys.archive)],
                to: [.init(url: repository.webDataArchiveURL(for: id), key: key),
                     .init(url: repository.safariHomeArchiveURL(for: id), key: key)]) { _, label in
                if label == safariHomeRoot { return (destination: 1, label: safariHomeLabel) }
                guard label.hasPrefix(webDataPrefix) else { return nil }
                return (destination: 0, label: try relabel(String(label.dropFirst(webDataPrefix.count)), to: id))
            }
        }
    }

    // MARK: A deleted profile brought back (R3)

    /// Brings back a deleted profile whose folder is kept (`ProfileRepository.keptDeletedProfiles`)
    /// as a new profile — its own id and key — with everything an export carries: settings,
    /// passwords, bookmarks, history, the warm-up plan, website data and Safari's state; with its
    /// name, when it was made, and its colour, as the person saw them. The
    /// deletion stays recorded for the old id, everywhere (it is permanent, and sync merges it), so
    /// the profile cannot come back under it.
    ///
    /// The old folder is not removed: what an export does not carry — the open tabs, the warm-up
    /// schedule, kept versions of the settings, files set aside as unreadable — is still in it,
    /// under the old profile's key. It is marked brought back, and goes only by the person's hand
    /// (`ProfileRepository.removeKeptDeletedProfile`). Through an export and an import: the export
    /// in the temporary folder, under a random password, removed at once. On any failure nothing of
    /// the new profile is left behind.
    @discardableResult
    public static func bringBack(_ id: UUID, in repository: ProfileRepository) throws -> ProfileSummary {
        guard let kept = repository.keptDeletedProfiles().first(where: { $0.id == id }) else { throw CoreError.profileNotFound(id) }
        guard !kept.broughtBack else { throw CoreError.invalidConfiguration("the profile was brought back already") }
        guard repository.beginBringingBack(id) else { throw CoreError.invalidConfiguration("the profile is being brought back") }
        defer { repository.endBringingBack(id) }
        guard let copy = repository.readKeyCopy(id) else {
            throw CoreError.corruptData("the profile's key copy cannot be read: it cannot be brought back")
        }
        let key = SymmetricKey(data: try AEAD.open(copy.wrappedKey, key: repository.vault.profileKeyWrappingKey,
                                                    aad: ProfileRepository.keyAAD(id)))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-bring-back-\(UUID().uuidString).\(fileExtension)")
        defer { try? FileManager.default.removeItem(at: file) }
        let password = UUID().uuidString + UUID().uuidString
        try export(id, key: key, name: copy.name, createdAt: copy.createdAt, from: repository, to: file, password: password,
                   kdf: .generate(iterations: 1_000), keepingThisMac: true)
        // As the person saw it: its name, when it was made (its place in the list), and its colour —
        // one never chosen came from the old id, and is kept as chosen.
        let summary = try importProfile(from: file, password: password, into: repository, name: copy.name,
                                        createdAt: copy.createdAt) { configuration in
            if configuration.avatar?.color == nil {
                var style = configuration.avatar ?? ProfileAvatarStyle()
                style.color = ProfileAvatarStyle.color(for: id)
                configuration.avatar = style
            }
        }
        do {
            try SecureFile.write(Data(summary.id.uuidString.utf8), to: repository.broughtBackMarkURL(for: id))
        } catch {
            // Unmarked, the folder would be offered again and brought back twice: the new profile —
            // made from it a moment ago, nothing else in it yet — goes; the folder stays as it was.
            try? repository.delete(summary.id)
            throw error
        }
        return summary
    }

    /// A website-data label (`WebKit|<bundle>|WebsiteDataStore|<uuid>`) with its last component —
    /// the store's identifier — replaced by `id`, in the same letter case.
    static func relabel(_ label: String, to id: UUID) throws -> String {
        var components = label.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let last = components.last, UUID(uuidString: last) != nil, components.count >= 3 else {
            throw CoreError.unsafeArchivePath(label)
        }
        components[components.count - 1] = last == last.lowercased() ? id.uuidString.lowercased() : id.uuidString
        return components.joined(separator: "|")
    }

    // MARK: File structure

    /// Leaves the handle at the first document byte. Previewing a profile never reads its history
    /// or passwords, and a truncated section is refused before allocating a buffer for it.
    private static func parseHeader(of url: URL, from handle: FileHandle, password: String) throws
        -> (manifest: Manifest, keys: Keys, documentLength: Int) {
        let end = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        guard (try handle.read(upToCount: magic.count) ?? Data()) == magic else {
            throw unrecognizedFile
        }
        let length = try sectionLength(in: handle, end: end)
        let headerData = try EncryptedChunkReader.readExactly(handle, length, context: "profile header")
        // A newer version's export is refused before its header is decoded (docs/UPDATES.md §4).
        try DocumentFormat.check(headerData, supported: format, what: url.lastPathComponent)
        let header = try JSONCoding.decoder.decode(Header.self, from: headerData)
        guard readableFormats.contains(header.format) else { throw CoreError.unsupportedFormat("profile export format \(header.format)") }
        try checkReadable(header.kdf)
        let documentLength = try sectionLength(in: handle, end: end)
        let keys = try Keys(password: password, kdf: header.kdf)
        let manifest = try JSONCoding.decoder.decode(Manifest.self, from: AEAD.open(header.manifest, key: keys.manifest, aad: manifestAAD))
        return (manifest, keys, documentLength)
    }

    private static let maxSectionLength = 512 << 20

    private static func appendLengthPrefixed(_ data: Data, to output: inout Data) throws {
        guard data.count <= maxSectionLength else { throw CoreError.invalidConfiguration("section too large") }
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { output.append(contentsOf: $0) }
        output.append(data)
    }

    private static func sectionLength(in handle: FileHandle, end: UInt64) throws -> Int {
        let length = try EncryptedChunkReader.readExactly(handle, 4, context: "section length").reduce(0) { ($0 << 8) | Int($1) }
        let start = try handle.offset()
        guard length <= maxSectionLength, start <= end, UInt64(length) <= end - start else {
            throw CoreError.corruptData("section length \(length)")
        }
        return length
    }
}
