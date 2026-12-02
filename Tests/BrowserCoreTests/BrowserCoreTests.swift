import XCTest
@testable import BrowserCore

/// Low iteration count keeps tests fast; production uses `KDFParameters.recommendedIterations`.
private let testIterations = 1_000

final class KeyDerivationTests: XCTestCase {
    /// RFC 7914 §11, PBKDF2-HMAC-SHA256 test vector.
    func testPBKDF2MatchesRFC7914Vector() throws {
        let derived = try KeyDerivation.pbkdf2SHA256(password: Data("passwd".utf8), salt: Data("salt".utf8),
                                                     iterations: 1, keyLength: 64)
        XCTAssertEqual(derived.hex, "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783")
        let portable = KeyDerivation.portablePBKDF2SHA256(password: Data("passwd".utf8), salt: Data("salt".utf8),
                                                          iterations: 1, keyLength: 64)
        XCTAssertEqual(portable, derived)
    }

    /// A header's PBKDF2 iterations are bounded (1…10 000 000) and refused as an invalid
    /// configuration before anything is derived — a count past UInt32 included, which CommonCrypto's
    /// argument would trap on.
    func testPBKDF2IterationsOutOfRangeAreRefused() throws {
        let salt = Data(repeating: 1, count: 16)
        for iterations in [0, -1, 10_000_001, Int(UInt32.max) + 1, Int.max] {
            let parameters = KDFParameters(algorithm: KDFParameters.pbkdf2SHA256, iterations: iterations, salt: salt)
            XCTAssertThrowsError(try KeyDerivation.validate(parameters), "\(iterations)") { error in
                XCTAssertEqual(error as? CoreError, .invalidConfiguration("PBKDF2 iterations out of range"))
            }
            XCTAssertThrowsError(try KeyDerivation.deriveKey(password: "pw", parameters: parameters), "\(iterations)")
            XCTAssertThrowsError(try KeyDerivation.pbkdf2SHA256(password: Data("pw".utf8), salt: salt, iterations: iterations, keyLength: 32))
        }
        XCTAssertEqual(KeyDerivation.pbkdf2Iterations, 1...10_000_000)
        XCTAssertNoThrow(try KeyDerivation.validate(KDFParameters.generate(iterations: testIterations)))
        XCTAssertNoThrow(try KeyDerivation.validate(KDFParameters.generate()))
        XCTAssertThrowsError(try KeyDerivation.validate(KDFParameters(algorithm: "scrypt", iterations: 1, salt: salt)))
    }

    func testPortableMatchesPlatformForManyIterations() throws {
        let salt = Data(repeating: 7, count: 16)
        XCTAssertEqual(KeyDerivation.portablePBKDF2SHA256(password: Data("pw".utf8), salt: salt, iterations: 4096, keyLength: 32),
                       try KeyDerivation.pbkdf2SHA256(password: Data("pw".utf8), salt: salt, iterations: 4096, keyLength: 32))
    }
}

