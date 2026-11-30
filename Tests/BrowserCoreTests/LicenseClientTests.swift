#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import BrowserCore
import Foundation
import XCTest

/// The account server's conversations (§6, §9) against a server played here: what each answer makes
/// of this Mac's account state, and how long the Mac works when the server says nothing at all.
final class LicenseClientTests: XCTestCase {
    func testAccountRequestsStayOnConfiguredOrigin() throws {
        let base = try XCTUnwrap(URL(string: "https://account.example"))
        for (address, expected) in [
            ("/v1/account", true), ("https://ACCOUNT.example:443/v1/account", true),
            ("https://account.example:444/v1/account", false), ("http://account.example/", false),
            ("//other.example/v1/account", false), ("https://name@account.example/", false),
        ] {
            let url = try XCTUnwrap(URL(string: address, relativeTo: base)?.absoluteURL)
            XCTAssertEqual(AccountRequest.isOnServer(url, base: base), expected, address)
        }
    }

    private let signer = Curve25519.Signing.PrivateKey()
    private let machineID = MachineID.compute(platformUUID: "8C5E5A2D-1B3F-4E6A-9D7C-0A1B2C3D4E5F")
    private let deviceID = "7c9e6679-7425-40de-944b-e07fc1f90ae7"
    private var keys: [String: Data] {
        let raw = signer.publicKey.rawRepresentation
        return [EntitlementKeys.keyID(of: raw): raw]
    }

    /// Answers each request with what `answer` gives, keeps every request.
    private final class FakeServer: AccountTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [AccountRequest] = []
        var answer: (AccountRequest) throws -> AccountResponse

        init(_ answer: @escaping (AccountRequest) throws -> AccountResponse) { self.answer = answer }

        var requests: [AccountRequest] { lock.withLock { _requests } }

