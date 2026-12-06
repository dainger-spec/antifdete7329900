import XCTest
@testable import BrowserCore

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class VMProfileTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-vm-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testBaseToolsUpdateRequiresAKnownOlderVersionAndDisappearsWhenRecorded() {
        let offered = VMGuestTools.version
        var base = VMBaseInfo(stage: .installed, version: "26.0", build: "fixture", toolsVersion: offered - 1)
        XCTAssertFalse(base.hasToolsUpdate)
        base.stage = .ready
        XCTAssertTrue(base.hasToolsUpdate)
        base.recordToolsVersion(nil)
        XCTAssertTrue(base.hasToolsUpdate)
        base.recordToolsVersion(offered)
        XCTAssertFalse(base.hasToolsUpdate)
        base.recordToolsVersion(offered - 1)
        XCTAssertEqual(base.toolsVersion, offered)
    }

    func testANetworkCardsAddressIsItsOwnLocallyAdministeredAndUnicast() {
        var generator = SeededGenerator(state: 3)
        let addresses = (0..<200).map { _ in VMProfile.randomMACAddress(using: &generator) }
        XCTAssertEqual(Set(addresses).count, 200)
        for address in addresses {
            let bytes = address.split(separator: ":").compactMap { UInt8($0, radix: 16) }
            XCTAssertEqual(bytes.count, 6, address)
            XCTAssertEqual(bytes[0] & 0x02, 0x02, "locally administered: \(address)")
            XCTAssertEqual(bytes[0] & 0x01, 0, "unicast: \(address)")
        }
    }

    func testAProfileIsCheckedBeforeItIsKept() throws {
        let proxy = ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "u", password: "p")
        XCTAssertNoThrow(try VMProfile(name: "Shop", proxy: proxy, timeZoneIdentifier: "Europe/Berlin", language: "de-DE",
                                       startURL: "https://example.com/").validate())
        XCTAssertThrowsError(try VMProfile(name: "  ").validate())
        XCTAssertThrowsError(try VMProfile(name: "A", timeZoneIdentifier: "Mars/Olympus").validate())
        XCTAssertThrowsError(try VMProfile(name: "A", language: "not a tag").validate())
        XCTAssertThrowsError(try VMProfile(name: "A", startURL: "file:///etc/passwd").validate())
        XCTAssertThrowsError(try VMProfile(name: "A", memoryGB: 1).validate())
        XCTAssertThrowsError(try VMProfile(name: "A", proxy: ProxySettings(kind: .httpConnect, host: "p.example", port: 443, tlsToProxy: true)).validate(),
                             "TLS to the proxy is not carried by the machine's network yet")
        XCTAssertEqual(try VMProfile.validatedName("  Shop DE \nsecond line"), "Shop DE")
    }

    func testAMachineMadeLikeAnotherIsAnotherMacWithTheSameSettings() throws {
        var generator = SeededGenerator(state: 11)
        let proxy = ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "u", password: "p")
        var first = VMProfile(name: "Shop DE", proxy: proxy, timeZoneIdentifier: "Europe/Berlin", language: "de-DE", countryCode: "DE",
                              displayID: "macbook-pro-14", memoryGB: 6, macAddress: "02:11:22:33:44:55", startURL: "https://example.com/",
                              notes: "the shop", accent: VMAccent.multicolor.rawValue, computerName: "Anna's MacBook Pro",
                              blockedHosts: ["ads.example.net"], keyboard: VMKeyboardLayout.automatic, instantWake: true)
        first.lastLaunchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.duplicate(named: "Shop DE 2", using: &generator)
        // What is a machine's own is made anew: its id — and with it its folder, its disk and the
        // identifier its macOS sees — and its network card's address; and it was never started.
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNotEqual(second.macAddress, first.macAddress)
        XCTAssertTrue(VMProfile.isMACAddress(second.macAddress), second.macAddress)
        XCTAssertNil(second.lastLaunchedAt)
        XCTAssertEqual(second.name, "Shop DE 2")
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        XCTAssertNotEqual(library.machineDirectory(for: second.id), library.machineDirectory(for: first.id))
        // An accent colour is drawn again, as for any new machine — one of macOS's.
        XCTAssertNotNil(second.accent.flatMap(VMAccent.init(rawValue:)))
        XCTAssertNil(VMProfile(name: "A", accent: nil).duplicate(named: "A 2", using: &generator).accent, "left to the system stays so")
        // What the person set stays, for them to change what differs.
        var expected = first
        expected.id = second.id
        expected.name = second.name
        expected.createdAt = second.createdAt
        expected.lastLaunchedAt = nil
        expected.macAddress = second.macAddress
        expected.accent = second.accent
        XCTAssertEqual(second, expected)
        XCTAssertNoThrow(try second.validate())
        // Two made from one differ from each other too.
        let third = first.duplicate(named: "Shop DE 3", using: &generator)
        XCTAssertNotEqual(third.id, second.id)
        XCTAssertNotEqual(third.macAddress, second.macAddress)
        // And both are kept beside the first.
        var list = VMProfiles()
        try list.save(first)
        try list.save(second)
        try list.save(third)
        XCTAssertEqual(list.profiles.map(\.name), ["Shop DE", "Shop DE 2", "Shop DE 3"])
    }

    /// A password corrected in the Proxies section reaches the machines that use the proxy, as it
    /// reaches the Safari profiles: a machine keeps a copy of its proxy, and its start failed on
    /// the old password however often the person corrected it there.
    func testAMachineFollowsItsProxyEditedInTheProxiesSection() throws {
        let old = ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "u", password: "expired")
        let other = ProxySettings(kind: .socks5, host: "fr.example", port: 1080, username: "u", password: "expired")
        var list = VMProfiles()
        let first = VMProfile(name: "Shop DE", proxy: old)
        let second = VMProfile(name: "Shop DE 2", proxy: old)
        let elsewhere = VMProfile(name: "Shop FR", proxy: other)
        let direct = VMProfile(name: "Direct")
        for profile in [first, second, elsewhere, direct] { try list.save(profile) }
        var corrected = old
        corrected.password = "new"
        XCTAssertEqual(Set(list.follow(corrected, previous: old)), [first.id, second.id])
        XCTAssertEqual(list.profile(first.id)?.proxy?.password, "new")
        XCTAssertEqual(list.profile(second.id)?.proxy?.password, "new")
        XCTAssertEqual(list.profile(elsewhere.id)?.proxy, other)
        XCTAssertNil(list.profile(direct.id)?.proxy)
        // Nothing more to follow the second time.
        XCTAssertEqual(list.follow(corrected, previous: old), [])
        // A new port the provider gave: followed too.
        var moved = corrected
        moved.port = 2080
        XCTAssertEqual(Set(list.follow(moved, previous: corrected)), [first.id, second.id])
        XCTAssertEqual(list.profile(first.id)?.proxy?.port, 2080)
        // A proxy a machine cannot use (TLS to the proxy): the machine keeps its own.
        var tls = moved
        tls.tlsToProxy = true
        XCTAssertEqual(list.follow(tls, previous: moved), [])
        XCTAssertEqual(list.profile(first.id)?.proxy, moved)
    }

    func testAMachineMadeLikeAnotherGetsTheNextNameNobodyHas() {
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "Shop DE", taken: ["Shop DE"]), "Shop DE 2")
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "Shop DE", taken: ["Shop DE", "Shop DE 2", "Shop DE 3"]), "Shop DE 4")
        // A name that ends in a number goes on from it.
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "Shop DE 2", taken: ["Shop DE", "Shop DE 2"]), "Shop DE 3")
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "Machine 9", taken: ["Machine 9", "Machine 10"]), "Machine 11")
        // A number that is the whole name, or no counter, is part of the name.
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "2024", taken: []), "2024 2")
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "Shop 0", taken: []), "Shop 0 2")
        XCTAssertEqual(VMProfile.nameForDuplicate(of: "  Shop  ", taken: []), "Shop 2")
        // Never longer than a name may be.
        let long = String(repeating: "m", count: 64)
        let made = VMProfile.nameForDuplicate(of: long, taken: [long])
        XCTAssertEqual(made, String(repeating: "m", count: 62) + " 2")
        XCTAssertEqual(try? VMProfile.validatedName(made), made)
    }

    func testTheTimeZoneAndLanguageFollowWhereTheProxyComesOut() {
        let proxy = ProxySettings(kind: .socks5, host: "fr.example", port: 1080)
        let check = ProxyCheckResult(checkedAt: Date(), exitIP: "203.0.113.7", countryCode: "fr", timeZoneIdentifier: "Europe/Paris")
        let followed = VMProfile(name: "A", proxy: proxy).followingProxy(check: check)
        XCTAssertEqual(followed.timeZoneIdentifier, "Europe/Paris")
        XCTAssertEqual(followed.language, "fr-FR")
        XCTAssertEqual(followed.countryCode, "FR")

        // The person's own choice stays; so does a profile whose proxy did not answer, or has none.
        let own = VMProfile(name: "A", proxy: proxy, timeZoneIdentifier: "Asia/Tokyo", language: "ja-JP", localeFollowsProxy: false)
        XCTAssertEqual(own.followingProxy(check: check), own)
        let dead = ProxyCheckResult(checkedAt: Date(), failure: .noAnswer, countryCode: "FR", timeZoneIdentifier: "Europe/Paris")
        XCTAssertNil(VMProfile(name: "A", proxy: proxy).followingProxy(check: dead).timeZoneIdentifier)
        XCTAssertNil(VMProfile(name: "A").followingProxy(check: check).timeZoneIdentifier)
    }

    @MainActor
    func testTheSingaporeExitSetsTheGuestClockOnLaunch() async throws {
        let proxy = ProxySettings(kind: .socks5, host: "sg.example", port: 1080)
        let reply = Data(#"{"country":"SG","timezone":"Asia/Singapore"}"#.utf8)
        let fields = try JSONCoding.decoder.decode([String: String].self, from: reply)
        let check = ProxyCheckResult(exitIP: "203.0.113.7", countryCode: fields["country"],
                                     timeZoneIdentifier: fields["timezone"])
        let original = VMProfile(name: "A", proxy: proxy, timeZoneIdentifier: "America/Los_Angeles")
        let settings = VMGuestSettings(profile: original.followingProxy(check: check)).text
        XCTAssertTrue(settings.contains("LUMEN_TIMEZONE=Asia/Singapore\n"))
        XCTAssertTrue(settings.contains("LUMEN_LOCALE=en_SG\n"))
    }

    func testNewMachinesFollowTheConnectionAndExistingMachinesKeepTheirLocaleChoice() throws {
        let exit = ProxyCheckResult(checkedAt: Date(), exitIP: "203.0.113.9", countryCode: "de", timeZoneIdentifier: "Europe/Berlin")
        let plain = VMProfile(name: "A", localeFollowsConnection: false)
        XCTAssertFalse(plain.localeFollowsConnection)
        XCTAssertFalse(plain.asksWhereTheConnectionComesOut)
        XCTAssertEqual(plain.followingConnection(exit: exit), plain)
        let chosen = VMProfile(name: "A")
        XCTAssertTrue(chosen.asksWhereTheConnectionComesOut)
        let followed = chosen.followingConnection(exit: exit)
        XCTAssertEqual(followed.timeZoneIdentifier, "Europe/Berlin")
        XCTAssertEqual(followed.language, "de-DE")
        XCTAssertEqual(followed.countryCode, "DE")
        let settings = VMGuestSettings(profile: followed).text
        XCTAssertTrue(settings.contains("LUMEN_TIMEZONE=Europe/Berlin\n"))
        XCTAssertTrue(settings.contains("LUMEN_LOCALE=de_DE\n"))
        // No answer: the machine keeps what it had.
        let before = VMProfile(name: "A", timeZoneIdentifier: "Europe/Paris", language: "fr-FR", localeFollowsConnection: true)
        XCTAssertEqual(before.followingConnection(exit: ProxyCheckResult.dead(.noAnswer)), before)
        XCTAssertEqual(before.followingConnection(exit: nil), before)
        // With a proxy the proxy is followed, not the Mac; set by hand, nothing is.
        let proxied = VMProfile(name: "A", proxy: ProxySettings(kind: .socks5, host: "fr.example", port: 1080), localeFollowsConnection: true)
        XCTAssertFalse(proxied.asksWhereTheConnectionComesOut)
        XCTAssertEqual(proxied.followingConnection(exit: exit), proxied)
        let own = VMProfile(name: "A", timeZoneIdentifier: "Asia/Tokyo", language: "ja-JP", localeFollowsProxy: false, localeFollowsConnection: true)
        XCTAssertFalse(own.asksWhereTheConnectionComesOut)
        XCTAssertEqual(own.followingConnection(exit: exit), own)
        // Kept through a save, and absent in a list from before the choice.
        XCTAssertTrue(try JSONCoding.decoder.decode(VMProfile.self, from: JSONCoding.encoder.encode(chosen)).localeFollowsConnection)
        XCTAssertFalse(try JSONCoding.decoder.decode(VMProfile.self, from: JSONCoding.encoder.encode(plain)).localeFollowsConnection)
        XCTAssertFalse(plain.duplicate(named: "B").localeFollowsConnection)
        let old = #"{"id":"6F1C2E8A-0B0D-4C36-9C2A-7E7C0A1B2C3D","name":"Old","displayID":"macbook-air-13","memoryGB":4,"macAddress":"02:11:22:33:44:55"}"#
        XCTAssertFalse(try JSONCoding.decoder.decode(VMProfile.self, from: Data(old.utf8)).localeFollowsConnection)
        // A region of the person's own goes with a language set by hand only.
        XCTAssertTrue(VMGuestSettings(profile: VMProfile(name: "A", language: "en-US", regionCode: "DE", localeFollowsConnection: true)).text.contains("LUMEN_LOCALE=en_US\n"))
        XCTAssertTrue(VMGuestSettings(profile: VMProfile(name: "A", language: "en-US", localeFollowsProxy: false, regionCode: "DE")).text.contains("LUMEN_LOCALE=en_DE\n"))
    }

    func testTheProfilesAreStoredEncryptedAtTheVaultsRootAndNotSynced() async throws {
        let repository = try ProfileRepository(vault: MasterVault.create(in: root.appendingPathComponent("A"), password: "pw", iterations: 1_000))
        let vault = repository.vault
        XCTAssertEqual(try VMProfiles.load(from: vault), VMProfiles())
        var profiles = VMProfiles()
        // Whole seconds: the file keeps times to the second.
        let made = Date(timeIntervalSince1970: 1_800_000_000)
        let proxy = ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "user", password: "secret-password")
        let first = VMProfile(name: "Shop DE", createdAt: made, proxy: proxy, macAddress: "02:00:00:00:00:01")
        try profiles.save(first)
        // The same card's address on a second machine is replaced.
        try profiles.save(VMProfile(name: "Shop FR", createdAt: made, macAddress: "02:00:00:00:00:01"))
        XCTAssertNotEqual(profiles.profiles[1].macAddress, "02:00:00:00:00:01")
        XCTAssertThrowsError(try profiles.save(VMProfile(name: "")))
        try profiles.save(to: vault)
        XCTAssertEqual(try VMProfiles.load(from: vault), profiles)
        let onDisk = try Data(contentsOf: vault.root.appendingPathComponent("vms.bin"))
        XCTAssertNil(onDisk.range(of: Data("secret-password".utf8)))
        XCTAssertNil(onDisk.range(of: Data("Shop DE".utf8)))

        var renamed = first
        renamed.name = "Shop Berlin"
        try profiles.save(renamed)
        XCTAssertEqual(profiles.profiles.map(\.name), ["Shop Berlin", "Shop FR"], "saved again by its id: replaced, not added")
        profiles.markLaunched(first.id, at: made.addingTimeInterval(60))
        XCTAssertEqual(profiles.profile(first.id)?.lastLaunchedAt, made.addingTimeInterval(60))
        XCTAssertEqual(profiles.remove(first.id)?.id, first.id)
        XCTAssertNil(profiles.remove(first.id))

        let transport = LocalDirectorySyncTransport(directory: root.appendingPathComponent("server"))
        let report = try await SyncEngine(repository: repository, transport: transport).sync()
        XCTAssertFalse(report.pushed.contains { $0.contains("vms") }, "the machines are this Mac's")

        // A later version's profile does not cost the list; a later format is refused whole.
        let later = #"{"format": 1, "profiles": [{"id": 7}, {"id": "\#(UUID().uuidString)", "name": "Kept"}]}"#
        XCTAssertEqual(try JSONCoding.decoder.decode(VMProfiles.self, from: Data(later.utf8)).profiles.map(\.name), ["Kept"])
    }
}