final class VaultTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-test-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateUnlockAndWrongPassword() throws {
        let created = try MasterVault.create(in: root, password: "correct horse", iterations: testIterations)
        let unlocked = try MasterVault.unlock(in: root, password: "correct horse")
        XCTAssertEqual(created.vaultID, unlocked.vaultID)
        XCTAssertEqual(try created.indexKey.rawBytes, try unlocked.indexKey.rawBytes)
        XCTAssertThrowsError(try MasterVault.unlock(in: root, password: "wrong")) {
            XCTAssertEqual($0 as? CoreError, .wrongPassword)
        }
        XCTAssertThrowsError(try MasterVault.create(in: root, password: "x", iterations: testIterations))
    }

    func testMoveAsideKeepsOldVaultAndFreesTheFolder() throws {
        let old = try MasterVault.create(in: root, password: "forgotten", iterations: testIterations)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = try MasterVault.moveAside(root, date: date)

        XCTAssertFalse(MasterVault.exists(in: root), "the folder is free for a new vault")
        XCTAssertEqual(backup.deletingLastPathComponent().path, root.standardizedFileURL.deletingLastPathComponent().path)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix(root.lastPathComponent + "-backup-"))
        // Nothing was lost: the backup still unlocks with the old password.
        XCTAssertEqual(try MasterVault.unlock(in: backup, password: "forgotten").vaultID, old.vaultID)

        // A new vault can be created, and moving it aside at the same moment picks a new name.
        _ = try MasterVault.create(in: root, password: "new password", iterations: testIterations)
        let second = try MasterVault.moveAside(root, date: date)
        XCTAssertNotEqual(second.path, backup.path)
        XCTAssertTrue(MasterVault.exists(in: second))
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.removeItem(at: second)

        XCTAssertThrowsError(try MasterVault.moveAside(root)) { XCTAssertEqual($0 as? CoreError, .vaultNotFound) }
    }

    func testChangePasswordKeepsData() throws {
        let vault = try MasterVault.create(in: root, password: "old", iterations: testIterations)
        let repo = try ProfileRepository(vault: vault)
        let profile = try repo.create(name: "Work", configuration: ProfileConfiguration(timeZoneIdentifier: "Europe/Berlin"))

        XCTAssertThrowsError(try vault.changePassword(current: "nope", new: "new", iterations: testIterations))
        try vault.changePassword(current: "old", new: "new", iterations: testIterations)

        XCTAssertThrowsError(try MasterVault.unlock(in: root, password: "old"))
        let reopened = try ProfileRepository(vault: MasterVault.unlock(in: root, password: "new"))
        XCTAssertEqual(try reopened.loadConfiguration(profile.id).timeZoneIdentifier, "Europe/Berlin")
    }
}

