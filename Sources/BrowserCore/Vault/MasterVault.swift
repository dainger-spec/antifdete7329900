#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Plaintext vault header (`vault.json`). Contains nothing secret: the KDF salt and
/// parameters, and the vault master key wrapped (AES-GCM) under the password-derived key.
///
/// Anyone holding this file can run an offline password-guessing attack, bounded
/// only by the KDF cost. That is inherent to any password-only scheme; choose a
/// strong master password.
public struct VaultHeader: Codable, Equatable, Sendable {
    /// The vault's format, and with it the generation of everything in the vault: a later version
    /// raises it before it writes anything an older one could not read, and every older version
    /// then refuses the whole vault — those from before this rule too, which open only format 1
    /// (docs/UPDATES.md §4, R3). 2: saved passwords keep deletions and versions (`passwords.bin`
    /// format 2), and sync records are `pbsync-2`.
    public static let currentFormat = 2
    /// The generations this version opens (R1): every one a released version wrote.
    public static let readableFormats = 1...currentFormat

    public var format: Int
    public var vaultID: UUID
    public var kdf: KDFParameters
    /// AEAD(KEK, VMK), AAD = `"vault-master-key:v1:<vaultID>"`.
    public var wrappedMasterKey: Data
    public var createdAt: Date
    /// How many times the master password was changed (`UnlockedVault.changePassword`); absent in a
    /// header from before changes were counted (0). The sync location keeps the header with the
    /// highest: a device puts its own there only when it is higher (SyncEngine), so a device still
    /// on an older password never puts that one back, and a new device sets up with the latest.
    public var passwordRevision: Int?

    static func aad(for vaultID: UUID) -> String { "vault-master-key:v1:\(vaultID.uuidString)" }

    /// A header's JSON (`vault.json`, or its copy on the sync server), refused before it is decoded
    /// when a newer version wrote it: nothing in the vault is opened then.
    public static func decodeChecked(_ json: Data) throws -> VaultHeader {
        try DocumentFormat.check(json, supported: currentFormat, what: "vault.json")
        let header = try JSONCoding.decoder.decode(VaultHeader.self, from: json)
        guard readableFormats.contains(header.format) else { throw CoreError.unsupportedFormat("vault format \(header.format)") }
        if let revision = header.passwordRevision, !(0..<Int.max).contains(revision) {
            throw CoreError.corruptData("invalid password revision")
        }
        return header
    }
}

/// Key hierarchy
/// ```
/// master password ──Argon2id──▶ KEK ──unwraps──▶ VMK (random 256-bit, vault master key)
///                  (PBKDF2 in vaults from before Argon2id, until their next unlock)
///                                               ├─HKDF "profile-index"   ▶ index key
///                                               ├─HKDF "profile-key-wrap"▶ wraps per-profile keys
///                                               ├─HKDF "sync-envelope"   ▶ sync encryption key
///                                               ├─HKDF "sync-object-id"  ▶ sync object-name MAC key
///                                               ├─HKDF "device-settings" ▶ settings.bin (not synced)
///                                               └─HKDF "account-key"     ▶ account-key.bin (not synced)
/// per-profile key (random 256-bit, stored wrapped in the index)
///                                               ├─ encrypts profile configuration
///                                               ├─HKDF "passwords"       ▶ password vault key
///                                               └─HKDF "webdata-archive" ▶ per-archive WebKit data keys
/// ```
/// Changing the master password only re-wraps the VMK; no data is re-encrypted. So a copy of
/// `vault.json` from before the change still opens the vault with the old password — the data
/// written after the change included (docs/ARCHITECTURE.md, Changing the master password).
public enum MasterVault {
    public static func headerURL(in root: URL) -> URL { root.appendingPathComponent("vault.json") }