        func send(_ request: AccountRequest) async throws -> AccountResponse {
            lock.withLock { _requests.append(request) }
            return try answer(request)
        }
    }

    private struct NoNetwork: Error {}

    private func time(_ text: String) -> Date { try! Date.ISO8601FormatStyle().parse(text) }

    private func document(plan: String = "pro", status: String = "active", reason: String? = nil, version: Int = 1,
                          periodEnds: String? = "2026-12-01T00:00:00Z", issued: String = "2026-11-01T10:00:00Z",
                          device: String? = nil, signer: Curve25519.Signing.PrivateKey? = nil) -> [String: Any] {
        let issuedAt = time(issued)
        func at(_ hours: Double) -> String { issuedAt.addingTimeInterval(hours * 3_600).formatted(.iso8601) }
        let payload: [String: Any] = [
            "kind": "lumen.entitlement", "version": version, "documentID": UUID().uuidString.lowercased(), "accountID": "a", "licenseID": "l",
            "deviceID": device ?? deviceID, "machineID": machineID, "role": "owner", "plan": plan, "status": status,
            "exportReason": reason.map { $0 as Any } ?? NSNull(), "limits": ["profiles": 10, "devices": 2, "seats": 1],
            "profilesOnOtherDevices": 3, "periodEndsAt": periodEnds.map { $0 as Any } ?? NSNull(), "issuedAt": issued,
            "refreshAfter": at(24), "expiresAt": at(96), "graceEndsAt": at(168),
        ]
        let bytes = try! JSONSerialization.data(withJSONObject: payload)
        let key = signer ?? self.signer
        return ["format": 1, "keyID": EntitlementKeys.keyID(of: self.signer.publicKey.rawRepresentation),
                "payload": bytes.base64EncodedString(), "signature": try! key.signature(for: bytes).base64EncodedString()]
    }

    private func ok(_ object: [String: Any]) -> AccountResponse {
        AccountResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: object))
    }

    private func error(_ status: Int, _ code: String, _ extra: [String: Any] = [:], retryAfter: String? = nil) -> AccountResponse {
        var body: [String: Any] = ["code": code, "message": "for the developer's log"]
        body.merge(extra) { $1 }
        return AccountResponse(status: status, body: try! JSONSerialization.data(withJSONObject: ["error": body]), retryAfter: retryAfter)
    }

    private func activation(_ document: [String: Any], serverTime: String = "2026-11-01T10:00:00Z",
                            label: Any? = "") -> AccountResponse {
        var device: [String: Any] = ["deviceID": deviceID, "code": "B119", "mine": true, "accountEmail": NSNull()]
        if let label { device["label"] = label }
        return ok(["device": device, "deviceToken": "lmd_device_token", "entitlement": document, "serverTime": serverTime])
    }

    private func client(_ server: FakeServer) -> LicenseClient {
        LicenseClient(transport: server, keys: keys, machineID: machineID, appVersion: "1.2.0 (120)")
    }

    private func body(_ request: AccountRequest) -> [String: Any] {
        (request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
    }

    /// A Mac signed in by the session at 2026-11-01T10:00Z, as the server played here answered.
    private func signedIn() async throws -> AccountRecord {
        let server = FakeServer { _ in self.activation(self.document()) }
        let session = AccountSession(token: ServerToken("lms_session"), expiresAt: nil, accountID: "a", idleTimeoutSeconds: 604_800)
        let result = await client(server).activate(.session(session.token), label: "", profileCount: 2, record: AccountRecord(),
                                                   session: session, wall: time("2026-11-01T10:00:00Z"), uptime: 1_000)
        return try result.get().record
    }

    // MARK: Activation (§6.1)

    /// The label this Mac is known by is the one the activation's answer names (CONTRACT §6.2), not
    /// what was typed: a renewal sends it again, and sends none where the answer named none — an
    /// absent field leaves the server's label as it is; an empty one would remove it.
    func testTheLabelKeptIsTheOneTheActivationsAnswerNames() async throws {
        let cases: [(typed: String, answered: Any?, kept: String?)] = [
            ("Рабочий", "Рабочий", "Рабочий"),
            ("рабочий  ", "Рабочий", "Рабочий"),
            ("", "", nil),
            ("Рабочий", "", nil),
            ("", nil, nil),
            ("", NSNull(), nil),
        ]
        for (typed, answered, kept) in cases {
            let server = FakeServer { _ in self.activation(self.document(), label: answered) }
            let result = await client(server).activate(.session(ServerToken("lms_s")), label: typed, profileCount: 0, record: AccountRecord(),
                                                       wall: time("2026-11-01T10:00:00Z"), uptime: 1_000)
            XCTAssertEqual(try result.get().record.label, kept, "typed \(typed.debugDescription), answered \(String(describing: answered))")
        }
    }

    /// A renewal of a Mac whose label is not known sends no `label` at all — never an empty one,
    /// which would take the server's label away (§6.2) — and one whose label is known sends it.
    func testARenewalSendsTheKnownLabelAndNoneWhenNoneIsKnown() async throws {
        var record = try await signedIn()
        XCTAssertNil(record.label, "the answer named no label")
        let server = FakeServer { _ in self.ok(["entitlement": self.document(), "serverTime": "2026-11-01T11:00:00Z"]) }
        _ = await client(server).refreshReport(record, profileCount: 1, label: record.label, wall: time("2026-11-01T11:00:00Z"),
                                               uptime: 4_600)
        XCTAssertFalse(body(try XCTUnwrap(server.requests.last)).keys.contains("label"))
        record.label = "Рабочий"
        _ = await client(server).refreshReport(record, profileCount: 1, label: record.label, wall: time("2026-11-01T11:00:00Z"),
                                               uptime: 4_600)
        XCTAssertEqual(body(try XCTUnwrap(server.requests.last))["label"] as? String, "Рабочий")
    }

    func testActivatingWithASessionStoresTheDeviceAndTheServersTime() async throws {
        let server = FakeServer { _ in self.activation(self.document(plan: "trial"), serverTime: "2026-11-01T12:00:00Z") }
        let session = AccountSession(token: ServerToken("lms_session"), expiresAt: nil, accountID: "a", idleTimeoutSeconds: 604_800)
        let result = await client(server).activate(.session(session.token), label: "Рабочий", profileCount: 3, record: AccountRecord(),
                                                   session: session, wall: time("2026-11-01T10:00:00Z"), uptime: 500)
        let activation = try result.get()
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.path, "/v1/devices/activate")
        XCTAssertEqual(request.bearer?.unredacted(), "lms_session")
        let sent = body(request)
        XCTAssertEqual(sent["machineID"] as? String, machineID)
        XCTAssertEqual(sent["label"] as? String, "Рабочий")
        XCTAssertEqual(sent["profileCount"] as? Int, 3)
        XCTAssertEqual(sent["appVersion"] as? String, "1.2.0 (120)")
        XCTAssertNil(sent["key"])
        let record = activation.record
        XCTAssertTrue(record.isSignedIn)
        XCTAssertEqual(record.deviceID, deviceID)
        XCTAssertEqual(record.code, "B119")
        XCTAssertEqual(record.deviceToken?.unredacted(), "lmd_device_token")
        XCTAssertEqual(record.signedInWith, .email)
        XCTAssertEqual(record.session?.sessionToken?.unredacted(), "lms_session")
        XCTAssertEqual(record.lastSuccessAt, time("2026-11-01T12:00:00Z"))
        XCTAssertEqual(record.clock, EffectiveClock(floorTime: time("2026-11-01T12:00:00Z"), floorUptime: 500))
        XCTAssertTrue(activation.trialStarted)
        XCTAssertEqual(activation.clockSkew, 7_200, "this Mac's clock two hours behind the server's")
    }

    func testActivatingWithAKeySendsTheKeyAndNoAuthorization() async throws {
        let server = FakeServer { _ in self.activation(self.document()) }
        let key = try XCTUnwrap(AccountKey(typed: "lmk 0123 4567 89ab cdef ghjk mnmt"))
        let result = await client(server).activate(.key(key), label: "", profileCount: 0, record: AccountRecord(),
                                                   wall: time("2026-11-01T10:00:00Z"), uptime: 1)
        let record = try result.get().record
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertNil(request.bearer)
        XCTAssertEqual(body(request)["key"] as? String, "LMK-0123-4567-89AB-CDEF-GHJK-MNMT", "the canonical form")
        XCTAssertEqual(record.signedInWith, .key)
        XCTAssertNil(record.session)
        // The key is not in the account's file.
        let file = String(decoding: try JSONCoding.encoder.encode(record), as: UTF8.self)
        XCTAssertFalse(file.contains("0123-4567"))
        XCTAssertFalse(file.contains("01234567"))
    }

    func testAnActivationWhoseDocumentDoesNotPassDidNotHappen() async {
        for (document, expected) in [(document(device: "00000000-0000-0000-0000-000000000000"), EntitlementCheck.wrongDevice),
                                     (document(version: 2), .newerVersion),
                                     (document(signer: Curve25519.Signing.PrivateKey()), .badSignature)] {
            let server = FakeServer { _ in self.activation(document) }
            let result = await client(server).activate(.session(ServerToken("lms_s")), label: "", profileCount: 0, record: AccountRecord(),
                                                       wall: Date(), uptime: 1)
            guard case .failure(.document(let check)) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(check, expected)
        }
    }

    func testAFullLicenseNamesItsMacsToUnlink() async {
        let server = FakeServer { _ in
            self.error(409, "device_limit_reached", ["devices": [["deviceID": "d1", "code": "A7F3", "label": "Рабочий", "lastSeenAt": "2026-10-31T09:00:00Z",
                                                                    "profileCount": 7, "mine": true],
                                                                   ["deviceID": "d2", "code": "3KQ9"]],
                                                       "unlinkAvailableAt": NSNull(), "unlinkCooldownSeconds": 604_800, "offlineWorkSeconds": 604_800])
        }
        let result = await client(server).activate(.session(ServerToken("lms_s")), label: "", profileCount: 0, record: AccountRecord(),
                                                   wall: Date(), uptime: 1)
        guard case .failure(.server(let error)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(error.code, "device_limit_reached")
        XCTAssertEqual(error.devices?.map(\.code), ["A7F3", "3KQ9"], "a device without a label still reads")
        XCTAssertNil(error.unlinkAvailableAt)
        XCTAssertEqual(error.offlineWorkSeconds, 604_800)
    }

    // MARK: Refresh (§6.2, §9.3, §9.4)

    func testWhatIsNotTheServersAnswerChangesNothing() async throws {
        let record = try await signedIn()
        let answers: [(String, () throws -> AccountResponse)] = [
            ("no network", { throw NoNetwork() }),
            ("5xx", { self.error(503, "internal") }),
            ("408", { AccountResponse(status: 408, body: Data()) }),
            ("a captive portal's 200", { AccountResponse(status: 200, body: Data("<html><body>Sign in to the Wi-Fi</body></html>".utf8)) }),
            ("404 page not found", { AccountResponse(status: 404, body: Data("404 page not found".utf8)) }),
            ("another 4xx", { self.error(400, "invalid_request", ["field": "machineID"]) }),
            ("a changed document", { self.ok(["entitlement": self.document(signer: Curve25519.Signing.PrivateKey()), "serverTime": "2026-11-02T10:00:00Z"]) }),
            ("another device's document", { self.ok(["entitlement": self.document(device: "00000000-0000-0000-0000-000000000000"), "serverTime": "2026-11-02T10:00:00Z"]) }),
        ]
        for (what, answer) in answers {
            let server = FakeServer { _ in try answer() }
            let (after, result) = await client(server).refresh(record, profileCount: 2, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
            XCTAssertEqual(result, .unreachable(retryAfter: nil), what)
            XCTAssertEqual(after, record, what)
        }
    }

    func testARateLimitIsUnreachableWithItsDelay() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in self.error(429, "rate_limited", retryAfter: "120") }
        let (after, result) = await client(server).refresh(record, profileCount: 2, wall: Date(), uptime: 2)
        XCTAssertEqual(result, .unreachable(retryAfter: 120))
        XCTAssertEqual(after, record)
    }

    func testARefreshSendsTheDeviceTokenAndStoresTheNewDocument() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in
            self.ok(["entitlement": self.document(periodEnds: "2026-12-31T00:00:00Z", issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let (after, result) = await client(server).refresh(record, profileCount: 4, wall: time("2026-11-02T10:01:00Z"), uptime: 3_000)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.path, "/v1/device/entitlement")
        XCTAssertEqual(request.bearer?.unredacted(), "lmd_device_token")
        XCTAssertEqual(body(request)["profileCount"] as? Int, 4)
        XCTAssertNil(body(request)["label"], "no label in a refresh (§6.2)")
        XCTAssertEqual(result, .accepted(paymentReceived: true), "the paid period moved on")
        XCTAssertEqual(after.lastSuccessAt, time("2026-11-02T10:00:00Z"))
        XCTAssertNil(after.clockSkewSeconds)
        let state = LicenseState.of(after, keys: keys, machineID: machineID, at: time("2026-11-02T10:01:00Z"))
        XCTAssertEqual(state.entitlement?.periodEndsAt, time("2026-12-31T00:00:00Z"))
        // The same period again: no payment.
        let again = FakeServer { _ in self.ok(["entitlement": self.document(periodEnds: "2026-12-31T00:00:00Z"), "serverTime": "2026-11-02T11:00:00Z"]) }
        let (_, second) = await client(again).refresh(after, profileCount: 4, wall: Date(), uptime: 1)
        XCTAssertEqual(second, .accepted(paymentReceived: false))
    }

    func testAWorseDocumentReplacesTheBetterOne() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in
            self.ok(["entitlement": self.document(status: "export_only", reason: "period_ended", periodEnds: "2026-11-01T11:00:00Z",
                                                  issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let (after, result) = await client(server).refresh(record, profileCount: 2, wall: time("2026-11-02T10:00:00Z"), uptime: 2)
        XCTAssertEqual(result, .accepted(paymentReceived: false))
        let state = LicenseState.of(after, keys: keys, machineID: machineID, at: time("2026-11-02T10:00:00Z"))
        XCTAssertEqual(state.mode, .exportOnly)
        XCTAssertEqual(state.banners, [.periodEnded(owner: true, endedAt: time("2026-11-01T11:00:00Z"))])
    }

    func testTheServerSignsThisMacOutOnlyWithItsTwoFinalAnswers() async throws {
        let record = try await signedIn()
        for (response, reason) in [(error(401, "device_revoked"), SignedOutReason.deviceRevoked),
                                   (error(409, "machine_mismatch"), .machineMismatch)] {
            let server = FakeServer { _ in response }
            let (after, result) = await client(server).refresh(record, profileCount: 2, wall: Date(), uptime: 2)
            XCTAssertEqual(result, .signedOut(reason))
            XCTAssertFalse(after.isSignedIn)
            XCTAssertNil(after.entitlement)
            let state = LicenseState.of(after, keys: keys, machineID: machineID, at: time("2026-11-02T10:00:00Z"))
            XCTAssertEqual(state.mode, .notSignedIn)
            XCTAssertEqual(state.banners.first?.rank, reason == .deviceRevoked ? 1 : 2)
            XCTAssertEqual(state.banners.count, 1, "the reason, not \"sign in\" besides")
        }
        // A 401 of another code does not sign out: the session's, say, is not the device's.
        let server = FakeServer { _ in self.error(401, "unauthorized") }
        let (after, result) = await client(server).refresh(record, profileCount: 2, wall: Date(), uptime: 2)
        XCTAssertEqual(result, .unreachable(retryAfter: nil))
        XCTAssertEqual(after, record)
    }

    func testADocumentThisAppCannotJudgeKeepsTheOldOneAndSaysUpdate() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in self.ok(["entitlement": self.document(version: 2), "serverTime": "2026-11-02T10:00:00Z"]) }
        let (after, result) = await client(server).refresh(record, profileCount: 2, wall: Date(), uptime: 2)
        XCTAssertEqual(result, .appOutdated)
        XCTAssertTrue(after.appOutdated)
        XCTAssertEqual(after.entitlement, record.entitlement, "the old document stays")
        XCTAssertEqual(after.lastSuccessAt, record.lastSuccessAt, "the license was not checked")
        // Full by the old document, then GRACE saying "update", then export-only.
        func state(_ t: String) -> LicenseState { LicenseState.of(after, keys: keys, machineID: machineID, at: time(t)) }
        XCTAssertEqual(state("2026-11-03T00:00:00Z").banners, [.appOutdated])
        XCTAssertEqual(state("2026-11-06T00:00:00Z").banners.first,
                       .grace(outdated: true, lastSuccessAt: time("2026-11-01T10:00:00Z"), until: time("2026-11-08T10:00:00Z")))
        XCTAssertFalse(state("2026-11-06T00:00:00Z").banners.contains(.appOutdated), "GRACE's text says it already")
        // An accepted document clears it.
        let fresh = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        let (cleared, _) = await client(fresh).refresh(after, profileCount: 2, wall: Date(), uptime: 3)
        XCTAssertFalse(cleared.appOutdated)
    }

    // MARK: Without the server (§9.2, §8.3)

    /// The owner's rule: without the network the app works the whole offline grace and says how
    /// much is left — never "no license" at the first break.
    func testWithoutTheServerTheMacWorksTheWholeGraceAndSaysUntilWhen() async throws {
        var record = try await signedIn()
        let silent = FakeServer { _ in throw NoNetwork() }
        let start = time("2026-11-01T10:00:00Z")
        var uptime: TimeInterval = 1_000
        var modes: [LicenseMode] = []
        for hours in stride(from: 0.0, through: 200, by: 6) {
            let wall = start.addingTimeInterval(hours * 3_600)
            uptime = 1_000 + hours * 3_600
            let (after, result) = await client(silent).refresh(record, profileCount: 2, wall: wall, uptime: uptime)
            XCTAssertEqual(result, .unreachable(retryAfter: nil))
            record = after
            var clock = try XCTUnwrap(record.clock)
            let t = clock.now(wall: wall, uptime: uptime)
            let state = LicenseState.of(record, keys: keys, machineID: machineID, at: t)
            modes.append(state.mode)
            if state.mode.allowsWork {
                XCTAssertEqual(state.worksWithoutServerUntil, time("2026-11-08T10:00:00Z"), "\(hours) h")
            }
        }
        // 4 days full, 3 days grace, then export-only — and nothing in between.
        XCTAssertEqual(modes.prefix(16).allSatisfy { $0 == .full }, true)
        XCTAssertEqual(modes[16..<28].allSatisfy { $0 == .grace }, true)
        XCTAssertEqual(modes[28...].allSatisfy { $0 == .exportOnly }, true)
        XCTAssertEqual(modes.count, 34)
    }

    func testSettingTheClockBackDoesNotStretchTheGrace() async throws {
        let record = try await signedIn()
        var clock = try XCTUnwrap(record.clock)
        // Eight days of uptime pass; the clock is set back to the day of the activation.
        let t = clock.now(wall: time("2026-11-01T10:00:00Z"), uptime: 1_000 + 8 * 86_400)
        XCTAssertEqual(LicenseState.of(record, keys: keys, machineID: machineID, at: t).mode, .exportOnly)
    }

    func testTheDocumentCopiedToAnotherMacDoesNotWorkThere() async throws {
        let record = try await signedIn()
        let otherMac = MachineID.compute(platformUUID: "00000000-0000-0000-0000-000000000001")
        let state = LicenseState.of(record, keys: keys, machineID: otherMac, at: time("2026-11-02T10:00:00Z"))
        XCTAssertEqual(state.check, .wrongDevice)
        XCTAssertEqual(state.mode, .exportOnly)
    }

    // MARK: Signing out (§6.3)

    func testSigningOutHappensHereWhateverTheServerSays() async throws {
        let record = try await signedIn()
        for (answer, confirmed) in [({ () throws -> AccountResponse in AccountResponse(status: 204, body: Data()) }, true),
                                    ({ self.error(401, "device_revoked") }, true),
                                    ({ throw NoNetwork() }, false)] {
            let server = FakeServer { request in
                if request.path == "/v1/auth/logout" { return AccountResponse(status: 204, body: Data()) }
                return try answer()
            }
            let (after, outcome) = await client(server).signOut(record)
            XCTAssertEqual(outcome, .signedOut(confirmed: confirmed))
            XCTAssertFalse(after.isSignedIn)
            XCTAssertNil(after.entitlement)
            XCTAssertNil(after.session)
            XCTAssertNil(after.signedOutReason, "signing out is the person's own: no revocation banner")
            XCTAssertEqual(server.requests.map(\.path), ["/v1/device", "/v1/auth/logout"])
            XCTAssertEqual(server.requests.first?.method, .delete)
            XCTAssertEqual(server.requests.first?.bearer?.unredacted(), "lmd_device_token")
        }
    }

    // MARK: Devices

    func testTheDevicesListReadsTheSessionsAndTheKeysAnswers() async throws {
        let list: [String: Any] = ["devices": [["deviceID": deviceID, "code": "B119", "label": "", "mine": true]],
                                   "limit": 3, "used": 1, "unlinkAvailableAt": NSNull(), "unlinkCooldownSeconds": 604_800, "offlineWorkSeconds": 604_800]
        var keyed = list
        keyed["license"] = ["plan": "pro"]
        let server = FakeServer { request in request.path == "/v1/account/devices" ? self.ok(list) : self.ok(keyed) }
        let bySession = try await client(server).devices(.session(ServerToken("lms_s"))).get()
        XCTAssertEqual(bySession.devices.map(\.code), ["B119"])
        let key = try XCTUnwrap(AccountKey(typed: "LMK-0123-4567-89AB-CDEF-GHJK-MNMT"))
        let byKey = try await client(server).devices(.key(key)).get()
        XCTAssertEqual(byKey, bySession)
        XCTAssertEqual(server.requests.last?.method, .post, "the key goes in a body, never in an address")
        XCTAssertFalse(server.requests.last?.path.contains("LMK") ?? true)
        // Unlinking one already unlinked is done.
        let gone = FakeServer { _ in self.error(404, "not_found") }
        let unlinked = await client(gone).unlink(deviceID: "d2", .session(ServerToken("lms_s")))
        XCTAssertNoThrow(try unlinked.get())
        let cooling = FakeServer { _ in self.error(429, "unlink_cooldown", ["availableAt": "2026-11-08T09:00:00Z"]) }
        let refused = await client(cooling).unlink(deviceID: "d2", .session(ServerToken("lms_s")))
        guard case .failure(.server(let error)) = refused else { return XCTFail("\(refused)") }
        XCTAssertEqual(error.availableAt, time("2026-11-08T09:00:00Z"))
    }

    /// iPhones in the list (CONTRACT §4.3): told apart by `platform`, with their own count; a device
    /// of a server before iPhones (no `platform`) is a Mac.
    func testTheDevicesListTellsIPhonesFromMacs() async throws {
        let list: [String: Any] = [
            "devices": [["deviceID": "m1", "code": "B119", "label": "Studio", "platform": "mac"],
                        ["deviceID": "p1", "code": "K7Q2", "label": "", "platform": "ios"],
                        ["deviceID": "m2", "code": "3KQ9"]],
            "limit": 3, "used": 2, "phoneLimit": 3, "phonesUsed": 1, "unlinkAvailableAt": "2026-11-20T09:00:00Z"]
        let server = FakeServer { _ in self.ok(list) }
        let devices = try await client(server).devices(.session(ServerToken("lms_s"))).get()
        XCTAssertEqual(devices.macs.map(\.code), ["B119", "3KQ9"])
        XCTAssertEqual(devices.phones.map(\.code), ["K7Q2"])
        XCTAssertEqual(devices.devices.map(\.isPhone), [false, true, false])
        XCTAssertEqual([devices.phoneLimit, devices.phonesUsed], [3, 1])
        XCTAssertEqual(devices.unlinkAvailableAt, time("2026-11-20T09:00:00Z"), "the Macs' pause, which an iPhone's unlink is not held by")
        // A platform of another type is left empty, as any odd field: the device reads as a Mac.
        let odd = try JSONDecoder().decode(AccountDevice.self, from: Data("{\"deviceID\": \"x\", \"platform\": 7}".utf8))
        XCTAssertFalse(odd.isPhone)
    }

    // MARK: A purchase without registration: an email, a new key (§11.1)

    private let keyText = "LMK-0123-4567-89AB-CDEF-GHJK-MNMT"
    private let codeText = "LPC-0123-4567-89AB-CDEF-GHSY"

    private func answer(_ status: Int, _ object: [String: Any]) -> AccountResponse {
        AccountResponse(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }

    func testTheKeysViewOfItsLicenseSaysWhetherAnEmailIsLinked() async throws {
        let key = try XCTUnwrap(AccountKey(typed: keyText))
        let linked = FakeServer { _ in self.ok(["devices": [Any](), "limit": 2, "used": 1, "emailLinked": true, "license": ["plan": "personal"]]) }
        let byKey = try await client(linked).devices(.key(key)).get()
        XCTAssertEqual(byKey.emailLinked, true)
        // The session's list has no such field: nothing is said.
        let session = FakeServer { _ in self.ok(["devices": [Any](), "limit": 2, "used": 1]) }
        let bySession = try await client(session).devices(.session(ServerToken("lms_s"))).get()
        XCTAssertNil(bySession.emailLinked)
    }

    func testLinkingAnEmailSendsTheKeyAndThePurchaseCodeInTheBodyAndReadsTheLetter() async throws {
        let key = try XCTUnwrap(AccountKey(typed: keyText.lowercased()))
        let code = try XCTUnwrap(PurchaseCode(typed: "lpc 0123 4567 89ab cdef ghsy"))
        let server = FakeServer { request in
            request.path == "/v1/anonymous/email"
                ? self.answer(202, ["status": "check_email", "codeValidSeconds": 900, "codeAttempts": 5])
                : self.answer(201, ["sessionToken": "lms_linked", "expiresAt": "2026-12-01T10:00:00Z", "accountID": "a", "idleTimeoutSeconds": 604_800])
        }
        let sent = try await client(server).linkEmail(key: key, purchaseCode: code, email: "anna@example.com", password: "a long password", locale: "ru").get()
        XCTAssertEqual(sent, AccountAPI.CodeSent(codeValidSeconds: 900, codeAttempts: 5))
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.path, "/v1/anonymous/email", "the key and the code in the body, never in the address")
        XCTAssertNil(request.bearer)
        let fields = body(request)
        XCTAssertEqual(fields["key"] as? String, keyText, "the canonical form")
        XCTAssertEqual(fields["purchaseCode"] as? String, codeText, "the canonical form")
        XCTAssertEqual(fields["email"] as? String, "anna@example.com")
        XCTAssertEqual(fields["password"] as? String, "a long password")
        XCTAssertEqual(fields["locale"] as? String, "ru")
        let session = try await client(server).confirmEmail(key: key, email: "anna@example.com", code: "424242").get()
        XCTAssertEqual(session.token.unredacted(), "lms_linked")
        XCTAssertEqual(session.idleTimeoutSeconds, 604_800)
        let confirm = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(confirm.path, "/v1/anonymous/email/confirm")
        XCTAssertEqual(body(confirm)["key"] as? String, keyText)
        XCTAssertEqual(body(confirm)["code"] as? String, "424242")
        XCTAssertNil(body(confirm)["purchaseCode"], "the purchase code is sent once, with the request it proves")
        // Not the letter's answer: not the server's.
        let odd = FakeServer { _ in self.answer(202, ["status": "something else"]) }
        let oddAnswer = await client(odd).linkEmail(key: key, purchaseCode: code, email: "a@b.c", password: "a long password", locale: nil)
        guard case .failure(.unreachable) = oddAnswer else { return XCTFail("an answer that is not check_email was taken: \(oddAnswer)") }
        // The server's refusals, by code.
        for (status, refusal) in [(403, "proof_refused"), (409, "email_already_linked"), (404, "key_not_found"), (429, "letters_busy")] {
            let refusing = FakeServer { _ in self.error(status, refusal) }
            let refused = await client(refusing).linkEmail(key: key, purchaseCode: code, email: "a@b.c", password: "a long password", locale: nil)
            guard case .failure(.server(let error)) = refused else { return XCTFail("\(refusal): \(refused)") }
            XCTAssertEqual(error.code, refusal)
        }
    }

    func testReplacingTheKeyProvesItAsAskedAndReadsTheNewKey() async throws {
        let key = try XCTUnwrap(AccountKey(typed: keyText))
        let code = try XCTUnwrap(PurchaseCode(typed: codeText))
        let newKey = "LMK-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZWB"
        let server = FakeServer { _ in self.ok(["key": newKey.lowercased()]) }
        let byPurchase = try await client(server).replaceKey(.purchase(key, code)).get()
        XCTAssertEqual(byPurchase.unredacted(), newKey, "read as any key is, kept in canonical form")
        let anonymous = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(anonymous.path, "/v1/anonymous/key/replace")
        XCTAssertNil(anonymous.bearer)
        XCTAssertEqual(body(anonymous)["key"] as? String, keyText)
        XCTAssertEqual(body(anonymous)["purchaseCode"] as? String, codeText)
        _ = try await client(server).replaceKey(.account(session: ServerToken("lms_s"), password: "the password")).get()
        let account = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(account.path, "/v1/account/key/replace")
        XCTAssertEqual(account.bearer?.unredacted(), "lms_s")
        XCTAssertEqual(body(account)["password"] as? String, "the password")
        XCTAssertNil(body(account)["key"])
        // A key that does not read is not the server's answer.
        let garbled = FakeServer { _ in self.ok(["key": "LMK-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZWC"]) }
        let garbledAnswer = await client(garbled).replaceKey(.purchase(key, code))
        guard case .failure(.unreachable) = garbledAnswer else { return XCTFail("a garbled key was taken") }
        let noKey = FakeServer { _ in self.error(409, "no_key") }
        let noKeyAnswer = await client(noKey).replaceKey(.account(session: ServerToken("lms_s"), password: "p"))
        guard case .failure(.server(let error)) = noKeyAnswer else { return XCTFail("no_key") }
        XCTAssertEqual(error.code, "no_key")
    }

    func testTheKeysRetrievalTimeComesFromThePlans() async throws {
        let server = FakeServer { _ in self.ok(["plans": [Any](), "withoutRegistration": ["plans": ["personal", "pro"], "keyRetrievalSeconds": 2_592_000]]) }
        let seconds = try await client(server).keyRetrievalSeconds().get()
        XCTAssertEqual(seconds, 2_592_000)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.path, "/v1/plans")
        XCTAssertNil(request.bearer)
        // Without the number, no number: the screen says the server did not answer (§17.1).
        let without = FakeServer { _ in self.ok(["plans": [Any]()]) }
        let none = await client(without).keyRetrievalSeconds()
        guard case .failure(.unreachable) = none else { return XCTFail("a number was made up: \(none)") }
    }

    func testAnActivationForgetsWhetherAnEmailWasLinkedUntilTheKeysViewSaysAgain() async throws {
        let server = FakeServer { _ in self.activation(self.document()) }
        var record = AccountRecord()
        record.emailLinked = true
        let key = try XCTUnwrap(AccountKey(typed: keyText))
        let activated = try await client(server).activate(.key(key), label: "", profileCount: 0, record: record,
                                                          wall: time("2026-11-01T10:00:00Z"), uptime: 1).get().record
        XCTAssertNil(activated.emailLinked, "another key may be another purchase: no letter is promised until the server says")
    }
    // MARK: Signing in with the letter's code (§5.2, v2026.11.04)

    private func client(_ server: FakeServer, at now: Date) -> LicenseClient {
        var made = self.client(server)
        made.now = { now }
        return made
    }

    func testASignInThatWaitsForTheLettersCodeIsACodeNotAnUnreachableServer() async throws {
        let server = FakeServer { request in
            self.answer(202, ["status": "check_email", "codeValidSeconds": 900, "codeAttempts": 5, "challenge": "lmc_challenge",
                              "codeExpiresAt": "2026-11-02T09:15:00Z", "codeSentAt": "2026-11-02T09:00:00Z",
                              "resendAvailableAt": "2026-11-02T09:01:00Z", "resendsLeft": 3])
        }
        let answer = await client(server).login(email: "anna@example.com", password: "correct horse battery")
        guard case .code(let code) = try answer.get() else { return XCTFail("\(answer)") }
        XCTAssertEqual(code.challenge?.unredacted(), "lmc_challenge")
        XCTAssertEqual(code.codeAttempts, 5)
        XCTAssertEqual(code.codeSentAt, time("2026-11-02T09:00:00Z"))
        XCTAssertEqual(code.codeExpiresAt, time("2026-11-02T09:15:00Z"))
        XCTAssertEqual(code.resendAvailableAt, time("2026-11-02T09:01:00Z"))
        XCTAssertEqual(code.resendsLeft, 3)
        XCTAssertTrue(code.canResend)
        XCTAssertFalse(code.resendsUsed)
        // The challenge never says itself.
        XCTAssertFalse("\(code)".contains("lmc_challenge"), "\(code)")
        XCTAssertFalse(String(reflecting: code).contains("lmc_challenge"))
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.path, "/v1/auth/login")
        XCTAssertNil(body(request)["robotToken"], "no robot check unless the server asked for one")
        // A 200 is the session, as before.
        let signedIn = FakeServer { _ in self.ok(["sessionToken": "lms_s", "expiresAt": "2026-12-01T00:00:00Z", "accountID": "a", "idleTimeoutSeconds": 604_800]) }
        guard case .session(let session) = try await client(signedIn).login(email: "a@example.com", password: "p").get() else { return XCTFail() }
        XCTAssertEqual(session.token.unredacted(), "lms_s")
    }

    /// v2026.11.02 — on the server now, and after a rollback — sends no challenge and no times: the
    /// code's screen still works, counted from when its answer came, and offers no resend.
    func testAnOlderServersCodeIsCountedFromItsAnswerWithoutAResend() async throws {
        let now = time("2026-11-02T09:00:30Z")
        let server = FakeServer { _ in self.answer(202, ["status": "check_email", "codeValidSeconds": 900, "codeAttempts": 5]) }
        guard case .code(let code) = try await client(server, at: now).login(email: "a@example.com", password: "p").get() else { return XCTFail() }
        XCTAssertNil(code.challenge)
        XCTAssertEqual(code.codeSentAt, now)
        XCTAssertEqual(code.codeExpiresAt, now.addingTimeInterval(900))
        XCTAssertFalse(code.canResend)
        XCTAssertFalse(code.resendsUsed, "no resend at all is not \"every resend spent\"")
        // A 202 that is not the code's: not the server's answer.
        let odd = FakeServer { _ in self.answer(202, ["status": "something_else"]) }
        let oddAnswer = await client(odd).login(email: "a@example.com", password: "p")
        XCTAssertEqual(oddAnswer, .failure(.unreachable))
    }

    func testTheRobotChecksTokenGoesWithTheSignInAskedForIt() async throws {
        let server = FakeServer { _ in self.error(403, "robot_check") }
        let refused = await client(server).login(email: "a@example.com", password: "p")
        guard case .failure(.server(let error)) = refused else { return XCTFail("\(refused)") }
        XCTAssertEqual(error.code, "robot_check")
        _ = await client(server).login(email: "a@example.com", password: "p", robotToken: "0.token")
        XCTAssertEqual(body(try XCTUnwrap(server.requests.last))["robotToken"] as? String, "0.token")
    }

    func testTheCodeIsConfirmedAndSentAgainByItsChallenge() async throws {
        let confirm = FakeServer { _ in self.ok(["sessionToken": "lms_code", "expiresAt": "2026-12-01T00:00:00Z", "accountID": "a", "idleTimeoutSeconds": 604_800]) }
        let session = try await client(confirm).confirmLogin(email: "anna@example.com", code: "123456", challenge: ServerToken("lmc_attempt")).get()
        XCTAssertEqual(session.token.unredacted(), "lms_code")
        let confirmRequest = try XCTUnwrap(confirm.requests.first)
        XCTAssertEqual(confirmRequest.path, "/v1/auth/login/confirm")
        XCTAssertEqual(body(confirmRequest)["email"] as? String, "anna@example.com")
        XCTAssertEqual(body(confirmRequest)["code"] as? String, "123456")
        // The attempt's challenge goes with its code (SRV-03 of the security audit): the server takes
        // a code only from whoever has it. A server without challenges: the code goes alone.
        XCTAssertEqual(body(confirmRequest)["challenge"] as? String, "lmc_attempt")
        _ = await client(confirm).confirmLogin(email: "anna@example.com", code: "123456", challenge: nil)
        XCTAssertNil(body(try XCTUnwrap(confirm.requests.last))["challenge"])

        let resend = FakeServer { _ in
            self.answer(202, ["status": "check_email", "codeValidSeconds": 900, "codeAttempts": 4, "challenge": "lmc_challenge",
                              "codeExpiresAt": "2026-11-02T09:15:00Z", "codeSentAt": "2026-11-02T09:02:00Z",
                              "resendAvailableAt": NSNull(), "resendsLeft": 0])
        }
        let again = try await client(resend).resendLoginCode(ServerToken("lmc_challenge")).get()
        let resendRequest = try XCTUnwrap(resend.requests.first)
        XCTAssertEqual(resendRequest.path, "/v1/auth/login/resend")
        XCTAssertEqual(body(resendRequest)["challenge"] as? String, "lmc_challenge")
        XCTAssertNil(resendRequest.bearer)
        XCTAssertEqual(again.codeSentAt, time("2026-11-02T09:02:00Z"))
        XCTAssertFalse(again.canResend)
        XCTAssertTrue(again.resendsUsed, "the third resend spent: login.resends_used")

        // A resend's answer without the challenge keeps the attempt's: its resends are not lost.
        let bare = FakeServer { _ in
            self.answer(202, ["status": "check_email", "codeAttempts": 5, "codeExpiresAt": "2026-11-02T09:15:00Z",
                              "codeSentAt": "2026-11-02T09:03:00Z", "resendAvailableAt": "2026-11-02T09:04:00Z", "resendsLeft": 1])
        }
        let kept = try await client(bare).resendLoginCode(ServerToken("lmc_challenge")).get()
        XCTAssertEqual(kept.challenge?.unredacted(), "lmc_challenge")
        XCTAssertEqual(kept.resendsLeft, 1)
        XCTAssertTrue(kept.canResend)

        // Its refusals are the server's words, each by its code.
        for (status, code) in [(429, "resend_limit"), (429, "rate_limited"), (400, "login_expired")] {
            let refusing = FakeServer { _ in self.error(status, code, ["retryAfter": 40]) }
            let result = await client(refusing).resendLoginCode(ServerToken("lmc_challenge"))
            guard case .failure(.server(let error)) = result else { return XCTFail("\(code): \(result)") }
            XCTAssertEqual(error.code, code)
            XCTAssertEqual(error.retryAfter, 40)
        }
    }

    /// `503 server_busy` and `503 robot_check_unavailable` are the server's own answers (§3), with
    /// when to try again — not "unreachable"; any other 5xx still is. A refresh takes `server_busy` as
    /// unreachable, and waits as long as the server said.
    func testTheTwoBusyAnswersAreTheServersWordsAndARefreshWaitsThem() async throws {
        for code in ["server_busy", "robot_check_unavailable"] {
            let failure = AccountAPI.failure(of: error(503, code, retryAfter: "30"))
            guard case .server(let error)? = failure else { return XCTFail("\(code): \(String(describing: failure))") }
            XCTAssertEqual(error.code, code)
            XCTAssertEqual(error.retryAfter, 30)
        }
        XCTAssertEqual(AccountAPI.failure(of: error(503, "internal")), .unreachable)
        XCTAssertEqual(AccountAPI.failure(of: error(500, "server_busy")), .unreachable, "only a 503 says it")
        XCTAssertEqual(AccountAPI.failure(of: AccountResponse(status: 503, body: Data("<html>busy</html>".utf8))), .unreachable)

        let record = try await signedIn()
        let busy = FakeServer { _ in self.error(503, "server_busy", ["retryAfter": 45]) }
        let (after, result) = await client(busy).refresh(record, profileCount: 1, wall: Date(), uptime: 1)
        XCTAssertEqual(result, .unreachable(retryAfter: 45))
        XCTAssertEqual(after, record, "nothing changed")
    }

    // MARK: Signing out under the unlink cooldown (§6.3, F4)

    func testASignOutUnderTheCooldownLeavesThisMacAsItWas() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in self.error(429, "unlink_cooldown", ["availableAt": "2026-11-08T09:00:00Z"]) }
        let (after, outcome) = await client(server).signOut(record)
        XCTAssertEqual(outcome, .cooldown(availableAt: time("2026-11-08T09:00:00Z")))
        XCTAssertEqual(after, record, "token, document and session kept: this Mac works as before")
        XCTAssertTrue(after.isSignedIn)
        XCTAssertNotNil(after.session?.sessionToken)
        XCTAssertEqual(server.requests.map(\.path), ["/v1/device"], "the session is not logged out either")
        // Any other refusal still signs out here (the slot is freed when unlinked on the site).
        let other = FakeServer { request in
            request.path == "/v1/auth/logout" ? AccountResponse(status: 204, body: Data()) : self.error(429, "rate_limited", ["retryAfter": 60])
        }
        let (gone, signedOut) = await client(other).signOut(record)
        XCTAssertEqual(signedOut, .signedOut(confirmed: false))
        XCTAssertFalse(gone.isSignedIn)
    }

    func testTheCooldownIsWhatTheLastActivationOrRefreshSaid() async throws {
        let server = FakeServer { _ in
            self.ok(["device": ["deviceID": self.deviceID, "code": "B119", "label": "", "mine": true], "deviceToken": "lmd_device_token",
                     "entitlement": self.document(), "serverTime": "2026-11-01T10:00:00Z", "unlinkCooldownSeconds": 604_800])
        }
        let session = AccountSession(token: ServerToken("lms_session"), expiresAt: nil, accountID: "a", idleTimeoutSeconds: nil)
        let record = try await client(server).activate(.session(session.token), label: "", profileCount: 0, record: AccountRecord(),
                                                         session: session, wall: time("2026-11-01T10:00:00Z"), uptime: 1).get().record
        XCTAssertEqual(record.unlinkCooldownSeconds, 604_800)
        let refreshed = FakeServer { _ in
            self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z", "unlinkCooldownSeconds": 259_200])
        }
        let (after, _) = await client(refreshed).refresh(record, profileCount: 0, wall: time("2026-11-02T10:00:00Z"), uptime: 2)
        XCTAssertEqual(after.unlinkCooldownSeconds, 259_200)
        // A server back on v2026.11.02 says none, and its sign-out has none: none is assumed.
        let older = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-03T10:00:00Z"), "serverTime": "2026-11-03T10:00:00Z"]) }
        let (rolledBack, _) = await client(older).refresh(after, profileCount: 0, wall: time("2026-11-03T10:00:00Z"), uptime: 3)
        XCTAssertNil(rolledBack.unlinkCooldownSeconds)
        // An answer whose document this app cannot judge still says the server's cooldown.
        let newer = FakeServer { _ in self.ok(["entitlement": self.document(version: 2), "serverTime": "2026-11-03T10:00:00Z", "unlinkCooldownSeconds": 172_800]) }
        let (outdated, outdatedResult) = await client(newer).refresh(after, profileCount: 0, wall: time("2026-11-03T10:00:00Z"), uptime: 3)
        XCTAssertEqual(outdatedResult, .appOutdated)
        XCTAssertEqual(outdated.unlinkCooldownSeconds, 172_800)
        // A field that does not read leaves the cooldown unknown, not the answer.
        let odd = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-03T10:00:00Z"), "serverTime": "2026-11-03T10:00:00Z", "unlinkCooldownSeconds": "a week"]) }
        let (oddRecord, oddResult) = await client(odd).refresh(after, profileCount: 0, wall: time("2026-11-03T10:00:00Z"), uptime: 3)
        XCTAssertEqual(oddResult, .accepted(paymentReceived: false))
        XCTAssertNil(oddRecord.unlinkCooldownSeconds)
    }

    // MARK: Renewals that say what they are, and why they failed (the owner, 3 November)

    func testARenewalCarriesTheLabelTheProfilesAndTheVersion() async throws {
        let record = try await signedIn()
        let server = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        let report = await client(server).refreshReport(record, profileCount: 3, label: "Mac of the check",
                                                        wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(report.result, .accepted(paymentReceived: false))
        XCTAssertNil(report.failure)
        XCTAssertFalse(report.labelRefused)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.path, "/v1/device/entitlement")
        let sent = body(request)
        XCTAssertEqual(sent["label"] as? String, "Mac of the check")
        XCTAssertEqual(sent["profileCount"] as? Int, 3)
        XCTAssertEqual(sent["appVersion"] as? String, "1.2.0 (120)")
        XCTAssertEqual(sent["machineID"] as? String, machineID)
        // Without a label, none is sent: the request of the contract as it was.
        let plain = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        _ = await client(plain).refresh(record, profileCount: 3, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertNil(body(try XCTUnwrap(plain.requests.first))["label"])
    }

    func testAServerThatRefusesTheLabelGetsTheRenewalWithoutIt() async throws {
        let record = try await signedIn()
        let server = FakeServer { request in
            if self.body(request)["label"] != nil { return self.error(400, "invalid_request", ["field": "label"]) }
            return self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let report = await client(server).refreshReport(record, profileCount: 3, label: "Mac", wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(report.result, .accepted(paymentReceived: false))
        XCTAssertTrue(report.labelRefused)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertNil(body(server.requests[1])["label"])
        XCTAssertEqual(body(server.requests[1])["profileCount"] as? Int, 3)
        // A 400 to a renewal without a label is the server's answer, said as such: not tried again.
        let refusing = FakeServer { _ in self.error(400, "invalid_request") }
        let plain = await client(refusing).refreshReport(record, profileCount: 3, label: nil, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(refusing.requests.count, 1)
        XCTAssertFalse(plain.labelRefused)
        XCTAssertEqual(plain.failure, .server(status: 400, code: "invalid_request"))
    }

    // MARK: The tokens of synced profiles (CONTRACT §6.2, "Метки синхронизируемых профилей")

    func testARenewalCarriesTheSyncedProfilesTokensAndGoesWithoutThemWhenRefused() async throws {
        let record = try await signedIn()
        let tokens = ["750d110fc23ef5dbfb2a9b045c3711ed", "762689ee39937d3d5157669683d983b1"]
        let server = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        let report = await client(server).refreshReport(record, profileCount: 3, label: "Mac", profileTokens: tokens,
                                                        wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(report.result, .accepted(paymentReceived: false))
        XCTAssertFalse(report.tokensRefused)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(body(server.requests[0])["profileTokens"] as? [String], tokens)
        XCTAssertEqual(body(server.requests[0])["profileCount"] as? Int, 3)

        // Without sync there is no field: the request as it was.
        let plain = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        _ = await client(plain).refreshReport(record, profileCount: 3, label: "Mac", wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertNil(body(try XCTUnwrap(plain.requests.first))["profileTokens"])

        // More tokens than profiles is refused by the server: the field is left out here.
        let fewer = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"]) }
        _ = await client(fewer).refreshReport(record, profileCount: 1, label: nil, profileTokens: tokens, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertNil(body(try XCTUnwrap(fewer.requests.first))["profileTokens"])
        XCTAssertEqual(body(try XCTUnwrap(fewer.requests.first))["profileCount"] as? Int, 1)

        // Refused for the tokens, there was no renewal: again without them, the label kept.
        let refusing = FakeServer { request in
            if self.body(request)["profileTokens"] != nil { return self.error(400, "invalid_request", ["field": "profileTokens"]) }
            return self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let refused = await client(refusing).refreshReport(record, profileCount: 3, label: "Mac", profileTokens: tokens,
                                                           wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(refused.result, .accepted(paymentReceived: false))
        XCTAssertTrue(refused.tokensRefused)
        XCTAssertFalse(refused.labelRefused)
        XCTAssertEqual(refusing.requests.count, 2)
        XCTAssertNil(body(refusing.requests[1])["profileTokens"])
        XCTAssertEqual(body(refusing.requests[1])["label"] as? String, "Mac")

        // Refused for the label (an older server), the tokens stay in the second request.
        let labelRefusing = FakeServer { request in
            if self.body(request)["label"] != nil { return self.error(400, "invalid_request", ["field": "label"]) }
            return self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let kept = await client(labelRefusing).refreshReport(record, profileCount: 3, label: "Mac", profileTokens: tokens,
                                                             wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertTrue(kept.labelRefused)
        XCTAssertFalse(kept.tokensRefused)
        XCTAssertEqual(body(labelRefusing.requests[1])["profileTokens"] as? [String], tokens)
        XCTAssertNil(body(labelRefusing.requests[1])["label"])
    }

    func testAServerThatTakesNeitherTheLabelNorTheTokensGetsThePlainRenewal() async throws {
        let record = try await signedIn()
        let tokens = ["750d110fc23ef5dbfb2a9b045c3711ed"]
        // It names the label first, and the tokens once the label is gone.
        let server = FakeServer { request in
            if self.body(request)["label"] != nil { return self.error(400, "invalid_request", ["field": "label"]) }
            if self.body(request)["profileTokens"] != nil { return self.error(400, "invalid_request", ["field": "profileTokens"]) }
            return self.ok(["entitlement": self.document(issued: "2026-11-02T10:00:00Z"), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let report = await client(server).refreshReport(record, profileCount: 3, label: "Mac", profileTokens: tokens,
                                                        wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(report.result, .accepted(paymentReceived: false))
        XCTAssertTrue(report.labelRefused)
        XCTAssertTrue(report.tokensRefused)
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertNil(body(server.requests[2])["label"])
        XCTAssertNil(body(server.requests[2])["profileTokens"])

        // A 400 that is about neither, with or without the label: not "the label was refused".
        let refusing = FakeServer { _ in self.error(400, "invalid_request", ["field": "machineID"]) }
        let other = await client(refusing).refreshReport(record, profileCount: 3, label: "Mac", profileTokens: tokens,
                                                         wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertFalse(other.labelRefused)
        XCTAssertFalse(other.tokensRefused)
        XCTAssertEqual(other.failure, .server(status: 400, code: "invalid_request"))
    }

    func testTheRecordKeepsTheTokensForARenewalBeforeTheVaultIsOpen() throws {
        var record = AccountRecord()
        record.profileCount = 2
        record.profileTokens = ["750d110fc23ef5dbfb2a9b045c3711ed"]
        let read = try JSONDecoder().decode(AccountRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(read.profileTokens, ["750d110fc23ef5dbfb2a9b045c3711ed"])
        XCTAssertEqual(read.profileCount, 2)
        // A record from before has none.
        XCTAssertNil(try JSONDecoder().decode(AccountRecord.self, from: Data("{}".utf8)).profileTokens)
    }

    func testAFailedRenewalSaysWhy() async throws {
        let record = try await signedIn()
        let cases: [(String, () throws -> AccountResponse, LicenseClient.RefreshFailure.Reason, Int?)] = [
            ("no network", { throw NoNetwork() }, .noAnswer, nil),
            ("503", { self.error(503, "internal") }, .server, 503),
            ("429", { self.error(429, "rate_limited", retryAfter: "120") }, .server, 429),
            ("a captive portal's 200", { AccountResponse(status: 200, body: Data("<html><body>Wi-Fi</body></html>".utf8)) }, .unusableAnswer, nil),
            ("a changed document", { self.ok(["entitlement": self.document(signer: Curve25519.Signing.PrivateKey()),
                                              "serverTime": "2026-11-02T10:00:00Z"]) }, .unusableAnswer, nil),
        ]
        for (what, answer, reason, status) in cases {
            let server = FakeServer { _ in try answer() }
            let report = await client(server).refreshReport(record, profileCount: 2, label: nil, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
            XCTAssertEqual(report.failure?.reason, reason, what)
            XCTAssertEqual(report.failure?.status, status, what)
            XCTAssertEqual(report.record, record, what)
        }
        // Said in the log as a type, a status or a check's name — never an address or a message.
        let changed = FakeServer { _ in
            self.ok(["entitlement": self.document(signer: Curve25519.Signing.PrivateKey()), "serverTime": "2026-11-02T10:00:00Z"])
        }
        let report = await client(changed).refreshReport(record, profileCount: 2, label: nil, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(report.failure?.logKind, "an answer not taken (bad_signature)")
        let busy = FakeServer { _ in self.error(429, "rate_limited", retryAfter: "120") }
        let limited = await client(busy).refreshReport(record, profileCount: 2, label: nil, wall: time("2026-11-02T10:00:00Z"), uptime: 2_000)
        XCTAssertEqual(limited.failure?.logKind, "HTTP 429 rate_limited")
    }

    func testAnAcceptedRenewalClearsTheNoteOfFailures() async throws {
        var record = try await signedIn()
        record.renewalFailure = AccountRecord.RenewalFailure(since: time("2026-11-02T10:00:00Z"), lastAt: time("2026-11-02T11:00:00Z"),
                                                             reason: .noAnswer, status: nil)
        let server = FakeServer { _ in self.ok(["entitlement": self.document(issued: "2026-11-02T12:00:00Z"), "serverTime": "2026-11-02T12:00:00Z"]) }
        let report = await client(server).refreshReport(record, profileCount: 2, label: nil, wall: time("2026-11-02T12:00:00Z"), uptime: 3_000)
        XCTAssertEqual(report.result, .accepted(paymentReceived: false))
        XCTAssertNil(report.record.renewalFailure)
    }
}