final class ProfileRepositoryTests: XCTestCase {
    var root: URL!
    var repo: ProfileRepository!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-test-\(UUID().uuidString)")
        repo = try ProfileRepository(vault: MasterVault.create(in: root, password: "pw", iterations: testIterations))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateListReloadRenameDelete() throws {
        let config = ProfileConfiguration(
            startURL: URL(string: "https://example.com"),
            userAgent: "Mozilla/5.0 Test",
            proxy: ProxySettings(kind: .socks5, host: "127.0.0.1", port: 1080, username: "u", password: "p"),
            geolocation: .fixed(latitude: 52.52, longitude: 13.40, accuracyMeters: 50),
            timeZoneIdentifier: "Europe/Berlin",
            webRTCPolicy: .relayOnly)
        let a = try repo.create(name: "  Alpha ", configuration: config)
        let b = try repo.create(name: "Beta", configuration: ProfileConfiguration())
        XCTAssertEqual(a.name, "Alpha")
        XCTAssertEqual(repo.list().map(\.id), [a.id, b.id])

        let reopened = try ProfileRepository(vault: MasterVault.unlock(in: root, password: "pw"))
        XCTAssertEqual(reopened.list().map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(try reopened.loadConfiguration(a.id), config)

        try reopened.rename(a.id, to: "Alpha 2")
        XCTAssertEqual(try reopened.summary(for: a.id).name, "Alpha 2")
        XCTAssertEqual(try reopened.summary(for: a.id).revision, 2)

        try reopened.delete(b.id)
        XCTAssertEqual(reopened.list().map(\.id), [a.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.directory(for: b.id).path))
        XCTAssertThrowsError(try reopened.loadConfiguration(b.id))
    }

    func testNothingReadableOnDisk() throws {
        let profile = try repo.create(name: "SecretName", configuration: ProfileConfiguration(
            proxy: ProxySettings(kind: .httpConnect, host: "proxy.internal", port: 3128, username: "alice", password: "hunter2")))
        try repo.passwordVault(for: profile.id).upsert(PasswordEntry(origin: "https://site.test", username: "bob", password: "s3cret"))
        let enumerator = FileManager.default.enumerator(atPath: root.path)!
        for case let path as String in enumerator where !path.hasSuffix("vault.json") {
            let data = (try? Data(contentsOf: root.appendingPathComponent(path))) ?? Data()
            for needle in ["SecretName", "proxy.internal", "hunter2", "alice", "s3cret", "site.test"] {
                XCTAssertNil(data.range(of: Data(needle.utf8)), "\(needle) found in plaintext in \(path)")
            }
        }
    }

    func testSwappedConfigFilesFailAuthentication() throws {
        let a = try repo.create(name: "A", configuration: ProfileConfiguration(timeZoneIdentifier: "UTC"))
        let b = try repo.create(name: "B", configuration: ProfileConfiguration())
        // Same vault, but a config ciphertext is bound to its profile ID and key.
        try FileManager.default.removeItem(at: repo.configURL(for: b.id))
        try FileManager.default.copyItem(at: repo.configURL(for: a.id), to: repo.configURL(for: b.id))
        XCTAssertThrowsError(try repo.loadConfiguration(b.id)) {
            // Settings that do not open are said as such, with the profile's name (R1); why, for the log.
            guard case let .unreadableSettings(id, profile, reason)? = $0 as? CoreError else { return XCTFail("\($0)") }
            XCTAssertEqual(id, b.id)
            XCTAssertEqual(profile, "B")
            XCTAssertEqual(reason, CoreError.authenticationFailed.description)
        }
    }

    func testValidation() {
        XCTAssertThrowsError(try repo.create(name: "x", configuration: ProfileConfiguration(timeZoneIdentifier: "Mars/Olympus")))
        XCTAssertThrowsError(try repo.create(name: "x", configuration: ProfileConfiguration(
            proxy: ProxySettings(kind: .socks5, host: "h", port: 70000))))
        XCTAssertThrowsError(try repo.create(name: "x", configuration: ProfileConfiguration(userAgent: "bad\nua")))
        XCTAssertThrowsError(try repo.create(name: "x", configuration: ProfileConfiguration(
            geolocation: .fixed(latitude: 91, longitude: 0, accuracyMeters: 10))))
        XCTAssertThrowsError(try repo.create(name: "x", configuration: ProfileConfiguration(startURL: URL(string: "file:///etc/passwd"))))
        XCTAssertThrowsError(try repo.create(name: "   ", configuration: ProfileConfiguration()))
    }

    /// The editor's location fields: finite numbers only ("nan" stopped the app when the picker
    /// drew it), the accuracy held to what the picker shows.
    func testTheLocationFieldsAsTheEditorReadsThem() {
        XCTAssertEqual(GeolocationSetting.number(fromField: " 55,75 "), 55.75)
        XCTAssertEqual(GeolocationSetting.number(fromField: "-33.9"), -33.9)
        for text in ["nan", "NaN", "-nan", "inf", "-infinity", "1e999", "", "abc"] {
            XCTAssertNil(GeolocationSetting.number(fromField: text), text)
            XCTAssertNil(GeolocationSetting.accuracy(fromField: text), text)
        }
        XCTAssertEqual(GeolocationSetting.accuracy(fromField: "50"), 50)
        XCTAssertEqual(GeolocationSetting.accuracy(fromField: "12,5"), 12.5)
        XCTAssertEqual(GeolocationSetting.accuracy(fromField: "1000"), 500, "saved as the picker shows it")
        XCTAssertEqual(GeolocationSetting.accuracy(fromField: "1"), 5)
        XCTAssertEqual(GeolocationSetting.accuracy(fromField: "-20"), 5)
        XCTAssertEqual(GeolocationSetting.accuracyRange, 5...500)
    }

    func testPasswordVault() throws {
        let profile = try repo.create(name: "P", configuration: ProfileConfiguration())
        let vault = try repo.passwordVault(for: profile.id)
        try vault.upsert(PasswordEntry(origin: "https://example.com", username: "a", password: "1"))
        try vault.upsert(PasswordEntry(origin: "https://example.com", username: "a", password: "2"))
        try vault.upsert(PasswordEntry(origin: "https://example.com:8443", username: "a", password: "3"))

        let reopened = try repo.passwordVault(for: profile.id)
        XCTAssertEqual(reopened.entries(for: URL(string: "https://EXAMPLE.com:443/login?x")!).map(\.password), ["2"])
        XCTAssertEqual(reopened.entries(for: URL(string: "https://example.com:8443/")!).map(\.password), ["3"])
        XCTAssertTrue(reopened.entries(for: URL(string: "http://example.com/")!).isEmpty)
        XCTAssertTrue(reopened.entries(for: URL(string: "https://sub.example.com/")!).isEmpty)

        // HTTP authentication answered by itself: over https, with a password — never one without
        // a password, never over plain http.
        let other = try repo.passwordVault(for: repo.create(name: "HTTP auth", configuration: ProfileConfiguration()).id)
        try other.upsert(PasswordEntry(origin: "https://site.example", username: "a", password: "2"))
        try other.upsert(PasswordEntry(origin: "https://codes.example", username: "only-a-code", password: ""))
        try other.upsert(PasswordEntry(origin: "http://plain.example", username: "a", password: "4"))
        XCTAssertEqual(other.httpAuthenticationEntry(for: URL(string: "https://site.example/")!)?.password, "2")
        XCTAssertNil(other.httpAuthenticationEntry(for: URL(string: "https://codes.example/")!), "no password, nothing sent")
        XCTAssertEqual(other.entries(for: URL(string: "http://plain.example/")!).count, 1)
        XCTAssertNil(other.httpAuthenticationEntry(for: URL(string: "http://plain.example/")!), "not over plain http")
        try other.upsert(PasswordEntry(origin: "https://codes.example", username: "with-password", password: "5"))
        XCTAssertEqual(other.httpAuthenticationEntry(for: URL(string: "https://codes.example:443/")!)?.password, "5")

        try reopened.remove(id: reopened.allEntries()[0].id)
        XCTAssertEqual(try repo.passwordVault(for: profile.id).allEntries().count, 1)
    }

    /// The manager's password window and the profile's own process hold the same file open at
    /// once: a login one of them saves is neither lost to nor hidden from the other.
    func testPasswordVaultOpenTwiceKeepsBothProcessesChanges() throws {
        let profile = try repo.create(name: "Two processes", configuration: ProfileConfiguration())
        let manager = try repo.passwordVault(for: profile.id)
        let profileProcess = try repo.passwordVault(for: profile.id)
        try manager.upsert(PasswordEntry(origin: "https://a.example", username: "u", password: "1"))
        // The other copy sees it without being reopened…
        XCTAssertEqual(profileProcess.allEntries().map(\.origin), ["https://a.example"])
        // …and a change it makes is made on top of it, not on what it read when it was opened.
        try profileProcess.upsert(PasswordEntry(origin: "https://b.example", username: "u", password: "2"))
        XCTAssertEqual(manager.allEntries().map(\.origin), ["https://a.example", "https://b.example"])
        let first = try XCTUnwrap(manager.allEntries().first)
        try profileProcess.markUsed(id: first.id)
        try manager.remove(id: try XCTUnwrap(manager.allEntries().last).id)
        XCTAssertEqual(profileProcess.allEntries().map(\.origin), ["https://a.example"])
        XCTAssertNotNil(profileProcess.allEntries().first?.lastUsedAt)
        XCTAssertEqual(try repo.passwordVault(for: profile.id).allEntries().count, 1)
    }
}

final class ArchiveTests: XCTestCase {
    var root: URL!
    let key = SymmetricKeyFactory.make()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeTree() throws -> (data: URL, cache: URL, big: Data) {
        let data = root.appendingPathComponent("src-data")
        let cache = root.appendingPathComponent("src-cache")
        try FileManager.default.createDirectory(at: data.appendingPathComponent("IndexedDB/https_example.com_0"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache.appendingPathComponent("empty-dir"), withIntermediateDirectories: true)
        let big = secureRandomBytes(300_000)
        try big.write(to: data.appendingPathComponent("IndexedDB/https_example.com_0/db.sqlite3"))
        try Data("cookie=1".utf8).write(to: data.appendingPathComponent("Cookies.binarycookies"))
        try Data().write(to: cache.appendingPathComponent("zero-length"))
        return (data, cache, big)
    }

    func testRoundTrip() throws {
        let (data, cache, big) = try makeTree()
        let archive = root.appendingPathComponent("webdata.pbsa")
        // Small chunk size to exercise multi-chunk streams.
        let sealed = try EncryptedDirectoryArchive.seal(roots: ["data": data, "cache": cache, "missing": root.appendingPathComponent("nope")],
                                                        to: archive, key: key, chunkSize: 4096)
        XCTAssertEqual(sealed.files, 3)

        let outData = root.appendingPathComponent("out-data")
        let outCache = root.appendingPathComponent("out-cache")
        let restored = try EncryptedDirectoryArchive.unseal(from: archive, key: key,
                                                            destinations: ["data": outData, "cache": outCache, "missing": root.appendingPathComponent("out-missing")])
        XCTAssertEqual(restored.files, 3)
        XCTAssertEqual(try Data(contentsOf: outData.appendingPathComponent("IndexedDB/https_example.com_0/db.sqlite3")), big)
        XCTAssertEqual(try Data(contentsOf: outData.appendingPathComponent("Cookies.binarycookies")), Data("cookie=1".utf8))
        XCTAssertEqual(try Data(contentsOf: outCache.appendingPathComponent("zero-length")), Data())
        XCTAssertTrue(FileManager.default.fileExists(atPath: outCache.appendingPathComponent("empty-dir").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("out-missing").path))
        // No plaintext in the archive.
        XCTAssertNil(try Data(contentsOf: archive).range(of: Data("cookie=1".utf8)))
    }

    func testTwoLabelsCannotLeaveHalfARestoreAtOneDestination() throws {
        let (data, cache, _) = try makeTree()
        let archive = root.appendingPathComponent("webdata.pbsa")
        try EncryptedDirectoryArchive.seal(roots: ["data": data, "cache": cache], to: archive, key: key)
        let original = try Data(contentsOf: archive)
        let output = root.appendingPathComponent("restored")
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key,
                                                                    destinations: ["cache": output, "data": output]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: archive), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.contains(".unseal-") })
    }

    func testAnEmptyDirectoryAppearingMidRestoreIsPreserved() throws {
        let (data, cache, _) = try makeTree()
        let archive = root.appendingPathComponent("webdata.pbsa")
        try EncryptedDirectoryArchive.seal(roots: ["a": cache, "b": data, "c": cache], to: archive, key: key)
        let outputs = ["a", "b", "c"].map { root.appendingPathComponent("out-" + $0) }
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key) { label in
            if label == "c" { try FileManager.default.createDirectory(at: outputs[1], withIntermediateDirectories: false) }
            return self.root.appendingPathComponent("out-" + label)
        })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputs[1].path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputs[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputs[2].path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.contains(".unseal-") })
    }

    func testTamperingTruncationAndWrongKeyLeaveNoPlaintext() throws {
        let (data, cache, _) = try makeTree()
        let archive = root.appendingPathComponent("webdata.pbsa")
        try EncryptedDirectoryArchive.seal(roots: ["data": data, "cache": cache], to: archive, key: key, chunkSize: 4096)
        let original = try Data(contentsOf: archive)
        let out = root.appendingPathComponent("out")

        var flipped = original
        flipped[original.count / 2] ^= 0x01
        try flipped.write(to: archive)
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["data": out]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))

        // Drop the final chunk (a whole record) — must be detected as truncation.
        try original.prefix(original.count - 40).write(to: archive)
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["data": out]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))

        try (original + Data([0])).write(to: archive)
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["data": out]))

        try original.write(to: archive)
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: SymmetricKeyFactory.make(), destinations: ["data": out]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))

        // Unknown root label in archive (no destination given for "cache").
        XCTAssertThrowsError(try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["data": out]))
        XCTAssertNoThrow(try EncryptedDirectoryArchive.unseal(from: archive, key: key,
                                                              destinations: ["data": out, "cache": root.appendingPathComponent("oc")]))
    }

    /// A store of many small files — what WebKit's network cache is — comes back whole, whatever
    /// the chunk size: every record's fields are read across chunk borders (a 64-byte chunk is
    /// shorter than a file's path), and at the size the app seals with. The reader hands out
    /// each field from where it stands in the chunk; it once copied the rest of the chunk for
    /// every field (`EncryptedChunkReader.read`).
    func testManySmallFilesComeBackWholeAtAnyChunkSize() throws {
        let source = root.appendingPathComponent("src-many")
        var expected: [String: Data] = [:]
        for index in 0..<600 {
            let folder = "Records/\(index % 7)/Resource"
            try FileManager.default.createDirectory(at: source.appendingPathComponent(folder), withIntermediateDirectories: true)
            // Sizes around the fields' own: empty, one byte, a few, and a few thousand.
            let bytes = secureRandomBytes([0, 1, 7, 63, 64, 65, 500, 4097][index % 8] + index % 3)
            let path = "\(folder)/\(String(format: "%04d", index))-blob"
            try bytes.write(to: source.appendingPathComponent(path))
            expected[path] = bytes
        }
        for chunkSize in [64, 4096, EncryptedDirectoryArchive.defaultChunkSize] {
            let archive = root.appendingPathComponent("many-\(chunkSize).pbsa")
            let sealed = try EncryptedDirectoryArchive.seal(roots: ["cache": source], to: archive, key: key, chunkSize: chunkSize)
            XCTAssertEqual(sealed.files, expected.count)
            let out = root.appendingPathComponent("out-many-\(chunkSize)")
            let started = Date()
            let restored = try EncryptedDirectoryArchive.unseal(from: archive, key: key, destinations: ["cache": out])
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            XCTAssertEqual(restored.files, expected.count)
            XCTAssertEqual(restored.bytes, sealed.bytes)
            for (path, bytes) in expected {
                XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(path)), bytes, "\(path), chunks of \(chunkSize)")
            }
            print("archive: \(expected.count) small files (\(sealed.bytes) bytes) unsealed from chunks of \(chunkSize) in \(milliseconds) ms")
        }
    }

    /// The reader's reads, whatever their sizes, give the stream's bytes in order, and its end is
    /// still checked: nothing left unread, nothing after the last chunk.
    func testTheReaderHandsOutTheStreamInOrder() throws {
        let file = root.appendingPathComponent("stream.pbsa")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let plaintext = secureRandomBytes(10_000)
        do {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let writer = try EncryptedChunkWriter(handle: handle, key: key, chunkSize: 100)
            try writer.write(plaintext)
            try writer.finish()
        }
        func reader() throws -> (EncryptedChunkReader, FileHandle) {
            let handle = try FileHandle(forReadingFrom: file)
            return (try EncryptedChunkReader(handle: handle, key: key), handle)
        }
        // Sizes below, at and above a chunk, and none at all.
        let (first, firstHandle) = try reader()
        defer { try? firstHandle.close() }
        var read = Data()
        var sizes = [1, 2, 0, 99, 100, 101, 1, 250, 8, 3_000]
        sizes.append(plaintext.count - sizes.reduce(0, +))
        for size in sizes { read.append(try first.read(size)) }
        XCTAssertEqual(read, plaintext)
        XCTAssertNoThrow(try first.finish())
        XCTAssertThrowsError(try first.read(1))
        // An end asked for with bytes still unread is refused, as before.
        let (second, secondHandle) = try reader()
        defer { try? secondHandle.close() }
        XCTAssertEqual(try second.read(9_990), plaintext.prefix(9_990))
        XCTAssertThrowsError(try second.finish())
        // More than the stream holds.
        let (third, thirdHandle) = try reader()
        defer { try? thirdHandle.close() }
        XCTAssertThrowsError(try third.read(10_001))
    }

    func testSymlinksAreNotFollowed() throws {
        let data = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("link").path, withDestinationPath: "/etc")
        let archive = root.appendingPathComponent("a.pbsa")
        let stats = try EncryptedDirectoryArchive.seal(roots: ["data": data], to: archive, key: key)
        XCTAssertEqual(stats.skipped, ["data/link"])
        XCTAssertEqual(stats.files, 0)
    }
}