final class VMRequirementsTests: XCTestCase {
    func testTheScreensAreRealMacsAndAnUnknownOneIsTheStandard() {
        XCTAssertEqual(VMDisplay.standard.pointsWide, 1470)
        XCTAssertEqual(VMDisplay.standard.pixelsWide, 2940)
        XCTAssertEqual(VMDisplay.preset("macbook-pro-14").pointsHigh, 982)
        XCTAssertEqual(VMDisplay.preset("a-later-versions-screen"), VMDisplay.standard)
        XCTAssertEqual(Set(VMDisplay.presets.map(\.id)).count, VMDisplay.presets.count)
        XCTAssertEqual(VMDisplay.preset("external-1080p").pixelsWide, 1920, "an ordinary screen is not doubled")
    }

    func testWhatStandsInTheWayIsSaidBeforeAnythingIsFetched() {
        let gib = VMRequirements.gibibyte
        let download = 17 * gib
        let needed = VMRequirements.setupBytes(downloadBytes: download)
        XCTAssertGreaterThan(needed, download + VMRequirements.installedBaseBytes)
        XCTAssertEqual(VMRequirements.problems(appleSilicon: true, helperAvailable: true, freeDisk: needed, downloadBytes: download,
                                               hostMemory: 16 * gib), [])
        let all = VMRequirements.problems(appleSilicon: false, helperAvailable: false, freeDisk: 10 * gib, downloadBytes: download,
                                          hostMemory: 8 * gib, machineMemoryGB: 6)
        XCTAssertEqual(all, [.notAppleSilicon, .unavailableInThisBuild, .notEnoughDisk(needed: needed, free: 10 * gib),
                             .littleMemory(machine: 6 * gib, host: 8 * gib)])
        XCTAssertEqual(all.map(VMRequirements.stops), [true, true, true, false], "little memory is a warning")
        XCTAssertEqual(VMRequirements.cores(hostCores: 10), 8)
        XCTAssertEqual(VMRequirements.cores(hostCores: 4), 4)
        XCTAssertTrue(VMRequirements.memoryChoices.contains(VMRequirements.standardMemoryGB))
        // A new machine gets what the Mac can spare: with 4 GB macOS in it stutters.
        let gigabyte = VMRequirements.gibibyte
        XCTAssertEqual(VMRequirements.recommendedMemoryGB(hostMemory: 8 * gigabyte), 4)
        XCTAssertEqual(VMRequirements.recommendedMemoryGB(hostMemory: 16 * gigabyte), 6)
        XCTAssertEqual(VMRequirements.recommendedMemoryGB(hostMemory: 18 * gigabyte), 6)
        XCTAssertEqual(VMRequirements.recommendedMemoryGB(hostMemory: 24 * gigabyte), 8)
        XCTAssertEqual(VMRequirements.recommendedMemoryGB(hostMemory: 64 * gigabyte), 8)
        for host in [Int64(0), 8, 12, 16, 24, 32, 128] {
            XCTAssertTrue(VMRequirements.memoryChoices.contains(VMRequirements.recommendedMemoryGB(hostMemory: host * gigabyte)))
        }
    }

    /// A Mac with 8 GB: a new machine fits (it gets 4, and the Mac keeps 4) — and two of them at
    /// once take all of it, which is said (a warning, never a refusal); on a Mac with 16 GB two
    /// machines as recommended leave it room.
    func testTwoMachinesOnAMacWith8GBAreSaidToBeTooMuch() {
        let gib = VMRequirements.gibibyte
        let small = 8 * gib
        let one = VMRequirements.recommendedMemoryGB(hostMemory: small)
        XCTAssertEqual(VMRequirements.problems(appleSilicon: true, helperAvailable: true, freeDisk: 500 * gib, downloadBytes: 0,
                                               hostMemory: small, machineMemoryGB: one), [], "a new machine does not fit an 8 GB Mac")
        XCTAssertFalse(VMRequirements.isMemoryTight(hostMemory: small, runningGB: [one]))
        XCTAssertTrue(VMRequirements.isMemoryTight(hostMemory: small, runningGB: [one, one]))
        XCTAssertEqual(VMRequirements.memoryLeft(hostMemory: small, runningGB: [one, one]), 0)
        XCTAssertTrue(VMRequirements.isMemoryTight(hostMemory: small, runningGB: [3, 3]))
        let medium = 16 * gib
        let two = VMRequirements.recommendedMemoryGB(hostMemory: medium)
        XCTAssertFalse(VMRequirements.isMemoryTight(hostMemory: medium, runningGB: [two, two]))
        XCTAssertTrue(VMRequirements.isMemoryTight(hostMemory: medium, runningGB: [8, 8]))
        XCTAssertFalse(VMRequirements.isMemoryTight(hostMemory: medium, runningGB: []))
    }
}