    public static func exists(in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: headerURL(in: root).path)
    }

    /// `iterations`: PBKDF2 with that many iterations instead of Argon2id, for fast vaults in tests
    /// and the self-test. The app passes none: Argon2id (`KDFParameters.recommended()`).
    public static func create(in root: URL, password: String, iterations: Int? = nil) throws -> UnlockedVault {
        guard !exists(in: root) else { throw CoreError.vaultAlreadyExists }
        guard !password.isEmpty else { throw CoreError.invalidConfiguration("empty master password") }
        let vaultID = UUID()
        let kdf = iterations.map { KDFParameters.generate(iterations: $0) } ?? .recommended()
        let kek = try KeyDerivation.deriveKey(password: password, parameters: kdf)
        let vmk = SymmetricKey(size: .bits256)
        var raw = vmk.rawBytes
        defer { wipe(&raw) }
        let wrapped = try AEAD.seal(raw, key: kek, aad: VaultHeader.aad(for: vaultID))
        let header = VaultHeader(format: VaultHeader.currentFormat, vaultID: vaultID, kdf: kdf,
                                 wrappedMasterKey: wrapped, createdAt: Date())
        // The check above is only a fast path: two creates (a double click, two app instances)
        // can both pass it. The exclusive write is the real guard — exactly one header lands,
        // and the loser gets an error instead of keeping a vault that no longer matches the disk.
        try createHeader(header, in: root)
        return UnlockedVault(root: root, header: header, masterKey: vmk)
    }

    public static func readHeader(in root: URL) throws -> VaultHeader {
        guard exists(in: root) else { throw CoreError.vaultNotFound }
        return try VaultHeader.decodeChecked(SecureFile.read(headerURL(in: root)))
    }

    public static func unlock(in root: URL, password: String) throws -> UnlockedVault {
        let header = try readHeader(in: root)
        return try unlock(header: header, root: root, password: password)
    }

    /// Also used by sync bootstrap: a second device fetches the header blob and unlocks with it.
    public static func unlock(header: VaultHeader, root: URL, password: String) throws -> UnlockedVault {
        let kek = try KeyDerivation.deriveKey(password: password, parameters: header.kdf)
        var raw: Data
        do {
            raw = try AEAD.open(header.wrappedMasterKey, key: kek, aad: VaultHeader.aad(for: header.vaultID))
        } catch CoreError.authenticationFailed {
            throw CoreError.wrongPassword
        }
        defer { wipe(&raw) }
        guard raw.count == 32 else { throw CoreError.corruptData("master key length") }
        return UnlockedVault(root: root, header: header, masterKey: SymmetricKey(data: raw))
    }

    /// Opens the vault with its master key itself — the one Touch ID released from what this Mac
    /// keeps for it (`BiometricUnlock.unlock`, which checks the key against the vault before this).
    /// Never a key that was typed, sent or kept in the clear.
    static func unlock(header: VaultHeader, root: URL, masterKey: Data) throws -> UnlockedVault {
        guard masterKey.count == 32 else { throw CoreError.corruptData("master key length") }
        return UnlockedVault(root: root, header: header, masterKey: SymmetricKey(data: masterKey))
    }

    /// Opens the vault for one profile, without a password: the vault a profile's own process
    /// works in (`ProfileGrant`, which the app hands to that process over a pipe). It reads and
    /// writes that profile's files and refuses everything else the vault holds.
    public static func open(in root: URL, grant: ProfileGrant) throws -> UnlockedVault {
        UnlockedVault(root: root, header: try readHeader(in: root), grant: grant)
    }

    /// Moves the whole vault folder aside — nothing is deleted — so that a new vault can be created
    /// in `root`: the way out when the master password is unknown. The backup is a sibling folder
    /// named `<root>-backup-<yyyy-MM-dd-HHmmss>` (with a counter if that exists); renaming it back
    /// to `root` restores the old vault. Returns the backup folder.
    public static func moveAside(_ root: URL, date: Date = Date()) throws -> URL {
        guard exists(in: root) else { throw CoreError.vaultNotFound }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let parent = root.standardizedFileURL.deletingLastPathComponent()
        let base = "\(root.standardizedFileURL.lastPathComponent)-backup-\(formatter.string(from: date))"
        var backup = parent.appendingPathComponent(base, isDirectory: true)
        var counter = 2
        while FileManager.default.fileExists(atPath: backup.path) {
            backup = parent.appendingPathComponent("\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        try FileManager.default.moveItem(at: root, to: backup)
        return backup
    }

    /// Writes a new vault's header; fails with `vaultAlreadyExists` if one is already there.
    static func createHeader(_ header: VaultHeader, in root: URL) throws {
        try SecureFile.ensureDirectory(root)
        guard try SecureFile.createNew(JSONCoding.encoder.encode(header), at: headerURL(in: root)) else {
            throw CoreError.vaultAlreadyExists
        }
    }

    /// Replaces the header of an existing vault (master-password change) — never one that a newer
    /// version wrote since this one read it (docs/UPDATES.md §4).
    static func writeHeader(_ header: VaultHeader, in root: URL) throws {
        try SecureFile.ensureDirectory(root)
        _ = try VaultHeader.decodeChecked(SecureFile.read(headerURL(in: root)))
        try SecureFile.write(JSONCoding.encoder.encode(header), to: headerURL(in: root))
    }
}

/// An unlocked vault: holds the vault master key in memory until released — or, in a profile's
/// own process, only that profile's key (`grant`).
public final class UnlockedVault: @unchecked Sendable {
    public let root: URL
    public private(set) var header: VaultHeader
    /// Nil in a vault opened for one profile.
    private let masterKey: SymmetricKey?
    /// The one profile this vault was opened for (`MasterVault.open(in:grant:)`); nil when it was
    /// opened with the master password and holds the whole vault.
    public let grant: ProfileGrant?

    init(root: URL, header: VaultHeader, masterKey: SymmetricKey) {
        self.root = root
        self.header = header
        self.masterKey = masterKey
        self.grant = nil
    }

    init(root: URL, header: VaultHeader, grant: ProfileGrant) {
        self.root = root
        self.header = header
        self.masterKey = nil
        self.grant = grant
    }

    public var vaultID: UUID { header.vaultID }

    var indexKey: SymmetricKey { get throws { try vaultKey("profile-index") } }
    var profileKeyWrappingKey: SymmetricKey { get throws { try vaultKey("profile-key-wrap") } }
    var syncEnvelopeKey: SymmetricKey { get throws { try vaultKey("sync-envelope") } }
    var syncObjectIDKey: SymmetricKey { get throws { try vaultKey("sync-object-id") } }
    /// The key of the synced profiles' tokens a renewal carries (`SyncProfileToken`; the account
    /// server's CONTRACT §6.2): the vault's, so the same on every device of the vault.
    var syncProfileCountKey: SymmetricKey { get throws { try vaultKey("sync-profile-count") } }
    var settingsKey: SymmetricKey { get throws { try vaultKey("device-settings") } }
    /// The proxy list (`proxies.bin`, `ProxyList`): this Mac's, never synced, like the settings.
    var proxyListKey: SymmetricKey { get throws { try vaultKey("proxy-list") } }
    /// The tags' colours (`labels.bin`, `TagColors`): the vault's, synced as an object of their own.
    var labelsKey: SymmetricKey { get throws { try vaultKey("profile-labels") } }
    /// The scenarios (`scenarios.bin`, `ScenarioLibrary`): this Mac's, not synced in this version.
    var scenariosKey: SymmetricKey { get throws { try vaultKey("scenarios") } }
    /// The person's warm-up templates (`warmup-templates.bin`, `WarmUpTemplates`): this Mac's, not
    /// synced, not exported with a profile.
    var warmUpTemplatesKey: SymmetricKey { get throws { try vaultKey("warm-up-templates") } }
    /// The virtual machines' profiles (`vms.bin`, `VMProfiles`): this Mac's, never synced — a virtual
    /// machine is tens of gigabytes on this Mac's disk, and its profile holds its proxy's password.
    var virtualMachinesKey: SymmetricKey { get throws { try vaultKey("virtual-machines") } }

    /// The license's key of an account without an email (`account-key.bin`, `AccountKeyVault`): this
    /// Mac's, never synced; a profile's own process, opened with a grant, cannot derive it.
    var accountKeyKey: SymmetricKey { get throws { try vaultKey("account-key") } }

    /// The account's session token between runs (`account-session.bin`, `AccountSessionVault`): this
    /// Mac's, never synced; a profile's own process, opened with a grant, cannot derive it.
    var accountSessionKey: SymmetricKey { get throws { try vaultKey("account-session") } }

    private func vaultKey(_ purpose: String) throws -> SymmetricKey {
        guard let masterKey else { throw CoreError.notGranted(purpose) }
        return masterKey.derive(info: purpose, salt: vaultSalt)
    }

    private var vaultSalt: Data { withUnsafeBytes(of: header.vaultID.uuid) { Data($0) } }

    /// This vault, open, at another folder: its files were moved there whole (`VaultRestore`, which
    /// builds a restored vault aside and moves it into place once all of it is there). Nothing is
    /// read or written; only a vault opened with the master password can be.
    func moved(to newRoot: URL) throws -> UnlockedVault {
        guard let masterKey else { throw CoreError.notGranted("the vault's header") }
        return UnlockedVault(root: newRoot, header: header, masterKey: masterKey)
    }

    /// The vault's master key sealed under `key`, for what unlocking with Touch ID keeps on this Mac
    /// (`BiometricUnlock.enroll`). Only a vault opened with the master password has it to seal: a
    /// profile's own process, opened with a grant, is refused.
    func sealedMasterKey(under key: SymmetricKey, aad: String) throws -> Data {
        guard let masterKey else { throw CoreError.notGranted("the vault's master key") }
        var raw = masterKey.rawBytes
        defer { wipe(&raw) }
        return try AEAD.seal(raw, key: key, aad: aad)
    }

    /// Raises the vault's generation to this version's (`VaultHeader.currentFormat`) when it is
    /// lower — before anything is written that a version from before could not read, so that such a
    /// version refuses the whole vault instead of failing on one file after another (R3). Only with
    /// the master key: the header is the whole vault's. Returns whether it was raised.
    @discardableResult
    public func raiseGenerationIfNeeded() throws -> Bool {
        guard masterKey != nil else { throw CoreError.notGranted("the vault's header") }
        guard header.format < VaultHeader.currentFormat else { return false }
        var raised = header
        raised.format = VaultHeader.currentFormat
        try MasterVault.writeHeader(raised, in: root)
        header = raised
        return true
    }

    /// Whether `password` opens this vault (one key derivation: Argon2id, a fraction of a second).
    /// Asked before saved passwords are shown, as Safari asks for Touch ID or the login password.
    public func verifyPassword(_ password: String) -> Bool {
        (try? MasterVault.unlock(header: header, root: root, password: password)) != nil
    }

    /// Re-wraps the VMK under a key derived from `newPassword` (Argon2id, or PBKDF2 with
    /// `iterations` for tests). Data keys are unchanged.
    ///
    /// `passwordRevision` goes one above both this header's and `atLeast` — the sync location's, when
    /// the caller knows it — so that the change is the newest there and goes to it at the next sync.
    public func changePassword(current: String, new newPassword: String, iterations: Int? = nil, atLeast known: Int? = nil) throws {
        // Re-verify the current password: an unlocked session alone must not be
        // enough to change it (e.g. an unattended unlocked machine).
        _ = try MasterVault.unlock(header: header, root: root, password: current)
        guard !newPassword.isEmpty else { throw CoreError.invalidConfiguration("empty master password") }
        let revision = max(header.passwordRevision ?? 0, known ?? 0)
        guard (0..<(Int.max - 1)).contains(revision) else { throw CoreError.corruptData("password revision exhausted") }
        try rewrap(password: newPassword, kdf: iterations.map { KDFParameters.generate(iterations: $0) } ?? .recommended(),
                   passwordRevision: revision + 1)
    }

    /// A vault from before Argon2id (PBKDF2): re-wraps the VMK under `kdf` (Argon2id) with the
    /// password it was just unlocked with. That password is checked against the header again —
    /// the VMK is never re-wrapped under a password that does not open the vault. Data keys are
    /// unchanged. Returns whether the header was upgraded.
    @discardableResult
    public func upgradeKDFIfNeeded(password: String, to kdf: KDFParameters = .recommended()) throws -> Bool {
        guard !header.kdf.isMemoryHard, kdf.isMemoryHard else { return false }
        _ = try MasterVault.unlock(header: header, root: root, password: password)
        try rewrap(password: password, kdf: kdf)
        return true
    }

    /// `passwordRevision`: a change of the password (an upgrade of the KDF keeps the header's).
    private func rewrap(password: String, kdf: KDFParameters, passwordRevision: Int? = nil) throws {
        guard let masterKey else { throw CoreError.notGranted("master password") }
        let kek = try KeyDerivation.deriveKey(password: password, parameters: kdf)
        var raw = masterKey.rawBytes
        defer { wipe(&raw) }
        var updated = header
        updated.kdf = kdf
        if let passwordRevision { updated.passwordRevision = passwordRevision }
        updated.wrappedMasterKey = try AEAD.seal(raw, key: kek, aad: VaultHeader.aad(for: header.vaultID))
        try MasterVault.writeHeader(updated, in: root)
        header = updated
    }
}

enum JSONCoding {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        encoder.dataEncodingStrategy = .base64
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.dataDecodingStrategy = .base64
        return decoder
    }
}