final class SyncTests: XCTestCase {
    var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("pb-sync-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    func testTwoDevices() async throws {
        let transport = LocalDirectorySyncTransport(directory: base.appendingPathComponent("server"))
        let rootA = base.appendingPathComponent("deviceA")
        let rootB = base.appendingPathComponent("deviceB")

        let repoA = try ProfileRepository(vault: MasterVault.create(in: rootA, password: "pw", iterations: testIterations))
        let profile = try repoA.create(name: "Shared", configuration: ProfileConfiguration(timeZoneIdentifier: "Asia/Tokyo"))
        try repoA.passwordVault(for: profile.id).upsert(PasswordEntry(origin: "https://a.test", username: "u", password: "p"))
        let engineA = try SyncEngine(repository: repoA, transport: transport)
        let first = try await engineA.sync()
        XCTAssertEqual(Set(first.pushed), ["index", "profile/\(profile.id.uuidString)/config", "profile/\(profile.id.uuidString)/passwords"])

        // Server contents reveal neither names nor settings.
        for name in try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("server").path) {
            let blob = try Data(contentsOf: base.appendingPathComponent("server/\(name)"))
            XCTAssertNil(blob.range(of: Data("Shared".utf8)))
            XCTAssertNil(blob.range(of: Data("Asia/Tokyo".utf8)))
            XCTAssertNil(blob.range(of: Data("index".utf8)))
        }