final class VMGuestSettingsTests: XCTestCase {
    func testDirectMachineAcceptsSystemTimeZoneOrKeepsGuestClock() throws {
        for (raw, expected) in [("Europe/Moscow", "Europe/Moscow"), ("GMT+03:00", "Etc/GMT-3"),
                                ("GMT-0500", "Etc/GMT+5"), ("GMT+05:30", nil), ("unknown zone", nil),
                                ("../../etc/localtime", nil)] {
            let resolved = VMGuestSettings.automaticTimeZone(raw)
            XCTAssertEqual(resolved, expected)
            var list = VMProfiles()
            try list.save(VMProfile(name: "Direct", timeZoneIdentifier: resolved))
            XCTAssertEqual(VMGuestSettings(profile: list.profiles[0]).timeZone, expected)
        }
    }

    func testTheGuestIsGivenOnlyWhatItMayBeGiven() {
        let settings = VMGuestSettings(timeZone: "Europe/Berlin", language: "de-DE", hostName: "MacBook Air; rm -rf /", startURL: nil)
        XCTAssertEqual(settings.hostName, "MacBookAirrm-rf")
        let lines = settings.text.split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(lines.dropFirst()), ["LUMEN_TIMEZONE=Europe/Berlin", "LUMEN_LANGUAGE=de-DE", "LUMEN_LOCALE=de_DE", "LUMEN_HOSTNAME=MacBookAirrm-rf",
                                                  "LUMEN_OPEN_SAFARI=1", "LUMEN_WALLPAPER=0"])
        XCTAssertTrue(lines[0].hasPrefix("LUMEN_REVISION="))

        // Nothing a shell reads as more than text gets through.
        for bad in ["Europe/Berlin; reboot", "../../etc/passwd", "Europe//Berlin", "/Europe/Berlin", "$(id)", "Europe/Nowhere"] {
            XCTAssertNil(VMGuestSettings(timeZone: bad, language: nil, hostName: "Mac", startURL: nil).timeZone, bad)
        }
        for bad in ["javascript:alert(1)", "https://", "ftp://a.example/", "a.example/path", ""] {
            XCTAssertNil(VMGuestSettings.startURL(bad), bad)
        }
        // An address with such characters is either refused or written with them percent-encoded
        // (the system's URL parser differs between versions): never passed on as they are.
        let dangerous = CharacterSet(charactersIn: " \t\r\n\"'`$;|<>(){}!*\u{5C}")
        for odd in ["https://a.example/$(id)", "https://a.example/`id`", "https://a.example/;reboot", "https://a.example/a b?q=\"x\"",
                    "https://a.example/\nLUMEN_HOSTNAME=x", "https://a.example/\u{5C}x"] {
            if let written = VMGuestSettings.startURL(odd) {
                XCTAssertTrue(written.unicodeScalars.allSatisfy { !dangerous.contains($0) }, "\(odd) → \(written)")
                XCTAssertFalse(written.contains("\n"))
            }
        }
        XCTAssertEqual(VMGuestSettings.startURL(" https://example.com/path?q=a%20b&x=1#top "), "https://example.com/path?q=a%20b&x=1#top")
        XCTAssertNil(VMGuestSettings(timeZone: nil, language: "de_DE; id", hostName: "Mac", startURL: nil).language)
        XCTAssertEqual(VMGuestSettings.hostName("---"), "Mac")
    }

    func testTheRevisionChangesWithTheSettingsAndOnlyThen() {
        let a = VMGuestSettings(timeZone: "Europe/Berlin", language: "de-DE", hostName: "Mac", startURL: nil)
        let same = VMGuestSettings(timeZone: "Europe/Berlin", language: "de-DE", hostName: "Mac", startURL: nil)
        let other = VMGuestSettings(timeZone: "Europe/Paris", language: "de-DE", hostName: "Mac", startURL: nil)
        XCTAssertEqual(a.revision, same.revision)
        XCTAssertNotEqual(a.revision, other.revision)
        XCTAssertEqual(VMGuestSettings.locale(for: "zh-Hant-TW"), "zh_TW")
        XCTAssertEqual(VMGuestSettings.locale(for: "en"), "en")
        XCTAssertEqual(VMGuestSettings(profile: VMProfile(name: "A", displayID: "imac-24")).hostName, "iMac")
    }

    func testWhatTheGuestWroteBackIsReadAsTextOnly() {
        let status = VMGuestStatus(text: """
            LUMEN_TOOLS_VERSION=1
            LUMEN_MACOS_VERSION=26.1
            LUMEN_MACOS_BUILD=25B78
            LUMEN_SAFARI_VERSION=26.1
            LUMEN_APPLIED_REVISION=abc123
            LUMEN_SETUP_DONE=1
            SOMETHING_ELSE=ignored
            LUMEN_BAD=\u{1B}[31mred
            """)
        XCTAssertEqual(status.toolsVersion, 1)
        XCTAssertEqual(status.systemVersion, "26.1")
        XCTAssertEqual(status.systemBuild, "25B78")
        XCTAssertEqual(status.safariVersion, "26.1")
        XCTAssertEqual(status.appliedRevision, "abc123")
        XCTAssertTrue(status.setupDone)
        XCTAssertFalse(VMGuestStatus(text: "garbage\n=\n").setupDone)
        // Lumen's desktop picture: what came of it, and the system's words for a failure.
        XCTAssertNil(status.wallpaperState)
        XCTAssertFalse(status.wallpaperFailed)
        let failed = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=4\nLUMEN_WALLPAPER_STATE=failed\nLUMEN_WALLPAPER_NOTE=execution error: (-2700)\nLUMEN_SETUP_DONE=1\n")
        XCTAssertTrue(failed.wallpaperFailed)
        XCTAssertEqual(failed.wallpaperNote, "execution error: (-2700)")
        XCTAssertFalse(VMGuestStatus(text: "LUMEN_WALLPAPER_STATE=set\n").wallpaperFailed)
    }

    func testTheKeyboardGoesWithTheLanguageWhereItIsKnownForCertain() throws {
        func auto(_ language: String?) -> [VMKeyboardLayout] {
            VMKeyboardLayout.layouts(setting: VMKeyboardLayout.automatic, language: language)
        }
        XCTAssertEqual(auto("en-US"), [.us])
        XCTAssertEqual(auto("en-CA"), [.us])
        XCTAssertEqual(auto("en-GB"), [.british])
        XCTAssertEqual(auto("de-DE"), [.german])
        XCTAssertEqual(auto("de-AT"), [.german])
        XCTAssertEqual(auto("fr-FR"), [.french])
        XCTAssertEqual(auto("es-ES"), [.spanish])
        XCTAssertEqual(auto("ru-RU"), [.russian, .abc])
        // A country whose own layout is not known here for certain: the plain Latin one.
        XCTAssertEqual(auto("de-CH"), [.abc])
        XCTAssertEqual(auto("fr-CA"), [.abc])
        XCTAssertEqual(auto("es-MX"), [.abc])
        XCTAssertEqual(auto("pt-BR"), [.abc])
        XCTAssertEqual(auto("it-IT"), [.abc])
        // Another script, or no language: the machine's own are left.
        XCTAssertEqual(auto("ja-JP"), [])
        XCTAssertEqual(auto("zh-Hant-TW"), [])
        XCTAssertEqual(auto(nil), [])
        // The person's own choice, whatever the language; none at all leaves the base's.
        XCTAssertEqual(VMKeyboardLayout.layouts(setting: "german", language: "en-US"), [.german])
        XCTAssertEqual(VMKeyboardLayout.layouts(setting: "russian", language: "en-US"), [.russian, .abc])
        XCTAssertEqual(VMKeyboardLayout.layouts(setting: nil, language: "en-US"), [])
        XCTAssertEqual(VMKeyboardLayout.layouts(setting: "klingon", language: "en-US"), [])

        XCTAssertNoThrow(try VMProfile(name: "A", keyboard: "auto").validate())
        XCTAssertNoThrow(try VMProfile(name: "A", keyboard: "british").validate())
        XCTAssertThrowsError(try VMProfile(name: "A", keyboard: "klingon").validate())
        // A list from before this setting: the base's layouts, as a machine had them.
        let old = try JSONEncoder().encode(VMProfile(name: "A"))
        XCTAssertNil(try JSONDecoder().decode(VMProfile.self, from: old).keyboard)
        let kept = try JSONDecoder().decode(VMProfile.self, from: JSONEncoder().encode(VMProfile(name: "A", keyboard: "auto")))
        XCTAssertEqual(kept.keyboard, "auto")
        // The language a proxy brings is the one the layout goes with.
        let followed = VMGuestSettings(profile: VMProfile(name: "A", language: "en-US", keyboard: "auto"))
        XCTAssertEqual(followed.keyboard, [.us])
        XCTAssertNotEqual(followed.revision, VMGuestSettings(profile: VMProfile(name: "A", language: "en-US")).revision)
    }

    func testWhatTheSystemHasIsComparedOnlyOnceTheseSettingsAreApplied() {
        let settings = VMGuestSettings(timeZone: "America/New_York", language: "en-US", hostName: "Mac", startURL: nil)
        func status(tools: Int = 10, revision: String? = nil, zone: String = "America/New_York", language: String = "en-US",
                    locale: String = "en_US") -> VMGuestStatus {
            VMGuestStatus(text: """
                LUMEN_TOOLS_VERSION=\(tools)
                LUMEN_APPLIED_REVISION=\(revision ?? settings.revision)
                LUMEN_TIMEZONE_NOW=\(zone)
                LUMEN_LANGUAGE_NOW=\(language)
                LUMEN_LOCALE_NOW=\(locale)
                """)
        }
        XCTAssertEqual(status().differences(from: settings), [])
        XCTAssertEqual(status(language: "EN-us", locale: "en_US@currency=USD").differences(from: settings), [])
        XCTAssertEqual(status(zone: "Europe/Moscow").differences(from: settings),
                       [VMGuestStatus.Difference(what: .timeZone, asked: "America/New_York", has: "Europe/Moscow")])
        XCTAssertEqual(status(language: "ru-RU", locale: "ru_RU").differences(from: settings).map(\.what), [.language, .locale])
        // Settings the script has not applied yet, or a script that does not look: nothing is said.
        XCTAssertEqual(status(revision: "other", zone: "Europe/Moscow").differences(from: settings), [])
        XCTAssertEqual(status(tools: 9, zone: "Europe/Moscow").differences(from: settings), [])
        // What a profile does not set is not compared.
        let plain = VMGuestSettings(timeZone: nil, language: nil, hostName: "Mac", startURL: nil)
        XCTAssertEqual(VMGuestStatus(text: "LUMEN_TOOLS_VERSION=10\nLUMEN_APPLIED_REVISION=\(plain.revision)\nLUMEN_TIMEZONE_NOW=Europe/Moscow\n")
            .differences(from: plain), [])
        XCTAssertTrue(VMGuestStatus(text: "LUMEN_KEYBOARD_STATE=next\n").keyboardFromNextStart)
        XCTAssertFalse(VMGuestStatus(text: "LUMEN_KEYBOARD_STATE=set\n").keyboardFromNextStart)
    }

    /// A layout or browser mode's menu bar written at a start waits for the next one — which a
    /// machine with instant wake, woken rather than started, never has until it is shut down.
    func testWhatWaitsForTheNextStartIsSaidAndIsOfTheMacOSThatWroteIt() {
        let keyboard = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=12\nLUMEN_KEYBOARD_STATE=next\n")
        let menuBar = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=12\nLUMEN_KEYBOARD_STATE=set\nLUMEN_MENU_BAR_STATE=next\n")
        XCTAssertTrue(keyboard.waitsForTheNextStart)
        XCTAssertFalse(keyboard.menuBarFromNextStart)
        XCTAssertTrue(menuBar.menuBarFromNextStart)
        XCTAssertTrue(menuBar.waitsForTheNextStart)
        XCTAssertFalse(VMGuestStatus(text: "LUMEN_TOOLS_VERSION=12\nLUMEN_KEYBOARD_STATE=set\n").waitsForTheNextStart)
        XCTAssertFalse(VMGuestStatus(text: "LUMEN_TOOLS_VERSION=11\n").waitsForTheNextStart)

        // Woken (no start of a new macOS): what the file says is the running macOS's own, however old.
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(keyboard.asOf(start: nil, written: start.addingTimeInterval(-86_400)), keyboard)
        XCTAssertEqual(menuBar.asOf(start: nil, written: nil), menuBar)
        // Written since the machine's macOS started anew: its own.
        XCTAssertTrue(keyboard.asOf(start: start, written: start.addingTimeInterval(60)).waitsForTheNextStart)
        XCTAssertTrue(menuBar.asOf(start: start, written: start).waitsForTheNextStart)
        // Written before it, or when is not known: that start was the next one, and what waited for
        // it is in use — the rest of what the file says stays.
        let before = keyboard.asOf(start: start, written: start.addingTimeInterval(-1))
        XCTAssertFalse(before.waitsForTheNextStart)
        XCTAssertNil(before.keyboardState)
        XCTAssertEqual(before.toolsVersion, 12)
        XCTAssertFalse(menuBar.asOf(start: start, written: nil).waitsForTheNextStart)
        XCTAssertNil(menuBar.asOf(start: start, written: nil).menuBarState)
    }
}

