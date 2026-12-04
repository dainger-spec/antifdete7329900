import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BrowserCore

/// Sync through the Lumen account (`AccountSync`, `DeviceSettings.SyncTarget.account`; the account
/// server's CONTRACT §16.1): when it is offered, what each refusal of the server means, the transport it
/// makes, and the target and its status as `settings.bin` keeps them. The engine against the server's
/// generation: `ServerGenerationTests`.
final class AccountSyncTests: XCTestCase {
    var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("pb-accountsync-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: The server and its refusals

    /// The account server with this Mac's device token, for this vault: nothing typed, nothing stored.
    func testTheTransportIsTheAccountServersWithTheDeviceToken() throws {
        let vaultID = UUID()
        let http = try AccountSync.transport(server: URL(string: "https://api.lumen.test")!, deviceToken: ServerToken("lmd_device"),
                                             vaultID: vaultID)
        XCTAssertEqual(http.generationScope, "https://api.lumen.test|\(vaultID.uuidString.lowercased())")
        XCTAssertNil(http.serverGeneration)
        XCTAssertThrowsError(try AccountSync.transport(server: URL(string: "http://api.lumen.test")!, deviceToken: ServerToken("lmd_device"),
                                                       vaultID: vaultID), "HTTPS only")
        XCTAssertNoThrow(try AccountSync.transport(server: URL(string: "http://127.0.0.1:8080")!, deviceToken: ServerToken("lmd_device"),
                                                   vaultID: vaultID, allowInsecureLocalhost: true), "a development build's own server")
    }

    func testOutcomesOfTheServersRefusals() {
        let cases: [(Error, AccountSync.Outcome)] = [
            (SyncServerRefusal(status: 409, code: "generation_changed"), .generationChanged),
            (SyncServerRefusal(status: 401, code: "unauthorized"), .unauthorized),
            (SyncServerRefusal(status: 403, code: "forbidden"), .anotherAccount),
            (SyncServerRefusal(status: 403, code: "too_many_vaults"), .tooManyVaults),
            (SyncServerRefusal(status: 403, code: "account_disabled"), .accountDisabled),
            (SyncServerRefusal(status: 403, code: "sync_on_hold"), .onHold(until: nil)),
            (SyncServerRefusal(status: 403, code: "sync_not_in_plan"), .notInPlan),
            (SyncServerRefusal(status: 429, code: "rate_limited", retryAfter: 30), .rateLimited(retryAfter: 30)),
            (SyncServerRefusal(status: 507, code: "quota_exceeded"), .overQuota),
            (SyncServerRefusal(status: 413, code: "too_large"), .tooLarge),
            (SyncServerRefusal(status: 400, code: "bad_generation"), .other),
            (CoreError.syncServer(status: 401, message: "unauthorized"), .unauthorized),
            (CoreError.syncServer(status: 500, message: "x"), .other),
            (CoreError.io("offline"), .other),
        ]
        for (error, outcome) in cases { XCTAssertEqual(AccountSync.outcome(of: error), outcome, "\(error)") }
    }

    func testTheAccountIsOfferedToASignedInMacUnlessTheServerDisabledIt() {
        func entitlement(_ status: Entitlement.Status, _ reason: String?) -> Entitlement {
            Entitlement(deviceID: "d", machineID: "m", role: "owner", plan: "none", status: status, exportReason: reason,
                        limits: .init(profiles: 0, devices: 2, seats: 1), profilesOnOtherDevices: 0, periodEndsAt: nil,
                        issuedAt: Date(), refreshAfter: Date(), expiresAt: Date(), graceEndsAt: Date())
        }
        XCTAssertFalse(AccountSync.isOffered(signedIn: false, entitlement: nil))
        XCTAssertTrue(AccountSync.isOffered(signedIn: true, entitlement: nil), "signed in, the document not checked yet")
        XCTAssertTrue(AccountSync.isOffered(signedIn: true, entitlement: entitlement(.active, nil)))
        XCTAssertTrue(AccountSync.isOffered(signedIn: true, entitlement: entitlement(.exportOnly, "period_ended")),
                      "a Mac's sync goes on after the paid period: the data is the person's to take")
        XCTAssertFalse(AccountSync.isOffered(signedIn: true, entitlement: entitlement(.exportOnly, "account_disabled")))
    }

    // MARK: The account's vaults, asked by a Mac that has none

    /// `GET /v1/device/sync/vaults` (CONTRACT §16.1), which a Mac without a vault asks before it brings
    /// one back (`VaultRestore`): the request, the list as it is read, and each refusal as the state
    /// the setup screen says.
    func testTheAccountsVaultsAreReadAndItsRefusalsAreStates() throws {
        func answer(_ status: Int, _ json: String, retryAfter: String? = nil) -> AccountResponse {
            AccountResponse(status: status, body: Data(json.utf8), retryAfter: retryAfter)
        }
        let request = AccountAPI.syncVaults(deviceToken: ServerToken("lmd_device"))
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.path, "/v1/device/sync/vaults")
        XCTAssertEqual(request.bearer, ServerToken("lmd_device"))
        XCTAssertNil(request.body)

        let two = AccountAPI.syncVaults(from: answer(200, """
            {"vaults": [{"vaultID": "6f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f1", "changedAt": "2026-10-01T08:00:00Z"},
                        {"vaultID": "not an id", "changedAt": "2026-11-12T08:00:00Z"},
                        {"vaultID": "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d", "changedAt": "2026-11-11T09:30:00Z"},
                        {"vaultID": "11111111-2222-4333-8444-555555555555"}]}
            """))
        let vaults = try two.get()
        XCTAssertEqual(vaults.map(\.vaultID.uuidString), ["0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D", "6F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F1",
                                                          "11111111-2222-4333-8444-555555555555"], "the last changed first, one without a time last")
        XCTAssertEqual(vaults.first?.changedAt, ISO8601DateFormatter().date(from: "2026-11-11T09:30:00Z"))
        XCTAssertEqual(AccountVaults.state(of: two), .vaults(vaults))

        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(200, #"{"vaults": []}"#))), .noVaults)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(403, #"{"error": {"code": "sync_not_in_plan", "message": "x"}}"#))), .notInPlan)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(403, #"{"error": {"code": "sync_on_hold", "availableAt": "2026-11-20T10:00:00Z"}}"#))),
                       .onHold(until: ISO8601DateFormatter().date(from: "2026-11-20T10:00:00Z")))
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(403, #"{"error": {"code": "sync_on_hold"}}"#))), .onHold(until: nil))
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(403, #"{"error": {"code": "account_disabled"}}"#))), .accountDisabled)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(401, #"{"error": {"code": "device_revoked"}}"#))), .signedOut)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(429, #"{"error": {"code": "rate_limited"}}"#, retryAfter: "20"))),
                       .rateLimited(retryAfter: 20))
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(500, "oops"))), .unreachable)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(200, "<html>a captive portal</html>"))), .unreachable)
        XCTAssertEqual(AccountVaults.state(of: AccountAPI.syncVaults(from: answer(404, #"{"error": {"code": "not_found"}}"#))),
                       .refused(status: 404, code: "not_found"), "a server from before the list")
    }

    // MARK: The sync target as stored

    func testTheAccountTargetIsStoredAndTheOtherTargetsReadAsBefore() throws {
        // `settings.bin`'s JSON as the versions before the account target wrote it.
        let server = Data(#"{"syncTarget":{"server":{"baseURL":"https:\/\/sync.example","token":"tok-123"}}}"#.utf8)
        XCTAssertEqual(try JSONCoding.decoder.decode(DeviceSettings.self, from: server).syncTarget,
                       .server(baseURL: URL(string: "https://sync.example")!, token: "tok-123"))
        let folder = Data(#"{"syncTarget":{"folder":{"bookmark":"AQID","path":"\/Volumes\/NAS\/lumen"}}}"#.utf8)
        XCTAssertEqual(try JSONCoding.decoder.decode(DeviceSettings.self, from: folder).syncTarget,
                       .folder(bookmark: Data([1, 2, 3]), path: "/Volumes/NAS/lumen"))
        let status = Data(#"{"lastSync":{"date":"2026-11-01T10:00:00Z","pushed":3,"pulled":1,"merged":0,"conflicts":0,"deferred":0}}"#.utf8)
        let old = try XCTUnwrap(JSONCoding.decoder.decode(DeviceSettings.self, from: status).lastSync)
        XCTAssertEqual(old.pushed, 3)
        XCTAssertNil(old.overQuota)
        XCTAssertNil(old.tooLarge)
        XCTAssertNil(old.heldUntil)

        // The account: only the choice — no address, no token.
        let settings = DeviceSettings(syncTarget: .account)
        let encoded = try JSONCoding.encoder.encode(settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let target = try XCTUnwrap(json["syncTarget"] as? [String: Any])
        XCTAssertEqual(Array(target.keys), ["account"])
        XCTAssertEqual((target["account"] as? [String: Any])?.isEmpty, true)
        XCTAssertEqual(try JSONCoding.decoder.decode(DeviceSettings.self, from: encoded), settings)
        // Format 2 with it: a version from before the account target refuses the file as a newer
        // version's and leaves it alone, rather than take it for a damaged one.
        XCTAssertEqual(json["format"] as? Int, 2)
        XCTAssertThrowsError(try DocumentFormat.check(encoded, supported: 1, what: "settings.bin")) { error in
            XCTAssertEqual(error as? CoreError, .newerFormat(what: "settings.bin", found: 2, supported: 1))
        }
        // The others stay as every version wrote them: no marker.
        for other in [DeviceSettings(), DeviceSettings(syncTarget: .server(baseURL: URL(string: "https://sync.example")!, token: "t")),
                      DeviceSettings(syncTarget: .folder(bookmark: Data([1]), path: "/x"))] {
            let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONCoding.encoder.encode(other)) as? [String: Any])
            XCTAssertNil(plain["format"])
        }

        // Encrypted in the vault, as the others.
        let vault = try MasterVault.create(in: base.appendingPathComponent("settings"), password: "pw", iterations: 1_000)
        var saved = settings
        saved.lastSync = .init(date: Date(timeIntervalSince1970: 1_700_000_000), error: "held", heldUntil: Date(timeIntervalSince1970: 1_700_086_400))
        try saved.save(to: vault)
        XCTAssertEqual(try DeviceSettings.load(from: vault), saved)
    }

    func testAStatusCountsWhatTheServerRefusedForSpaceAndSize() {
        var report = SyncReport()
        report.pushed = ["index"]
        report.deferred = ["a", "b", "c"]
        report.deferredOverQuota = ["a", "b"]
        report.deferredTooLarge = ["c"]
        let status = DeviceSettings.SyncStatus(report: report)
        XCTAssertEqual(status.deferred, 3)
        XCTAssertEqual(status.overQuota, 2)
        XCTAssertEqual(status.tooLarge, 1)
        XCTAssertNil(DeviceSettings.SyncStatus(report: SyncReport()).overQuota)
    }

    func testFullSyncTimeSurvivesPartialResultsErrorsAndReopeningTheVault() throws {
        let vault = try MasterVault.create(in: base.appendingPathComponent("history"), password: "pw", iterations: 1_000)
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = DeviceSettings(syncTarget: .account)
        settings.recordSync(.init(date: first, report: SyncReport()), for: .account)
        var partial = SyncReport()
        partial.deferred = ["a", "b"]
        partial.deferredOverQuota = ["a"]
        partial.deferredTooLarge = ["b"]
        settings.recordSync(.init(date: first.addingTimeInterval(10), report: partial), for: .account)
        XCTAssertEqual(settings.lastSync?.issue, .quota)
        XCTAssertEqual(settings.lastSync?.deferred, 2)
        XCTAssertEqual(settings.lastSync?.lastSuccess, first)
        let failed = first.addingTimeInterval(20)
        settings.recordSync(.init(date: failed, error: "offline"), for: .account)
        try settings.save(to: vault)
        settings = try DeviceSettings.load(from: vault)
        XCTAssertEqual(settings.lastSync?.issue, .failed)
        XCTAssertEqual(settings.lastSync?.date, failed)
        XCTAssertEqual(settings.lastSync?.lastSuccess, first)
        let next = first.addingTimeInterval(30)
        settings.recordSync(.init(date: next, report: SyncReport()), for: .account)
        XCTAssertNil(settings.lastSync?.issue)
        XCTAssertEqual(settings.lastSync?.lastSuccess, next)
    }

    func testSyncWarningsDoNotClaimFullSuccessAndReviewCountsUniqueProfiles() {
        var report = SyncReport()
        report.deferredTooLarge = ["large"]
        XCTAssertEqual(DeviceSettings.SyncStatus(report: report).issue, .size)
        report.deferredTooLarge = []
        report.deferred = ["pending"]
        XCTAssertEqual(DeviceSettings.SyncStatus(report: report).issue, .deferred)
        report.deferred = []
        report.resolvedConflicts = ["conflict"]
        XCTAssertEqual(DeviceSettings.SyncStatus(report: report).issue, .conflicts)
        report.resolvedConflicts = []
        report.passwordHeader = .differentElsewhere
        XCTAssertEqual(DeviceSettings.SyncStatus(report: report).issue, .review)
        report.passwordHeader = .same
        let profile = UUID()
        report.restoredSettings = [profile]
        report.settingsVersionsToReview = [profile, UUID()]
        XCTAssertEqual(DeviceSettings.SyncStatus(report: report).issue, .review)
        report.unreadable = [.init(profileID: profile, file: "config.bin", keptAs: nil)]
        let status = DeviceSettings.SyncStatus(report: report)
        XCTAssertEqual(status.unreadable, 1)
        XCTAssertEqual(status.settingsToReview, 2)
        XCTAssertEqual(status.issue, .unreadable)
        XCTAssertNil(status.lastSuccess)
    }

    func testOlderStatusWithoutHistoryAndLateCompletionAfterDestinationChange() throws {
        let old = #"{"format":2,"syncTarget":{"account":{}},"lastSync":{"date":"2026-01-01T00:00:00Z","pushed":1,"pulled":0,"merged":0,"conflicts":0,"deferred":0}}"#
        var settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: Data(old.utf8))
        let first = try XCTUnwrap(settings.lastSync?.date)
        settings.syncTarget = .account
        XCTAssertEqual(settings.lastSync?.lastSuccess, first)
        settings.syncTarget = .folder(bookmark: Data([1]), path: "/one")
        XCTAssertNil(settings.lastSync)
        settings.recordSync(.init(report: SyncReport()), for: .account)
        XCTAssertNil(settings.lastSync)
        settings.recordSync(.init(error: "offline"), for: try XCTUnwrap(settings.syncTarget))
        XCTAssertNil(settings.lastSync?.lastSuccess)
        settings.syncTarget = .folder(bookmark: Data([2]), path: "/two")
        XCTAssertNil(settings.lastSync)
        settings.syncTarget = nil
        XCTAssertNil(settings.lastSync)
    }

    func testRenewingResolvedFolderPreservesHistoryAndBindsNextResultToNewBookmark() throws {
        let old = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: "/before")
        let moved = DeviceSettings.SyncTarget.folder(bookmark: Data([2]), path: "/after")
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = DeviceSettings(syncTarget: old)
        settings.recordSync(.init(date: first, report: SyncReport()), for: old)
        settings.recordSync(.init(error: "interrupted"), for: old)
        settings.renewFolderBookmark(for: old, bookmark: Data([2]), path: "/after")
        settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: JSONCoding.encoder.encode(settings))
        XCTAssertEqual(settings.syncTarget, moved)
        XCTAssertEqual(settings.lastSync?.lastSuccess, first)
        XCTAssertEqual(settings.lastSync?.error, "interrupted")
        settings.recordSync(.init(report: SyncReport()), for: old)
        XCTAssertEqual(settings.lastSync?.issue, .failed)
        let next = first.addingTimeInterval(60)
        settings.recordSync(.init(date: next, report: SyncReport()), for: moved)
        XCTAssertEqual(settings.lastSync?.lastSuccess, next)
        XCTAssertNil(settings.lastSync?.issue)
    }

    func testRenewalCannotReplaceAnotherDestinationOrCarryHistoryToIt() {
        let old = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: "/same-name")
        let other = DeviceSettings.SyncTarget.folder(bookmark: Data([2]), path: "/same-name")
        var settings = DeviceSettings(syncTarget: old)
        settings.recordSync(.init(report: SyncReport()), for: old)
        settings.syncTarget = other
        settings.renewFolderBookmark(for: old, bookmark: Data([3]), path: "/moved")
        XCTAssertEqual(settings.syncTarget, other)
        XCTAssertNil(settings.lastSync)
        settings.syncTarget = .account
        settings.renewFolderBookmark(for: .account, bookmark: Data([4]), path: "/moved")
        XCTAssertEqual(settings.syncTarget, .account)
    }

    func testAccountHistoryBelongsToOneRegistrationEvenAfterReopen() throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = DeviceSettings(syncTarget: .account)
        settings.recordSync(.init(date: first, report: SyncReport()), for: .account, registrationID: "a")
        settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: JSONCoding.encoder.encode(settings))
        XCTAssertEqual(settings.syncStatus(registrationID: "a")?.lastSuccess, first)
        XCTAssertNil(settings.syncStatus(registrationID: "b"))
        XCTAssertEqual(settings.syncStatus(registrationID: nil)?.lastSuccess, first)
        settings.recordSync(.init(error: "offline"), for: .account, registrationID: "b")
        XCTAssertNil(settings.syncStatus(registrationID: "b")?.lastSuccess)
        XCTAssertNil(settings.syncStatus(registrationID: "a"))
    }

    func testLegacyHistoryKeepsActivePauseWithoutClaimingAnotherAccountsCounts() throws {
        let until = Date(timeIntervalSince1970: 4_102_444_800)
        var settings = DeviceSettings(syncTarget: .account)
        settings.recordSync(.init(report: SyncReport()), for: .account)
        XCTAssertNil(settings.syncStatus(registrationID: "new"))
        settings.rememberAccountHold(.init(error: "held", heldUntil: until))
        settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: JSONCoding.encoder.encode(settings))
        let visible = settings.syncStatus(registrationID: "new")
        XCTAssertEqual(visible?.heldUntil, until)
        XCTAssertNil(visible?.lastSuccess)
        XCTAssertNil(visible?.copies)
        XCTAssertNil(settings.syncStatus(registrationID: "new", now: until))
        XCTAssertNotNil(settings.lastSync?.lastSuccess, "Reading an older result must leave it intact")
    }

    func testRegistrationNeverFiltersFolderHistoryOrAppliesAnotherDevicesHold() {
        let folder = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: "/folder")
        var settings = DeviceSettings(syncTarget: folder)
        settings.recordSync(.init(report: SyncReport()), for: folder, registrationID: "a")
        let until = Date(timeIntervalSince1970: 4_102_444_800)
        settings.rememberAccountHold(.init(error: "held", heldUntil: until), registrationID: "a")
        XCTAssertNotNil(settings.syncStatus(registrationID: "b")?.lastSuccess)
        settings.syncTarget = .account
        XCTAssertEqual(settings.syncStatus(registrationID: "a")?.heldUntil, until)
        XCTAssertNil(settings.syncStatus(registrationID: "b"))
    }

    func testLateAccountPauseLeavesFolderHistoryAloneAndNeverShortensAnExistingPause() throws {
        let folder = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: "/folder")
        let until = Date(timeIntervalSince1970: 4_102_444_800)
        var settings = DeviceSettings(syncTarget: folder)
        settings.recordSync(.init(report: SyncReport()), for: folder)
        let success = settings.lastSync
        settings.rememberAccountHold(.init(error: "later", heldUntil: until))
        settings.rememberAccountHold(.init(error: "earlier", heldUntil: until.addingTimeInterval(-60)))
        XCTAssertEqual(settings.lastSync, success)
        settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: JSONCoding.encoder.encode(settings))
        settings.syncTarget = .account
        XCTAssertEqual(settings.lastSync?.heldUntil, until)
        XCTAssertNil(settings.lastSync?.lastSuccess)
        settings.rememberAccountHold(.init(error: "expired", heldUntil: .distantPast))
        XCTAssertEqual(settings.lastSync?.heldUntil, until)
    }

    func testLatePauseAfterReturnToAccountKeepsItsOwnPreviousSuccess() {
        let until = Date(timeIntervalSince1970: 4_102_444_800)
        var settings = DeviceSettings(syncTarget: .account)
        settings.recordSync(.init(report: SyncReport()), for: .account)
        let success = settings.lastSync?.lastSuccess
        settings.rememberAccountHold(.init(error: "expired", heldUntil: .distantPast))
        XCTAssertNil(settings.lastSync?.issue)
        settings.rememberAccountHold(.init(error: "held", heldUntil: until))
        XCTAssertEqual(settings.lastSync?.lastSuccess, success)
        XCTAssertEqual(settings.lastSync?.heldUntil, until)
    }

    func testAccountHoldSurvivesSwitchAndReloadWithoutBlockingFolder() throws {
        let until = Date(timeIntervalSince1970: 4_102_444_800)
        var settings = DeviceSettings(syncTarget: .account)
        settings.recordSync(.init(error: "held", heldUntil: until), for: .account)
        let folder = DeviceSettings.SyncTarget.folder(bookmark: Data([1]), path: "/folder")
        settings.syncTarget = nil
        settings.syncTarget = folder
        XCTAssertNil(settings.lastSync)
        settings.recordSync(.init(report: SyncReport()), for: folder)
        settings = try JSONCoding.decoder.decode(DeviceSettings.self, from: JSONCoding.encoder.encode(settings))
        XCTAssertNil(settings.lastSync?.heldUntil)
        settings.syncTarget = .account
        XCTAssertEqual(settings.lastSync?.heldUntil, until)
        XCTAssertNil(settings.lastSync?.lastSuccess)
    }
}