        do {
            _ = try await SyncEngine.bootstrap(transport: transport, root: rootB, password: "bad")
            XCTFail("bootstrap with wrong password must fail")
        } catch {
            XCTAssertEqual(error as? CoreError, .wrongPassword)
        }
        let vaultB = try await SyncEngine.bootstrap(transport: transport, root: rootB, password: "pw")
        let repoB = try ProfileRepository(vault: vaultB)
        let engineB = try SyncEngine(repository: repoB, transport: transport)
        _ = try await engineB.sync()
        XCTAssertEqual(repoB.list().map(\.name), ["Shared"])
        XCTAssertEqual(try repoB.loadConfiguration(profile.id).timeZoneIdentifier, "Asia/Tokyo")
        XCTAssertEqual(try repoB.passwordVault(for: profile.id).allEntries().map(\.password), ["p"])

        // Nothing changed → nothing pushed.
        let idle = try await engineB.sync()
        XCTAssertTrue(idle.pushed.isEmpty && idle.pulled.isEmpty)

        // Concurrent changes: B renames, A adds a profile; index merge keeps both.
        try repoB.rename(profile.id, to: "Renamed")
        let second = try repoA.create(name: "OnlyA", configuration: ProfileConfiguration())
        _ = try await engineB.sync()
        _ = try await engineA.sync()
        _ = try await engineB.sync()
        XCTAssertEqual(Set(repoA.list().map(\.name)), ["Renamed", "OnlyA"])
        XCTAssertEqual(Set(repoB.list().map(\.name)), ["Renamed", "OnlyA"])