final class VMLibraryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-vmlib-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testTheSetupsStateIsReadFromWhatIsOnDisk() throws {
        let library = VMLibrary(vaultDirectory: root)
        XCTAssertEqual(library.root.lastPathComponent, "VirtualMachines")
        XCTAssertEqual(library.setupState(), .none)

        let image = VMRestoreImage(url: URL(string: "https://updates.example/UniversalMac.ipsw")!, version: "26.1", build: "25B78")
        try library.saveDownloadState(VMDownloadState(image: image, expectedLength: 1000, validator: "\"etag\""))
        try Data(repeating: 1, count: 400).write(to: library.partialRestoreImageURL)
        XCTAssertEqual(library.setupState(), .downloading(have: 400, of: 1000))

        try FileManager.default.moveItem(at: library.partialRestoreImageURL, to: library.restoreImageURL)
        XCTAssertEqual(library.setupState(), .downloaded)

        // Installed: every file of the base, and what is known of it.
        try FileManager.default.createDirectory(at: library.baseDirectory, withIntermediateDirectories: true)
        let installed = VMBaseInfo(stage: .installed, version: "26.1", build: "25B78", installedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try library.saveBaseInfo(installed)
        XCTAssertEqual(library.setupState(), .downloaded, "the base's files are not all there yet")
        for url in [library.base.disk, library.base.auxiliaryStorage, library.base.hardwareModel, library.base.machineIdentifier] {
            try Data([1]).write(to: url)
        }
        XCTAssertEqual(library.setupState(), .needsGuestSetup(installed))
        var ready = installed
        ready.stage = .ready
        ready.toolsVersion = VMGuestTools.version
        try library.saveBaseInfo(ready)
        XCTAssertEqual(library.setupState(), .ready(ready))

        let id = UUID()
        XCTAssertEqual(library.machine(for: id).disk.path, library.machinesDirectory.appendingPathComponent(id.uuidString).appendingPathComponent("disk.img").path)
        XCTAssertFalse(library.machine(for: id).isComplete)
        XCTAssertEqual(library.machine(for: id).settings.lastPathComponent, VMGuestSettings.fileName)
        XCTAssertGreaterThanOrEqual(VMLibrary.allocatedSize(of: library.baseDirectory), 4)
    }
}

final class VMDownloadTests: XCTestCase {
    private let image = VMRestoreImage(url: URL(string: "https://updates.example/UniversalMac.ipsw")!, version: "26.1", build: "25B78")

    func testADownloadGoesOnWhereItStoppedOnlyWhenTheFileIsKnownToBeTheSame() {
        XCTAssertEqual(VMDownload.request(state: nil, image: image, have: 0), .whole)
        let state = VMDownloadState(image: image, expectedLength: 1000, validator: "\"abc\"")
        XCTAssertEqual(VMDownload.request(state: state, image: image, have: 0), .whole)
        XCTAssertEqual(VMDownload.request(state: state, image: image, have: 400), .rest(from: 400, ifRange: "\"abc\""))
        XCTAssertEqual(VMDownload.request(state: state, image: image, have: 1000), .nothing)
        XCTAssertEqual(VMDownload.request(state: state, image: image, have: 1200), .whole, "longer than the file: not this file")
        var newer = image
        newer.build = "25C10"
        XCTAssertEqual(VMDownload.request(state: state, image: newer, have: 400), .whole, "another macOS since")
        XCTAssertEqual(VMDownload.request(state: VMDownloadState(image: image, expectedLength: 1000), image: image, have: 400), .whole,
                       "nothing tells a changed file: from the start")
        XCTAssertEqual(VMDownload.headers(for: .rest(from: 400, ifRange: "\"abc\"")), ["Range": "bytes=400-", "If-Range": "\"abc\""])
        XCTAssertEqual(VMDownload.headers(for: .whole), [:])
        XCTAssertTrue(image.isFetchable)
        XCTAssertFalse(VMRestoreImage(url: URL(string: "http://updates.example/x.ipsw")!, version: "1", build: "1").isFetchable)
    }

    func testAnAnswerIsAppendedRestartedOrRefused() {
        let rest = VMDownload.Request.rest(from: 400, ifRange: "\"abc\"")
        XCTAssertEqual(VMDownload.answer(to: rest, status: 206, contentRange: "bytes 400-999/1000", contentLength: 600), .append(total: 1000))
        XCTAssertEqual(VMDownload.answer(to: rest, status: 206, contentRange: "bytes 400-999/*", contentLength: 600), .append(total: nil))
        XCTAssertEqual(VMDownload.answer(to: rest, status: 206, contentRange: "bytes 0-999/1000", contentLength: 1000), .refused(status: 206),
                       "not the part that was asked for")
        XCTAssertEqual(VMDownload.answer(to: rest, status: 200, contentRange: nil, contentLength: 1000), .restart(total: 1000),
                       "the file changed (If-Range): the whole of it comes")
        XCTAssertEqual(VMDownload.answer(to: .whole, status: 200, contentRange: nil, contentLength: 1000), .restart(total: 1000))
        XCTAssertEqual(VMDownload.answer(to: .whole, status: 403, contentRange: nil, contentLength: nil), .refused(status: 403))
        XCTAssertEqual(VMDownload.validator(etag: "\"abc\"", lastModified: "Tue, 01 Jan 2030 00:00:00 GMT"), "\"abc\"")
        XCTAssertEqual(VMDownload.validator(etag: "W/\"weak\"", lastModified: "Tue, 01 Jan 2030 00:00:00 GMT"), "Tue, 01 Jan 2030 00:00:00 GMT")
        XCTAssertNil(VMDownload.validator(etag: nil, lastModified: nil))
    }
}

final class VMHelperProtocolTests: XCTestCase {
    func testARequestAndAnEventAreOneLineEach() throws {
        let profile = VMProfile(name: "Shop DE", proxy: ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "u", password: "p"),
                                displayID: "macbook-pro-14", memoryGB: 6, macAddress: "02:11:22:33:44:55")
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        let request = VMHelperRequest.run(profile: profile, library: library, hostCores: 10, texts: ["stop": "Stop"])
        XCTAssertEqual(request.network, .proxy)
        XCTAssertEqual(request.cores, 8)
        XCTAssertEqual(request.memoryBytes, 6 << 30)
        XCTAssertEqual(request.display.pixelsWide, 3024)
        XCTAssertEqual(request.machineDirectory, "/tmp/lib/machines/\(profile.id.uuidString)")
        XCTAssertEqual(request.blockedHosts, [])
        let line = try request.line()
        XCTAssertFalse(line.contains("\n"))
        XCTAssertEqual(try VMHelperRequest.parse(line), request)
        XCTAssertEqual(VMHelperRequest.run(profile: VMProfile(name: "Direct"), library: library, hostCores: 8, texts: [:]).network, .direct)
        // The base's first-run setup: no network card at all — and never a profile's machine.
        // A file the person has, asked of the helper before it is copied.
        let inspect = VMHelperRequest(mode: .inspect, restoreImagePath: "/Users/a/Downloads/UniversalMac.ipsw")
        XCTAssertEqual(try VMHelperRequest.parse(try inspect.line()), inspect)
        XCTAssertTrue(try inspect.line().contains(#""mode":"inspect""#))
        let offline = VMHelperRequest(mode: .run, machineDirectory: "/tmp/lib/base", network: .absent)
        XCTAssertEqual(try VMHelperRequest.parse(try offline.line()).network, .absent)
        XCTAssertTrue(try offline.line().contains(#""network":"absent""#))

        let event = VMHelperEvent(kind: .traffic, bytesUp: 10, bytesDown: 2000, connections: 3)
        XCTAssertEqual(VMHelperEvent.parse(event.line()), event)
        XCTAssertNil(VMHelperEvent.parse(event.line())?.trouble)
        // A machine without a proxy whose connections are not being made says why, as a kind.
        let troubled = VMHelperEvent(kind: .traffic, bytesUp: 0, bytesDown: 0, connections: 0,
                                     trouble: VMNetworkTrouble.proxyUnreachable.rawValue, viaSystemProxy: false)
        XCTAssertEqual(VMHelperEvent.parse(troubled.line()), troubled)
        XCTAssertEqual(VMHelperEvent.parse(troubled.line())?.trouble.flatMap(VMNetworkTrouble.init(rawValue:)), .proxyUnreachable)
        XCTAssertNil(VMNetworkTrouble(rawValue: "a kind of a later helper"))
        // The connector's kinds, word for word (it is not linked here): a configuration file is one.
        let ownProxyKinds: [VMNetworkTrouble] = [.ownProxyUnreachable, .ownProxyLogin, .ownProxyNotUnderstood]
        XCTAssertEqual(VMNetworkTrouble.allCases.filter { !ownProxyKinds.contains($0) }.map(\.rawValue),
                       ["nameNotFound", "notPublic", "unreachable", "proxyUnreachable", "proxyRefused", "proxyConfigurationFile"])
        // The machine's own proxy's kinds are the app's words for the helper's counters, not the connector's.
        XCTAssertEqual(ownProxyKinds.map(\.rawValue), ["ownProxyUnreachable", "ownProxyLogin", "ownProxyNotUnderstood"])
        XCTAssertGreaterThan(VMNetworkTrouble.failuresBeforeSaying, 1, "one dead address of a page is not a machine without internet")
        XCTAssertNil(VMHelperEvent.parse("2026-11-13 12:00:00.000 LumenVM[1:2] a line of the system's own"))
        XCTAssertNil(VMHelperEvent.parse(#"{"kind":"something-new"}"#), "an event of a later helper is not this version's")
    }

    /// A machine's UDP (HTTP/3, WebRTC) goes out only where the check before its start found the
    /// proxy carries it — from the address its pages leave from — and never around the proxy.
    func testAMachinesUDPGoesOutOnlyWhereTheCheckFoundAWayAndNeverAroundTheProxy() throws {
        let socks = ProxySettings(kind: .socks5, host: "de.example", port: 1080, username: "u", password: "p")
        let http = ProxySettings(kind: .httpConnect, host: "de.example", port: 8080)
        let https = ProxySettings(kind: .httpConnect, host: "de.example", port: 8443, tlsToProxy: true)
        func check(_ udp: ProxyUDPSupport?, alive: Bool = true) -> ProxyCheckResult {
            var result = alive ? ProxyCheckResult.alive(location: nil, latency: 0.1) : ProxyCheckResult.dead(.noAnswer)
            result.udp = udp
            return result
        }
        XCTAssertEqual(VMUDPRoute.forProxy(socks, check: check(.supported)), .throughProxy)
        XCTAssertEqual(VMUDPRoute.forProxy(socks, check: check(.unsupported)), .notCarried)
        XCTAssertEqual(VMUDPRoute.forProxy(socks, check: check(.elsewhere)), .elsewhere)
        // What cannot be told keeps UDP off.
        for unknown: ProxyUDPSupport? in [.exitUnknown, .unknown, nil] {
            XCTAssertEqual(VMUDPRoute.forProxy(socks, check: check(unknown)), .unknown)
        }
        XCTAssertEqual(VMUDPRoute.forProxy(socks, check: check(.supported, alive: false)), .unknown)
        XCTAssertEqual(VMUDPRoute.forProxy(socks, check: nil), .unknown)
        // An HTTP proxy carries TCP only, whatever a check says.
        XCTAssertEqual(VMUDPRoute.forProxy(http, check: check(.supported)), .httpProxy)
        XCTAssertEqual(VMUDPRoute.forProxy(https, check: check(.supported)), .httpProxy)
        XCTAssertEqual(VMUDPRoute.expected(for: nil, check: nil), .direct)
        XCTAssertEqual(VMUDPRoute.expected(for: socks, check: check(.supported)), .throughProxy)
        XCTAssertEqual(VMUDPRoute.allCases.filter(\.carriesUDP), [.throughProxy, .direct])

        // The request carries it — only the way the machine's network goes.
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        let proxied = VMProfile(name: "A", proxy: socks)
        let direct = VMProfile(name: "B")
        func relays(_ profile: VMProfile, _ udp: VMUDPRoute?) -> Bool? {
            VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:], udp: udp).relaysUDP
        }
        XCTAssertNil(relays(proxied, nil), "off unless decided")
        XCTAssertEqual(relays(proxied, .throughProxy), true)
        for off: VMUDPRoute in [.httpProxy, .notCarried, .elsewhere, .unknown] { XCTAssertNil(relays(proxied, off), off.rawValue) }
        XCTAssertNil(relays(proxied, .direct), "never this Mac's own UDP for a machine with a proxy")
        XCTAssertEqual(relays(direct, .direct), true)
        XCTAssertNil(relays(direct, .throughProxy))
        let request = VMHelperRequest.run(profile: proxied, library: library, hostCores: 8, texts: [:], udp: .throughProxy)
        XCTAssertEqual(try VMHelperRequest.parse(try request.line()), request)
        XCTAssertTrue(try request.line().contains(#""relaysUDP":true"#))
        // Not a part of what a saved state goes with: the network is made anew at each start.
        XCTAssertEqual(request.stateStamp, VMHelperRequest.run(profile: proxied, library: library, hostCores: 8, texts: [:]).stateStamp)
        // A request without it (an app before this) is a machine without UDP.
        let before = VMHelperRequest.run(profile: proxied, library: library, hostCores: 8, texts: [:])
        XCTAssertFalse(try before.line().contains("relaysUDP"))
        XCTAssertNil(try VMHelperRequest.parse(try before.line()).relaysUDP)
    }
}

/// What a machine may be told about itself beyond where it is: its processors, its sound, its
/// system's look, its name.
final class VMMachineSettingsTests: XCTestCase {
    /// A name to block is kept as the network takes it, and nothing but a host's name is one.
    func testANameToBlockIsAHostsName() {
        XCTAssertEqual(VMProfile.blockedHost(" Ads.Example.COM "), "ads.example.com")
        XCTAssertEqual(VMProfile.blockedHost("*.tracker.example.net"), "tracker.example.net")
        XCTAssertEqual(VMProfile.blockedHost(".example.org."), "example.org")
        XCTAssertEqual(VMProfile.blockedHost("xn--80ak6aa92e.com"), "xn--80ak6aa92e.com")
        for bad in ["", "com", "localhost", "https://example.com", "example.com/path", "a b.example.com", "-a.example.com",
                    "a-.example.com", "exa$mple.com", "1.2.3.4", "пример.рф", "a..example.com",
                    String(repeating: "a", count: 64) + ".example.com"] {
            XCTAssertNil(VMProfile.blockedHost(bad), bad)
        }
    }

    /// The machine's own names to block go to its network, and its window's
    /// full screen to the helper.
    func testAMachinesOwnBlockedNamesAndFullScreenReachTheHelper() throws {
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        let plain = VMHelperRequest.run(profile: VMProfile(name: "A"), library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(plain.blockedHosts, [])
        XCTAssertNil(plain.fullScreen)
        let request = VMHelperRequest.run(profile: VMProfile(name: "A", blockedHosts: ["ads.example.com", "t.example.net"], startsFullScreen: true),
                                          library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(request.blockedHosts, ["ads.example.com", "t.example.net"])
        XCTAssertEqual(request.fullScreen, true)
        XCTAssertEqual(try VMHelperRequest.parse(try request.line()), request)
    }

    func testSavedProfileCanReachUpdateServersThroughItsConfiguredRoute() throws {
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        let old = Data(#"{"id":"B5A04ED2-63DA-4D4E-A35B-86AD57B5AD31","name":"Existing"}"#.utf8)
        var profile = try JSONDecoder().decode(VMProfile.self, from: old)
        profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example", port: 1080)
        let request = VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(request.network, .proxy)
        XCTAssertEqual(request.proxy, profile.proxy)
        XCTAssertTrue(request.blockedHosts.isEmpty)

        profile.blockedHosts = ["swscan.apple.com"]
        let restricted = VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:])
        XCTAssertEqual(restricted.blockedHosts, ["swscan.apple.com"])
    }

    func testTheMemoryAMacIsOfferedAndAMacBooksScrollBars() {
        let gigabyte = VMRequirements.gibibyte
        XCTAssertEqual(VMRequirements.memoryChoices(hostMemory: 8 * gigabyte), [3, 4, 6, 8])
        XCTAssertEqual(VMRequirements.memoryChoices(hostMemory: 16 * gigabyte), [3, 4, 6, 8])
        XCTAssertEqual(VMRequirements.memoryChoices(hostMemory: 24 * gigabyte), [3, 4, 6, 8, 12, 16])
        XCTAssertEqual(VMRequirements.memoryChoices(hostMemory: 20 * gigabyte), [3, 4, 6, 8, 12])
        XCTAssertNoThrow(try VMProfile(name: "A", memoryGB: 16).validate())
        XCTAssertThrowsError(try VMProfile(name: "A", memoryGB: 32).validate())
        // A MacBook has a trackpad: its bars show while scrolling. A desktop Mac's are the system's.
        XCTAssertEqual(VMScrollBars.standard(for: VMDisplay.preset("macbook-air-13")), .whenScrolling)
        XCTAssertEqual(VMScrollBars.standard(for: VMDisplay.preset("macbook-pro-16-more")), .whenScrolling)
        XCTAssertNil(VMScrollBars.standard(for: VMDisplay.preset("imac-24")))
        XCTAssertNil(VMScrollBars.standard(for: VMDisplay.preset("external-4k")))
        XCTAssertEqual(VMDockSize.allCases.map(\.tileSize), [36, 52, 72])
        XCTAssertEqual(VMScrollBars.allCases.map(\.systemName), ["Automatic", "WhenScrolling", "Always"])
    }

    /// The region of the formats, the clock, the week, the Dock, the scroll bars and the pages, as
    /// the guest is given them.
    func testTheSystemsHabitsAsTheGuestIsGivenThem() {
        var profile = VMProfile(name: "A", language: "en-US", localeFollowsProxy: false, startURL: "https://a.example/",
                                regionCode: "de", hourCycle: "24", firstWeekday: 2, dockPosition: "right", dockAutohide: false,
                                dockSize: "medium", scrollBars: "always",
                                moreStartURLs: ["https://b.example/", "nonsense", "https://c.example/"])
        let lines = Set(VMGuestSettings(profile: profile).text.split(separator: "\n").map(String.init))
        XCTAssertTrue(lines.contains("LUMEN_LANGUAGE=en-US"))
        XCTAssertTrue(lines.contains("LUMEN_LOCALE=en_DE"), "\(lines)")
        XCTAssertTrue(lines.contains("LUMEN_HOURS=24"))
        XCTAssertTrue(lines.contains("LUMEN_FIRST_WEEKDAY=2"))
        XCTAssertTrue(lines.contains("LUMEN_DOCK_POSITION=right"))
        XCTAssertTrue(lines.contains("LUMEN_DOCK_AUTOHIDE=0"))
        XCTAssertTrue(lines.contains("LUMEN_DOCK_SIZE=52"))
        XCTAssertTrue(lines.contains("LUMEN_SCROLLBARS=Always"))
        XCTAssertTrue(lines.contains("LUMEN_START_URL=https://a.example/"))
        // What is not a page's address is left out, and the rest keep their order.
        XCTAssertTrue(lines.contains("LUMEN_START_URL_2=https://b.example/"))
        XCTAssertTrue(lines.contains("LUMEN_START_URL_3=https://c.example/"))
        XCTAssertFalse(lines.contains { $0.hasPrefix("LUMEN_START_URL_4") })

        // Where the language follows a proxy, the region is the one found with it.
        profile.localeFollowsProxy = true
        profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example", port: 1080)
        XCTAssertTrue(VMGuestSettings(profile: profile).text.contains("LUMEN_LOCALE=en_US\n"))
        // Without a first page there are no pages after it.
        XCTAssertFalse(VMGuestSettings(profile: VMProfile(name: "A", moreStartURLs: ["https://b.example/"])).text.contains("LUMEN_START_URL"))
        // Nothing set: nothing said — the guest leaves each as it is.
        let plain = VMGuestSettings(profile: VMProfile(name: "A")).text
        for key in ["LUMEN_HOURS", "LUMEN_FIRST_WEEKDAY", "LUMEN_DOCK", "LUMEN_SCROLLBARS"] {
            XCTAssertFalse(plain.contains(key), key)
        }
        // And each is a new revision.
        XCTAssertNotEqual(VMGuestSettings(profile: VMProfile(name: "A", hourCycle: "12")).revision, VMGuestSettings(profile: VMProfile(name: "A")).revision)
        XCTAssertEqual(VMGuestSettings.locale(for: "zh-Hant-TW", region: "HK"), "zh_HK")
        XCTAssertEqual(VMGuestSettings.locale(for: "en", region: nil), "en")
    }

    func testAListFromBeforeTheseSettingsReadsAsAMachineWasThen() throws {
        let old = #"{"format":1,"profiles":[{"id":"6F1C2E8A-0B0D-4C36-9C2A-7E7C0A1B2C3D","name":"Old","displayID":"macbook-air-13","memoryGB":4,"macAddress":"02:11:22:33:44:55"}]}"#
        let list = try JSONCoding.decoder.decode(VMProfiles.self, from: Data(old.utf8))
        let profile = try XCTUnwrap(list.profiles.first)
        XCTAssertNil(profile.cores)
        XCTAssertTrue(profile.soundEnabled)
        XCTAssertNil(profile.appearance)
        XCTAssertNil(profile.accent)
        XCTAssertNil(profile.computerName)
        XCTAssertTrue(profile.opensSafari)
        XCTAssertNil(profile.colorIndex)
        XCTAssertTrue(profile.lumenWallpaper)
        XCTAssertNil(profile.regionCode)
        XCTAssertNil(profile.hourCycle)
        XCTAssertNil(profile.firstWeekday)
        XCTAssertNil(profile.dockPosition)
        XCTAssertNil(profile.dockAutohide)
        XCTAssertNil(profile.dockSize)
        XCTAssertNil(profile.scrollBars)
        XCTAssertEqual(profile.moreStartURLs, [])
        XCTAssertEqual(profile.blockedHosts, [])
        XCTAssertFalse(profile.startsFullScreen)
        XCTAssertFalse(profile.sleepsScreenWhenHidden)
        XCTAssertNoThrow(try profile.validate())
        // And what is set is kept through a save.
        var changed = profile
        changed.cores = 4
        changed.soundEnabled = false
        changed.appearance = VMAppearance.dark.rawValue
        changed.accent = VMAccent.green.rawValue
        changed.computerName = "Anna's MacBook Air"
        changed.opensSafari = false
        changed.colorIndex = 3
        changed.lumenWallpaper = false
        changed.regionCode = "DE"
        changed.hourCycle = "24"
        changed.firstWeekday = 2
        changed.dockPosition = "left"
        changed.dockAutohide = true
        changed.dockSize = "large"
        changed.scrollBars = "whenScrolling"
        changed.startURL = "https://a.example/"
        changed.moreStartURLs = ["https://b.example/"]
        changed.blockedHosts = ["ads.example.com"]
        changed.startsFullScreen = true
        changed.sleepsScreenWhenHidden = true
        XCTAssertNoThrow(try changed.validate())
        changed.notes = "shop"
        let again = try JSONCoding.decoder.decode(VMProfile.self, from: JSONCoding.encoder.encode(changed))
        XCTAssertEqual(again, changed)
    }

    func testWhatIsNotASettingIsRefused() {
        func profile(_ change: (inout VMProfile) -> Void) -> VMProfile {
            var profile = VMProfile(name: "A")
            change(&profile)
            return profile
        }
        // The system's habits, the pages, the names to block, the card's address.
        XCTAssertThrowsError(try profile { $0.regionCode = "DEU" }.validate())
        XCTAssertThrowsError(try profile { $0.regionCode = "D1" }.validate())
        XCTAssertThrowsError(try profile { $0.hourCycle = "25" }.validate())
        XCTAssertThrowsError(try profile { $0.firstWeekday = 0 }.validate())
        XCTAssertThrowsError(try profile { $0.firstWeekday = 8 }.validate())
        XCTAssertThrowsError(try profile { $0.dockPosition = "top" }.validate())
        XCTAssertThrowsError(try profile { $0.dockSize = "huge" }.validate())
        XCTAssertThrowsError(try profile { $0.scrollBars = "never" }.validate())
        XCTAssertThrowsError(try profile { $0.moreStartURLs = ["javascript:alert(1)"] }.validate())
        XCTAssertThrowsError(try profile { $0.moreStartURLs = Array(repeating: "https://a.example/", count: 6) }.validate())
        XCTAssertThrowsError(try profile { $0.blockedHosts = ["Ads.Example.com"] }.validate(), "kept as the network takes it: lower case")
        XCTAssertThrowsError(try profile { $0.blockedHosts = ["not a host"] }.validate())
        XCTAssertThrowsError(try profile { $0.macAddress = "01:00:5e:00:00:01" }.validate(), "a group's address")
        XCTAssertThrowsError(try profile { $0.macAddress = "00:1a:2b:3c:4d:5e" }.validate(), "a maker's address, not a machine's own")
        XCTAssertThrowsError(try profile { $0.macAddress = "02:1a:2b:3c:4d" }.validate())
        XCTAssertNoThrow(try profile { $0.macAddress = "0e:1A:2b:3c:4d:5e" }.validate())
        for _ in 0..<50 { XCTAssertTrue(VMProfile.isMACAddress(VMProfile.randomMACAddress())) }
        XCTAssertNoThrow(try profile { $0.cores = 6 }.validate())
        XCTAssertThrowsError(try profile { $0.cores = 3 }.validate())
        XCTAssertThrowsError(try profile { $0.cores = 64 }.validate())
        XCTAssertThrowsError(try profile { $0.appearance = "sepia" }.validate())
        XCTAssertThrowsError(try profile { $0.accent = "ultraviolet" }.validate())
        XCTAssertThrowsError(try profile { $0.computerName = "x$(reboot)" }.validate())
        XCTAssertThrowsError(try profile { $0.computerName = "Имя" }.validate())
        XCTAssertThrowsError(try profile { $0.notes = String(repeating: "n", count: 2001) }.validate())
    }

    func testTheGuestIsToldTheSystemsLookAndTheComputersName() {
        let settings = VMGuestSettings(profile: VMProfile(name: "A", appearance: "dark", accent: "graphite",
                                                          computerName: "Anna's MacBook Air", opensSafari: false))
        let lines = Set(settings.text.split(separator: "\n").map(String.init))
        XCTAssertTrue(lines.contains("LUMEN_APPEARANCE=dark"))
        // macOS's own number for the colour; multicolour is the absence of one.
        XCTAssertTrue(lines.contains("LUMEN_ACCENT=-1"))
        XCTAssertTrue(lines.contains("LUMEN_COMPUTER_NAME=Anna's MacBook Air"))
        // The host name goes with the computer's name.
        XCTAssertTrue(lines.contains("LUMEN_HOSTNAME=Annas-MacBook-Air"))
        XCTAssertTrue(lines.contains("LUMEN_OPEN_SAFARI=0"))
        let plain = VMGuestSettings(profile: VMProfile(name: "A", accent: "multi")).text
        XCTAssertTrue(plain.contains("LUMEN_ACCENT=multi\n"))
        XCTAssertTrue(plain.contains("LUMEN_OPEN_SAFARI=1\n"))
        // Lumen's desktop picture: a machine has it unless the person says otherwise.
        XCTAssertTrue(plain.contains("LUMEN_WALLPAPER=1\n"))
        XCTAssertTrue(VMGuestSettings(profile: VMProfile(name: "A", lumenWallpaper: false)).text.contains("LUMEN_WALLPAPER=0\n"))
        XCTAssertNotEqual(VMGuestSettings(profile: VMProfile(name: "A", lumenWallpaper: false)).revision,
                          VMGuestSettings(profile: VMProfile(name: "A")).revision)
        XCTAssertFalse(plain.contains("LUMEN_APPEARANCE"))
        XCTAssertFalse(plain.contains("LUMEN_COMPUTER_NAME"))
        // A change of any of them is a new revision: the guest applies it.
        XCTAssertNotEqual(settings.revision, VMGuestSettings(profile: VMProfile(name: "A", appearance: "light", accent: "graphite",
                                                                              computerName: "Anna's MacBook Air", opensSafari: false)).revision)
    }

    func testAComputersNameIsLatinLettersDigitsSpacesHyphensAndApostrophes() {
        XCTAssertEqual(VMGuestSettings.computerName("  Anna's MacBook Air "), "Anna's MacBook Air")
        XCTAssertEqual(VMGuestSettings.computerName("Mac-mini 2"), "Mac-mini 2")
        for refused in ["", "   ", "a\"b", "x`id`", "a;b", "Имя компьютера", "two  spaces", String(repeating: "a", count: 41), "a\nb"] {
            XCTAssertNil(VMGuestSettings.computerName(refused), refused)
        }
    }

    func testANewMachinesAccentIsOneOfMacOSsAndOftenItsDefault() {
        var generator = SeededGenerator(state: 7)
        var seen: [VMAccent: Int] = [:]
        for _ in 0..<2000 { seen[VMAccent.random(using: &generator), default: 0] += 1 }
        XCTAssertEqual(Set(seen.keys), Set(VMAccent.allCases))
        let share = Double(seen[.multicolor] ?? 0) / 2000
        XCTAssertTrue((0.3...0.5).contains(share), "multicolour for \(share) of the machines")
        XCTAssertNil(VMAccent.multicolor.number)
        XCTAssertEqual(Set(VMAccent.allCases.compactMap(\.number)), Set(-1...6))
    }

    func testAMachineMayHaveFewerProcessorsAndNoSound() throws {
        let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))
        let quiet = VMProfile(name: "Quiet", cores: 4, soundEnabled: false)
        let request = VMHelperRequest.run(profile: quiet, library: library, hostCores: 10, texts: [:])
        XCTAssertEqual(request.cores, 4)
        XCTAssertFalse(request.sound)
        XCTAssertEqual(try VMHelperRequest.parse(try request.line()), request)
        // As a Mac has them — and never more than this Mac has.
        XCTAssertEqual(VMHelperRequest.run(profile: VMProfile(name: "Mac"), library: library, hostCores: 10, texts: [:]).cores, 8)
        XCTAssertEqual(VMHelperRequest.run(profile: VMProfile(name: "Mac", cores: 6), library: library, hostCores: 4, texts: [:]).cores, 4)
        XCTAssertTrue(VMHelperRequest.run(profile: VMProfile(name: "Mac"), library: library, hostCores: 8, texts: [:]).sound)
    }

    func testEveryScreenIsOneAMacHas() {
        XCTAssertEqual(Set(VMDisplay.presets.map(\.id)).count, VMDisplay.presets.count)
        for display in VMDisplay.presets {
            XCTAssertTrue((1280...2600).contains(display.pointsWide), display.id)
            XCTAssertTrue([1, 2].contains(display.scale), display.id)
            // What the helper gives the framework: within what a Mac's screens are.
            XCTAssertLessThanOrEqual(display.pixelsWide, 4480, display.id)
        }
        XCTAssertEqual(VMDisplay.preset("no such screen"), VMDisplay.standard)
    }
}

/// The tools the base system's macOS gets (Resources/VMGuest) and the app agree on the two files
/// they pass each other: a key one side writes and the other does not read would be a setting that
/// silently does nothing in every machine.
final class VMGuestToolsTests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/VMGuest", isDirectory: true)

    private func script(_ name: String) throws -> String {
        try String(contentsOf: Self.folder.appendingPathComponent(name), encoding: .utf8)
    }

    func testTheBootScriptReadsEveryKeyTheAppWrites() throws {
        let boot = try script("lumen-guest.sh")
        let profile = VMProfile(name: "A", timeZoneIdentifier: "Europe/Berlin", language: "de-DE", startURL: "https://example.com/",
                                appearance: "dark", accent: "purple", computerName: "Anna's MacBook Air", opensSafari: false,
                                hourCycle: "24", firstWeekday: 2, dockPosition: "left", dockAutohide: true, dockSize: "small",
                                scrollBars: "whenScrolling",
                                moreStartURLs: (2...6).map { "https://example.com/\($0)" })
        let keys = VMGuestSettings(profile: profile).text.split(separator: "\n").compactMap { $0.split(separator: "=").first.map(String.init) }
        XCTAssertEqual(Set(keys), ["LUMEN_REVISION", "LUMEN_TIMEZONE", "LUMEN_LANGUAGE", "LUMEN_LOCALE", "LUMEN_HOSTNAME", "LUMEN_START_URL",
                                   "LUMEN_COMPUTER_NAME", "LUMEN_APPEARANCE", "LUMEN_ACCENT", "LUMEN_OPEN_SAFARI", "LUMEN_WALLPAPER",
                                   "LUMEN_HOURS", "LUMEN_FIRST_WEEKDAY", "LUMEN_DOCK_POSITION", "LUMEN_DOCK_AUTOHIDE", "LUMEN_DOCK_SIZE",
                                   "LUMEN_SCROLLBARS", "LUMEN_START_URL_2", "LUMEN_START_URL_3", "LUMEN_START_URL_4", "LUMEN_START_URL_5",
                                   "LUMEN_START_URL_6"])
        XCTAssertEqual(VMProfile.moreStartURLsLimit, 5, "the boot script reads the pages by name: LUMEN_START_URL_2 … _6")
        for key in keys {
            XCTAssertTrue(boot.contains("value \(key) "), "the boot script does not read \(key)")
        }
        XCTAssertTrue(boot.contains(VMGuestSettings.fileName))
    }

    /// A base whose boot script takes a newer copy of itself needs nothing done to it for a later
    /// version's settings; one from before that (tools 1) has to have its tools installed again.
    func testOnlyABaseFromBeforeTheScriptUpdatedItselfIsToldToInstallAgain() {
        XCTAssertTrue(VMGuestTools.mustBeInstalledAgain(1))
        XCTAssertFalse(VMGuestTools.mustBeInstalledAgain(2))
        XCTAssertFalse(VMGuestTools.mustBeInstalledAgain(VMGuestTools.version))
        XCTAssertFalse(VMGuestTools.mustBeInstalledAgain(nil), "a base that does not say is not nagged")
        XCTAssertGreaterThanOrEqual(VMGuestTools.version, VMGuestTools.updatesItselfFrom)
        XCTAssertEqual(VMGuestSettings.wallpaperFileName, "lumen-wallpaper.png")
    }

    func testToolsUpdatePendingUsesTheRunningGuestsOwnReport() {
        let settings = VMGuestSettings(profile: VMProfile(name: "Test"))
        func status(version: Int, revision: String) -> VMGuestStatus {
            VMGuestStatus(text: "LUMEN_TOOLS_VERSION=\(version)\nLUMEN_READY_REVISION=\(revision)\n")
        }
        let older = status(version: VMGuestTools.version - 1, revision: settings.revision)
        XCTAssertTrue(older.toolsUpdatePending(for: settings))
        let start = Date()
        XCTAssertFalse(older.asOf(start: start, written: start.addingTimeInterval(-1)).toolsUpdatePending(for: settings))
        XCTAssertTrue(older.asOf(start: nil, written: nil).toolsUpdatePending(for: settings))
        XCTAssertFalse(status(version: VMGuestTools.version - 1, revision: "another").toolsUpdatePending(for: settings))
        XCTAssertFalse(status(version: VMGuestTools.version, revision: settings.revision).toolsUpdatePending(for: settings))
        XCTAssertFalse(status(version: VMGuestTools.version + 1, revision: settings.revision).toolsUpdatePending(for: settings))
        XCTAssertFalse(VMGuestStatus(text: "").toolsUpdatePending(for: settings))
    }

    func testTheScriptsWriteTheStatusTheAppReads() throws {
        for name in ["lumen-guest.sh", "install.sh"] {
            let text = try script(name)
            for key in ["LUMEN_TOOLS_VERSION", "LUMEN_MACOS_VERSION", "LUMEN_MACOS_BUILD", "LUMEN_SAFARI_VERSION", "LUMEN_SETUP_DONE"] {
                XCTAssertTrue(text.contains("'\(key)="), "\(name) does not write \(key)")
            }
            XCTAssertTrue(text.contains("TOOLS_VERSION=\(VMGuestTools.version)\n"), "\(name) is not the tools' version the app expects")
            if name == "lumen-guest.sh" {
                // What came of Lumen's desktop picture, and what the system said when nothing did;
                // and what waits for the machine's next start.
                for key in ["LUMEN_WALLPAPER_STATE", "LUMEN_WALLPAPER_NOTE", "LUMEN_KEYBOARD_STATE", "LUMEN_MENU_BAR_STATE",
                            "LUMEN_STAGE", "LUMEN_READY_REVISION", "LUMEN_SCREEN_SLEEP", "LUMEN_SCREEN_SLEEP_NOTE"] {
                    XCTAssertTrue(text.contains("'\(key)="), "\(name) does not write \(key)")
                }
            }
            XCTAssertTrue(text.contains(VMGuestSettings.statusFileName))
        }
        XCTAssertTrue(try script("lumen-guest.sh").contains("'LUMEN_APPLIED_REVISION="))
        // What the scripts write reads back as the app's status.
        let status = VMGuestStatus(text: "LUMEN_TOOLS_VERSION=1\nLUMEN_MACOS_VERSION=26.1\nLUMEN_MACOS_BUILD=25B78\nLUMEN_SAFARI_VERSION=26.1\nLUMEN_APPLIED_REVISION=9f\nLUMEN_SETUP_DONE=1\n")
        XCTAssertEqual(status.toolsVersion, 1)
        XCTAssertEqual(status.systemVersion, "26.1")
        XCTAssertEqual(status.safariVersion, "26.1")
        XCTAssertEqual(status.appliedRevision, "9f")
        XCTAssertTrue(status.setupDone)
    }

    /// The settings file is the app's word to a root process in the guest: it is read as text,
    /// value by value, and never run.
    func testTheBootScriptNeverRunsWhatItReads() throws {
        let boot = try script("lumen-guest.sh")
        for line in boot.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let code = String(line)
            XCTAssertFalse(code.contains("eval "), code)
            XCTAssertFalse(code.contains("source "), code)
            XCTAssertFalse(code.contains(". \"$settings\""), code)
            XCTAssertFalse(code.contains("sh \"$share"), code)
        }
        // And the shutdown request's name is the one the helper writes (Sources/LumenVM/MachineRunner.swift).
        XCTAssertTrue(boot.contains("lumen-shutdown"))
        let runner = try String(contentsOf: Self.folder.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LumenVM/MachineRunner.swift"), encoding: .utf8)
        XCTAssertTrue(runner.contains("\"lumen-shutdown\""))
        // So is the word to put the display to sleep (`VMScreenSleep`), which the helper leaves by its place.
        XCTAssertTrue(boot.contains("\"$share/\(VMGuestSettings.screenSleepFileName)\""))
        XCTAssertTrue(runner.contains("files.screenSleep"))
    }

    func testTheScriptsParse() throws {
        for name in ["lumen-guest.sh", "install.sh", "Install Lumen Tools.command", "update.sh"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", Self.folder.appendingPathComponent(name).path]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(name) does not parse")
        }
        // The daemon's property list names the script where the installer puts it.
        let plist = try script("io.lumenbrowser.guest.plist")
        XCTAssertTrue(plist.contains("/usr/local/lumen/lumen-guest.sh"))
        XCTAssertTrue(try script("install.sh").contains("DEST=/usr/local/lumen\n"))
    }

    /// Both transport paths require the dedicated host-controlled volume.
    func testOnlyTheReadOnlyToolsFolderCanAuthorizeANewerScript() throws {
        let boot = try script("lumen-guest.sh")
        XCTAssertTrue(boot.contains("TOOLS_TAG=\(VMGuestSettings.toolsShareTag)\n"))
        XCTAssertTrue(boot.contains("offered=\"$TOOLS_MOUNT/\(VMGuestSettings.scriptFileName)\""))
        XCTAssertTrue(boot.contains("\"$mount/approved-\" . sha256_hex($data)"))
        XCTAssertTrue(boot.contains("\"$share/lumen-guest.sh\" \"$TOOLS_MOUNT\""))
        XCTAssertLessThanOrEqual(VMGuestSettings.toolsShareTag.utf8.count, 36, "virtio-fs tags are 36 bytes at most")
        // What root keeps for itself is in a folder of root's, not one anyone may write.
        XCTAssertTrue(boot.contains("WALLPAPERS=\"/Library/Application Support/Lumen\"\n"))
        let configuration = try String(contentsOf: Self.folder.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LumenVM/MachineConfiguration.swift"), encoding: .utf8)
        XCTAssertTrue(configuration.contains("VZVirtioFileSystemDeviceConfiguration(tag: VMGuestSettings.toolsShareTag)"))
        XCTAssertTrue(configuration.contains("VZSharedDirectory(url: files.tools, readOnly: true)"))
        let files = VMLibrary.MachineFiles(directory: URL(fileURLWithPath: "/m", isDirectory: true))
        XCTAssertEqual(files.tools.path, "/m/tools")
        XCTAssertNotEqual(files.tools, files.share)
    }
}

/// Instant wake, browser mode and the network panel, as the app and the helper tell each other of them.
final class VMWakeAndNetworkProtocolTests: XCTestCase {
    private let library = VMLibrary(root: URL(fileURLWithPath: "/tmp/lib"))

    private func request(_ profile: VMProfile) -> VMHelperRequest {
        VMHelperRequest.run(profile: profile, library: library, hostCores: 8, texts: [:])
    }

    func testAProfilesInstantWakeAndBrowserModeReachTheHelperAndAreOffUnlessChosen() throws {
        let plain = request(VMProfile(name: "A"))
        XCTAssertNil(plain.keepsState)
        XCTAssertNil(plain.browserMode)
        XCTAssertNotNil(plain.stateStamp)
        let chosen = request(VMProfile(name: "A", instantWake: true, browserMode: true))
        XCTAssertEqual(chosen.keepsState, true)
        XCTAssertEqual(chosen.browserMode, true)
        XCTAssertEqual(try VMHelperRequest.parse(try chosen.line()), chosen)
        // A list from before these settings: a machine as it was then.
        let old = try JSONDecoder().decode(VMProfile.self, from: JSONEncoder().encode(VMProfile(name: "A")))
        XCTAssertFalse(old.instantWake)
        XCTAssertFalse(old.browserMode)
        let kept = try JSONDecoder().decode(VMProfile.self, from: JSONEncoder().encode(VMProfile(name: "A", instantWake: true, browserMode: true)))
        XCTAssertTrue(kept.instantWake)
        XCTAssertTrue(kept.browserMode)
        // A machine shown as a browser has Safari open, and its macOS is told to keep the bars away.
        let settings = VMGuestSettings(profile: VMProfile(name: "A", opensSafari: false, browserMode: true))
        XCTAssertTrue(settings.opensSafari)
        XCTAssertTrue(settings.browserMode)
        XCTAssertFalse(VMGuestSettings(profile: VMProfile(name: "A", opensSafari: false)).opensSafari)
        XCTAssertNotEqual(settings.revision, VMGuestSettings(profile: VMProfile(name: "A")).revision)
    }

    /// Whether a machine's display sleeps while its window is out of sight is the profile's own
    /// choice, off unless made; it reaches the helper, and is no part of what a saved state goes
    /// with — the guest is told while it runs, not at its start.
    func testAMachinesScreenSleepIsItsOwnChoiceAndNoPartOfASavedState() throws {
        XCTAssertFalse(VMProfile(name: "A").sleepsScreenWhenHidden)
        XCTAssertNil(request(VMProfile(name: "A")).sleepsScreenWhenHidden)
        let chosen = request(VMProfile(name: "A", sleepsScreenWhenHidden: true))
        XCTAssertEqual(chosen.sleepsScreenWhenHidden, true)
        XCTAssertEqual(try VMHelperRequest.parse(try chosen.line()), chosen)
        let kept = try JSONDecoder().decode(VMProfile.self, from: JSONEncoder().encode(VMProfile(name: "A", sleepsScreenWhenHidden: true)))
        XCTAssertTrue(kept.sleepsScreenWhenHidden)
        // A machine made like another keeps it, as the person's setting.
        XCTAssertTrue(VMProfile(name: "A", sleepsScreenWhenHidden: true).duplicate(named: "A 2").sleepsScreenWhenHidden)
        let id = UUID()
        XCTAssertEqual(request(VMProfile(id: id, name: "A", macAddress: "02:00:00:00:00:01", instantWake: true)).stateStamp,
                       request(VMProfile(id: id, name: "A", macAddress: "02:00:00:00:00:01", instantWake: true,
                                         sleepsScreenWhenHidden: true)).stateStamp)
        // Nor is it a setting the guest starts with.
        XCTAssertEqual(VMGuestSettings(profile: VMProfile(name: "A")).revision,
                       VMGuestSettings(profile: VMProfile(name: "A", sleepsScreenWhenHidden: true)).revision)
    }

    func testASavedStateGoesWithTheMachinesHardwareAndItsSettingsAndNothingElse() {
        let id = UUID()
        func stamp(_ change: (inout VMProfile) -> Void = { _ in }) -> String? {
            var profile = VMProfile(id: id, name: "A", language: "en-US", localeFollowsProxy: false, macAddress: "02:00:00:00:00:01",
                                    instantWake: true)
            change(&profile)
            return request(profile).stateStamp
        }
        let base = stamp()
        XCTAssertEqual(base, stamp())
        // What the framework is told of the machine, and what its macOS starts with: a change is
        // another machine to a saved state.
        XCTAssertNotEqual(base, stamp { $0.memoryGB = 6 })
        XCTAssertNotEqual(base, stamp { $0.cores = 4 })
        XCTAssertNotEqual(base, stamp { $0.displayID = "imac-24" })
        XCTAssertNotEqual(base, stamp { $0.macAddress = "02:00:00:00:00:02" })
        XCTAssertNotEqual(base, stamp { $0.language = "de-DE" })
        XCTAssertNotEqual(base, stamp { $0.timeZoneIdentifier = "Europe/Berlin" })
        XCTAssertNotEqual(base, stamp { $0.browserMode = true })
        // What is this Mac's side of it — the name, the notes, the window, what is blocked, the
        // proxy's own address — changes nothing in the machine.
        XCTAssertEqual(base, stamp { $0.name = "B" })
        XCTAssertEqual(base, stamp { $0.notes = "x" })
        XCTAssertEqual(base, stamp { $0.startsFullScreen = true })
        XCTAssertEqual(base, stamp { $0.blockedHosts = ["ads.example.com"] })
        XCTAssertEqual(base, stamp { $0.soundEnabled = false })
    }

    func testTheHelpersCommandsAreOneLineEachAndNothingElseIsOne() {
        let commands: [VMHelperCommand] = [.stop, .shutdown, .kill, .hosts(true), .hosts(false), .block("ads.example.com"), .fullScreen, .toolsGuide(true), .toolsGuide(false)]
        XCTAssertEqual(commands.map(\.line), ["stop", "shutdown", "kill", "hosts on", "hosts off", "block ads.example.com", "fullscreen", "tools show", "tools hide"])
        for command in commands { XCTAssertEqual(VMHelperCommand(line: command.line), command) }
        XCTAssertEqual(VMHelperCommand(line: "  stop  "), .stop)
        for line in ["", "sleep", "stop now", "hosts", "hosts maybe", "block", "block Ads.Example.com", "block *.example.com",
                     "block localhost", "block 10.0.0.1", "block a.example.com b.example.com", "block ads.example.com;reboot",
                     "fullscreen 2", "STOP"] {
            XCTAssertNil(VMHelperCommand(line: line), line)
        }
    }

    func testWhatTheHelperSaysOfAWakeAndOfTheHostsIsRead() throws {
        let woke = VMHelperEvent(kind: .started, woke: true)
        XCTAssertEqual(VMHelperEvent.parse(woke.line()), woke)
        let anew = VMHelperEvent(kind: .started, notWoken: VMWakeRefusal.changed.rawValue)
        XCTAssertEqual(VMHelperEvent.parse(anew.line())?.notWoken.flatMap(VMWakeRefusal.init(rawValue:)), .changed)
        let asleep = VMHelperEvent(kind: .stopped, asleep: true)
        XCTAssertEqual(VMHelperEvent.parse(asleep.line())?.asleep, true)
        // An event from before these words reads as it did.
        XCTAssertNil(VMHelperEvent.parse(#"{"kind":"started"}"#)?.woke)
        XCTAssertNil(VMHelperEvent.parse(#"{"kind":"stopped"}"#)?.asleep)
        let hosts = VMHelperEvent(kind: .hosts, hosts: [
            VMHelperEvent.Host(name: "www.example.com", connections: 3, open: 1, bytesUp: 1_200, bytesDown: 96_000, blocked: 0, idle: 0),
            VMHelperEvent.Host(name: "ads.example.net", connections: 0, open: 0, bytesUp: 0, bytesDown: 0, blocked: 4, idle: 12),
        ])
        let read = try XCTUnwrap(VMHelperEvent.parse(hosts.line()))
        XCTAssertEqual(read, hosts)
        XCTAssertEqual(read.hosts?.map(\.id), ["www.example.com", "ads.example.net"])
        XCTAssertEqual(Set(VMWakeRefusal.allCases.map(\.rawValue)), ["changed", "stale", "failed", "unsupported"])
    }

    func testASavedStateIsGoodOnlyForItsStampAndTheDiskAsItWasLeft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pb-vmstate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = VMLibrary.MachineFiles(directory: root)
        XCTAssertEqual(files.state.lastPathComponent, "state.vzvmsave")
        XCTAssertEqual(files.stateInfo.lastPathComponent, "state.json")
        XCTAssertFalse(files.hasSavedState)
        try Data(repeating: 7, count: 4_096).write(to: files.disk)
        let mark = try XCTUnwrap(VMSavedState.mark(ofDisk: files.disk))
        XCTAssertEqual(mark.length, 4_096)
        XCTAssertNil(VMSavedState.mark(ofDisk: root.appendingPathComponent("no-disk")))

        let state = VMSavedState(stamp: "abc", diskLength: mark.length, diskModified: mark.modified,
                                 names: [VMSavedState.Name(name: "www.example.com", address: 0xC612_0001)])
        try state.write(to: files.stateInfo)
        // The note alone is no saved state: the state itself must be there too.
        XCTAssertFalse(files.hasSavedState)
        try Data("state".utf8).write(to: files.state)
        XCTAssertTrue(files.hasSavedState)
        let read = try XCTUnwrap(VMSavedState.read(from: files.stateInfo))
        XCTAssertEqual(read.stamp, "abc")
        XCTAssertEqual(read.names, state.names)
        XCTAssertEqual(read.diskLength, mark.length)
        XCTAssertEqual(read.diskModified, mark.modified)

        XCTAssertNil(read.refusal(stamp: "abc", disk: files.disk))
        // Other hardware or other settings: the change must take.
        XCTAssertEqual(read.refusal(stamp: "abd", disk: files.disk), .changed)
        XCTAssertEqual(read.refusal(stamp: nil, disk: files.disk), .changed)
        // A disk written since — longer, or the same length at another time — is not this state's.
        try Data(repeating: 7, count: 8_192).write(to: files.disk)
        XCTAssertEqual(read.refusal(stamp: "abc", disk: files.disk), .stale)
        try Data(repeating: 7, count: 4_096).write(to: files.disk)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: mark.modified + 5)], ofItemAtPath: files.disk.path)
        XCTAssertEqual(read.refusal(stamp: "abc", disk: files.disk), .stale)
        try FileManager.default.removeItem(at: files.disk)
        XCTAssertEqual(read.refusal(stamp: "abc", disk: files.disk), .stale)

        // What is no note is none.
        try Data("{not json".utf8).write(to: files.stateInfo)
        XCTAssertNil(VMSavedState.read(from: files.stateInfo))
        XCTAssertNil(VMSavedState.read(from: root.appendingPathComponent("nothing.json")))
    }
}