        // Deletion propagates and is not resurrected. On the other device the profile's folder is
        // kept, for the person to bring back or remove for good (R3); on the device that deleted
        // it, it is gone.
        try repoA.delete(second.id)
        _ = try await engineA.sync()
        let report = try await engineB.sync()
        XCTAssertEqual(report.deletedProfileIDs, [second.id])
        XCTAssertEqual(repoB.list().map(\.name), ["Renamed"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoA.directory(for: second.id).path))
        XCTAssertEqual(repoB.keptDeletedProfiles().map(\.id), [second.id])
        XCTAssertEqual(repoB.keptDeletedProfiles().map(\.name), ["OnlyA"])
        try repoB.removeKeptDeletedProfile(second.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoB.directory(for: second.id).path))
    }

    func testEnvelopeRejectsMovedBlob() throws {
        let root = base.appendingPathComponent("v")
        let vault = try MasterVault.create(in: root, password: "pw", iterations: testIterations)
        let codec = try SyncCodec(vault: vault)
        let blob = try codec.encode(SyncPayload(logicalName: "index", deleted: false, data: Data("x".utf8)), revision: 3)
        XCTAssertEqual(try codec.decode(blob).payload.data, Data("x".utf8))

        var envelope = try JSONDecoder().decode(SyncEnvelope.self, from: blob)
        envelope.revision = 4
        XCTAssertThrowsError(try codec.decode(JSONEncoder().encode(envelope)))
        envelope.revision = 3
        envelope.objectID = codec.objectID(for: "profile/x/config")
        XCTAssertThrowsError(try codec.decode(JSONEncoder().encode(envelope)))
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum SymmetricKeyFactory {
    static func make() -> SymmetricKey { SymmetricKey(size: .bits256) }
}
