import BrowserCore
import Foundation
import Network
import os

/// The local automation API (`AutomationHTTP`) on 127.0.0.1, for as long as the vault is
/// unlocked and the API is on. Every connection is one request and one answer, and no request is
/// acted on before `AutomationGate` lets it through. Only the build without the App Sandbox
/// offers it: the sandboxed one listens for nothing but a "What sites see" snapshot, on
/// 127.0.0.1 while one is taken (`SiteSnapshotServer`), and never for scripts.
@MainActor
final class AutomationServer {
    enum State: Equatable {
        case stopped
        case listening(port: Int)
        case failed(String)
    }

    private static let log = Logger(subsystem: "PrivacyBrowser", category: "Automation")
    /// Connections whose request is still arriving, at once (`waiting`). A request that has
    /// arrived is not counted while it is answered, however long that takes — a launch, a page's
    /// load, a find's implicit wait — so any number of profiles can be driven side by side. One past
    /// this is answered "busy" (`turnAway`), never acted on and never closed unanswered.
    static let maximumWaitingConnections = 32
    /// A connection that has not sent its whole request by then is closed.
    static let requestTimeout: TimeInterval = 15

    private(set) var state: State = .stopped {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((State) -> Void)?

    private let settings: AutomationSettings
    private let handler: AutomationHandler
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// Of `connections`, those whose request has not all arrived (`maximumWaitingConnections`).
    private var waiting: Set<ObjectIdentifier> = []
    /// Of `connections`, those being answered "busy" (`turnAway`): as many again at most.
    private var turnedAway: Set<ObjectIdentifier> = []

    static var isAvailable: Bool { !AppEnvironment.isSandboxed }

    init(settings: AutomationSettings, handler: AutomationHandler) {
        self.settings = settings
        self.handler = handler
    }

    /// Listens on `settings.port` (0: any free port, which `state` then names).
    func start() {
        guard listener == nil else { return }
        guard Self.isAvailable else {
            state = .failed(L("automation.error.sandboxed"))
            return
        }
        guard settings.port == 0 || AutomationSettings.ports.contains(settings.port),
              let port = settings.port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: UInt16(settings.port)) else {
            state = .failed(String(format: L("automation.error.port"), settings.port))
            return
        }
        let parameters = NWParameters.tcp
        // The loopback address and nothing else: no other machine can reach it.
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        // Kept for a restart on the same port: a new token, the API switched off and on, the vault
        // locked and unlocked all make a new listener at once, while the old one's cancelling is
        // still under way and the connections it answered (it closes them first) sit in TIME_WAIT on
        // this port — without reuse that listener fails "address in use" for up to half a minute.
        // What it costs: another program of this Mac's user that asks for reuse as well may be let
        // onto the same port while this one listens (audit APP-02). That program could already
        // listen there whenever Lumen does not; a WebDriver address carries a profile's token only
        // (`WebDriverRoute.token`), never the API's.
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        // Only the current listener is heard: `stop()` cancels one, and cancelling is asynchronous —
        // a connection it took meanwhile is closed unanswered, and its late states change nothing.
        listener.stateUpdateHandler = { [weak self, weak listener] update in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                self.listenerChanged(update)
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections = [:]
        waiting = []
        turnedAway = []
        state = .stopped
    }

    private func listenerChanged(_ update: NWListener.State) {
        switch update {
        case .ready:
            let port = Int(listener?.port?.rawValue ?? UInt16(settings.port))
            Self.log.notice("Automation API listening on 127.0.0.1:\(port)")
            state = .listening(port: port)
        case .failed(let error):
            Self.log.error("Automation API could not listen: \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
            listener?.cancel()
            listener = nil
            state = .failed(error.localizedDescription)
        case .cancelled:
            if case .listening = state { state = .stopped }
        default:
            break
        }
    }

    private var listeningPort: Int {
        if case .listening(let port) = state { return port }
        return settings.port
    }

    private func accept(_ connection: NWConnection) {
        guard waiting.count < Self.maximumWaitingConnections else {
            turnAway(connection)
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        waiting.insert(id)
        forgetOnClose(connection)
        connection.start(queue: .main)
        receiveHead(on: connection, buffer: Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestTimeout) { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connections[id] === connection, !self.answering.contains(id) else { return }
                connection.cancel()
            }
        }
    }

    /// Connections whose request is being acted on (a launch can take longer than the timeout).
    private var answering: Set<ObjectIdentifier> = []

    private func forgetOnClose(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] update in
            switch update {
            case .failed, .cancelled:
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.connections.removeValue(forKey: id)
                    self.waiting.remove(id)
                    self.turnedAway.remove(id)
                }
            default:
                break
            }
        }
    }

    /// A connection past `maximumWaitingConnections`: its first bytes are read only to answer in
    /// the protocol they name that nothing was done (`AutomationHTTP.busy`: 503, or the WebDriver
    /// protocol's error), and it is closed. Past as many of these again, closed at once.
    private func turnAway(_ connection: NWConnection) {
        guard turnedAway.count < Self.maximumWaitingConnections else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        turnedAway.insert(id)
        forgetOnClose(connection)
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, self.connections[id] != nil, let data, !data.isEmpty else {
                    connection.cancel()
                    return
                }
                Self.log.notice("Automation API answered a connection busy: too many requests arriving at once")
                self.send(AutomationHTTP.busy(firstBytes: data), on: connection)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestTimeout) { [weak connection] in
            connection?.cancel()
        }
    }

    private func receiveHead(on connection: NWConnection, buffer: Data) {
        let remaining = AutomationHTTP.maximumHeaderBytes + 4 - buffer.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, self.connections[ObjectIdentifier(connection)] === connection else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                switch AutomationHTTP.parseHead(buffer) {
                case .incomplete:
                    if isComplete || error != nil {
                        connection.cancel()
                    } else {
                        self.receiveHead(on: connection, buffer: buffer)
                    }
                case .invalid(let response):
                    self.send(response, on: connection)
                case .head(let request, let offset, let length):
                    let body = Data(buffer.dropFirst(offset).prefix(length))
                    if body.count < length && (isComplete || error != nil) {
                        connection.cancel()
                        return
                    }
                    self.authorize(request, on: connection, body: body, length: length)
                }
            }
        }
    }

    /// The WebDriver's sessions on this listener use a token bound to one profile.
    var webDriver: WebDriverService?

    private func authorize(_ request: AutomationHTTP.Request, on connection: NWConnection, body: Data, length: Int) {
        if WebDriverRoute.handles(request.path) {
            func response(_ error: WebDriverError) -> AutomationHTTP.Response {
                .init(status: error.status, contentType: "application/json; charset=utf-8", body: error.body)
            }
            if let refusal = AutomationGate.webDriverRefusal(of: request, port: listeningPort) {
                send(response(refusal), on: connection)
                return
            }
            switch WebDriverRoute.parse(method: request.method, path: request.path) {
            case .failure(let error):
                send(response(error), on: connection)
            case .success(let parsed):
                guard let webDriver, let profileID = webDriver.profileID(parsed.profile),
                      WebDriverRoute.tokenMatches(parsed.token, masterToken: settings.token, profile: profileID) else {
                    Self.log.notice("WebDriver refused a request: 401")
                    send(response(WebDriverError("unknown error", 401, "Copy this profile's WebDriver address again: its token is missing or wrong.")), on: connection)
                    return
                }
                receiveBody(body, length: length, on: connection) { data in
                    let answer = await webDriver.handle(parsed, profileID: profileID, body: data)
                    return .init(status: answer.status, contentType: "application/json; charset=utf-8", body: answer.body)
                }
            }
            return
        }
        if let refusal = AutomationGate.refusal(of: request, token: settings.token, port: listeningPort) {
            Self.log.notice("Automation API refused a request: \(refusal.status)")
            send(refusal, on: connection)
            return
        }
        if let refusal = handler.refusalWithoutThePlan() {
            send(refusal, on: connection)
            return
        }
        receiveBody(body, length: length, on: connection) { [handler] data in
            var request = request
            request.body = data
            switch AutomationRoute.of(request) {
            case .failure(let refusal): return refusal.response
            case .success(let route): return await handler.handle(route)
            }
        }
    }

    private func receiveBody(_ body: Data, length: Int, on connection: NWConnection,
                             respond: @escaping @MainActor (Data) async -> AutomationHTTP.Response) {
        let id = ObjectIdentifier(connection)
        let missing = length - body.count
        if missing == 0 {
            waiting.remove(id)
            answering.insert(id)
            Task { @MainActor in
                defer { self.answering.remove(id) }
                guard self.connections[id] === connection else { return }
                let response = await respond(body)
                self.send(response, on: connection)
            }
            return
        }
        connection.receive(minimumIncompleteLength: missing, maximumLength: missing) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, self.connections[id] === connection else { return }
                guard let data, !data.isEmpty, data.count == missing || (!isComplete && error == nil) else {
                    connection.cancel()
                    return
                }
                self.receiveBody(body + data, length: length, on: connection, respond: respond)
            }
        }
    }

    private func send(_ response: AutomationHTTP.Response, on connection: NWConnection) {
        connection.send(content: response.serialized(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// What the automation API's routes do: through the same `ProfileManager` as the app's own
/// buttons, so a profile started from a script is the profile started from the list — its proxy,
/// its process, its sealing.
@MainActor
final class AutomationHandler {
    private let manager: ProfileManager
    private let repository: ProfileRepository
    /// A launch reads the files a sync replaces: it waits for the sync (`AppModel.launch`).
    var waitForSync: () async -> Void = {}
    /// Something changed that the Profiles list shows.
    var onChange: () -> Void = {}
    /// Whether the plan has automation; without it every route refuses, saying so.
    var allowsAutomation: () -> Bool = { false }
    /// A saved scenario by its exact name (one), for `{"scenario": "…"}`.
    var savedScenario: (String) -> Scenario? = { _ in nil }
    /// The parameters of a saved scenario's run on a profile: the profile's own values for
    /// scenarios that the scenario's text names, under what the request gave
    /// (`ScenarioValues.parametersJSON`). A text sent with the request (`source`) gets the
    /// request's own and no more: what the person keeps for a profile — a password — is read by
    /// the scenarios they wrote, not by whatever holds the token.
    var profileParameters: (UUID, Scenario, String) -> String = { _, _, given in given }
    /// Whether a WebDriver session drives the profile now (`WebDriverService.hasSession`): a run
    /// is refused beside it, as beside another run.
    var hasWebDriverSession: (UUID) -> Bool = { _ in false }
    /// Makes a profile as the app's New Profile does — the plan's limit and an unreadable index
    /// refuse it (`AppModel.createProfile`). Nil: no profile can be made here.
    var createProfile: ((String, ProfileConfiguration) throws -> UUID?)?

    init(manager: ProfileManager, repository: ProfileRepository) {
        self.manager = manager
        self.repository = repository
    }

    /// The whole API is the plan's automation (the lead, 9 November): asked after the token
    /// (AutomationGate: 401 without it) and before anything of the request is read — every route,
    /// the ones older than scenarios too, refuses without it, saying why.
    func refusalWithoutThePlan() -> AutomationHTTP.Response? {
        allowsAutomation() ? nil : Self.notInPlan
    }

    func handle(_ route: AutomationRoute) async -> AutomationHTTP.Response {
        // Asked again here: the plan may have changed while the request was read.
        if let refusal = refusalWithoutThePlan() { return refusal }
        switch route {
        case .listProfiles:
            return .json(200, repository.list().map(entry))
        case .create(let request):
            guard let createProfile else { return .error(503, "not_available", "Profiles cannot be made here.") }
            let name = request.name ?? ProfileClone.names(for: "Temporary", count: 1, taken: repository.list().map(\.name))[0]
            let configuration = ProfileConfiguration(proxy: request.proxy, ephemeral: request.ephemeral)
            let made: UUID?
            do {
                made = try createProfile(name, configuration)
            } catch {
                return .error(409, "not_created", error.localizedDescription)
            }
            guard let id = made, let summary = try? repository.summary(for: id) else {
                return .error(503, "not_available", "The vault is locked.")
            }
            onChange()
            if request.start {
                await waitForSync()
                guard allowsAutomation() else { return .error(403, "forbidden", "Automation access has ended.") }
                do {
                    try await manager.launch(id, openingWindow: request.window)
                } catch {
                    // Made, and said so: the profile is there, only its start failed.
                    return .error(409, "launch_failed", "Profile \(id.uuidString) was made but did not start: \(error.localizedDescription)")
                }
                onChange()
            }
            return .json(201, entry(summary))
        case .profile(let reference):
            return await profile(reference) { .json(200, self.entry($0)) }
        case .start(let reference, let window):
            return await profile(reference) { summary in
                if manager.isRunning(summary.id) { return .json(200, entry(summary)) }
                await waitForSync()
                guard allowsAutomation() else { return .error(403, "forbidden", "Automation access has ended.") }
                do {
                    try await manager.launch(summary.id, openingWindow: window)
                } catch {
                    return .error(409, "launch_failed", error.localizedDescription)
                }
                onChange()
                return .json(200, entry(summary))
            }
        case .stop(let reference):
            return await profile(reference) { summary in
                do {
                    try await manager.stop(summary.id)
                } catch {
                    return .error(500, "stop_failed", error.localizedDescription)
                }
                onChange()
                return .json(200, entry(summary))
            }
        case .open(let reference, let url):
            return await profile(reference) { summary in
                guard manager.isRunning(summary.id) else {
                    return .error(409, "not_running", "Start the profile first (POST …/start).")
                }
                manager.openWindow(summary.id, url: url)
                return .json(200, entry(summary))
            }
        case .exportCookies(let reference, let format):
            return await profile(reference) { summary in
                do {
                    let cookies = try await manager.exportCookies(of: summary.id)
                    return AutomationHTTP.Response(status: 200, contentType: format == .netscape ? "text/plain; charset=utf-8" : "application/json",
                                                   body: CookieExport.data(cookies, format: format))
                } catch {
                    return .error(409, "busy", error.localizedDescription)
                }
            }
        case .runScenario(let reference, let spec):
            return await profile(reference) { summary in
                guard manager.isRunning(summary.id) else {
                    return .error(409, "not_running", "Start the profile first (POST …/start).")
                }
                let name: String, source: String
                var parametersJSON = spec.parametersJSON
                if let text = spec.source {
                    (name, source) = ("API", text)
                } else if let wanted = spec.scenario, let saved = savedScenario(wanted) {
                    (name, source) = (saved.name, saved.source)
                    parametersJSON = profileParameters(summary.id, saved, spec.parametersJSON)
                } else {
                    return .error(404, "no_scenario", "No saved scenario is named \(spec.scenario ?? "") (exactly, one).")
                }
                guard !hasWebDriverSession(summary.id) else {
                    return .error(409, "busy", "A WebDriver session drives this profile; end it (quit) before a run.")
                }
                let runID = UUID()
                guard manager.runScenario(summary.id, name: name, source: source, parametersJSON: parametersJSON, runID: runID) else {
                    return .error(409, "busy", "A run of this profile is still going (POST …/scenario/stop).")
                }
                return .json(202, ScenarioAnswer(runID: runID.uuidString))
            }
        case .scenarioState(let reference):
            return await profile(reference) { summary in
                guard let run = manager.scenarioRuns[summary.id] else {
                    return .error(404, "no_run", "This profile has not run a scenario since the vault was unlocked.")
                }
                return .json(200, ScenarioState(run))
            }
        case .stopScenario(let reference):
            return await profile(reference) { summary in
                guard manager.scenarioRuns[summary.id]?.isRunning == true else {
                    return .error(409, "not_running", "No run of this profile is going.")
                }
                manager.stopScenario(summary.id)
                return .json(202, ScenarioAnswer(runID: manager.scenarioRuns[summary.id]?.runID.uuidString ?? ""))
            }
        case .importCookies(let reference, let data):
            return await profile(reference) { summary in
                let report = CookieImporter.read(data)
                guard !report.cookies.isEmpty else {
                    return .error(400, "no_cookies", "No cookie could be read from the body (\(report.failures.count) entries left out).")
                }
                do {
                    switch try await manager.importCookies(report.cookies, into: summary.id) {
                    case .applied(let stored, let refused):
                        return .json(200, ImportAnswer(applied: stored, refused: refused.count, queued: nil, leftOut: report.failures.count))
                    case .queued(let count):
                        return .json(200, ImportAnswer(applied: nil, refused: nil, queued: count, leftOut: report.failures.count))
                    }
                } catch {
                    return .error(409, "busy", error.localizedDescription)
                }
            }
        }
    }

    /// The scenario routes without automation in the plan: said, with the reason.
    private static let notInPlan = AutomationHTTP.Response.error(403, "automation_not_in_plan",
        "The automation API is part of the Professional and Team plans; this license's plan does not include it.")

    private struct ScenarioAnswer: Encodable {
        var runID: String
    }

    /// A run as the API gives it: the log's lines with their times and kinds, and how it ended.
    private struct ScenarioState: Encodable {
        struct Line: Encodable {
            var at: Date
            var kind: String
            var text: String
        }

        var runID: String
        var name: String
        var startedAt: Date
        var running: Bool
        /// "finished", "failed", "stopped" — nil while running.
        var outcome: String?
        /// Why it failed or stopped.
        var reason: String?
        /// What the script returned (`return …`), as it is — any JSON value. Absent while the
        /// run is going, when it did not finish, and when the script returned nothing.
        var result: JSONValue?
        var lines: [Line]

        init(_ run: ProfileManager.ScenarioRunState) {
            runID = run.runID.uuidString
            name = run.name
            startedAt = run.startedAt
            running = run.isRunning
            switch run.outcome {
            case nil: outcome = nil
            case .finished?: outcome = "finished"
            case .failed(let message)?: outcome = "failed"; reason = message
            case .stopped(let why)?: outcome = "stopped"; reason = why.rawValue
            }
            result = run.result.flatMap { JSONValue(text: $0) }
            // The result is given once, as a value: not again as a line of text.
            lines = run.lines.filter { $0.kind != .result }.map { Line(at: $0.at, kind: $0.kind.rawValue, text: $0.text) }
        }
    }

    /// Any JSON value, given back as it came (a run's result).
    private struct JSONValue: Encodable {
        let value: Any

        init?(text: String) {
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
            self.value = value
        }

        private init(_ value: Any) { self.value = value }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch value {
            case let text as String:
                try container.encode(text)
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    try container.encode(number.boolValue)
                } else if !CFNumberIsFloatType(number as CFNumber), let whole = Int64(exactly: number) {
                    try container.encode(whole)
                } else {
                    try container.encode(number.doubleValue)
                }
            case let list as [Any]:
                try container.encode(list.map { JSONValue($0) })
            case let object as [String: Any]:
                try container.encode(object.mapValues { JSONValue($0) })
            default:
                try container.encodeNil()
            }
        }
    }

    /// `applied`: into the running profile's store now (`refused`: those WebKit did not keep);
    /// `queued`: the profile is stopped, and this many wait for its next launch. `leftOut`: entries
    /// of the file that could not be read.
    private struct ImportAnswer: Encodable {
        var applied: Int?
        var refused: Int?
        var queued: Int?
        var leftOut: Int
    }

    private func entry(_ summary: ProfileSummary) -> AutomationProfiles.Entry {
        AutomationProfiles.Entry(summary, running: manager.isRunning(summary.id),
                                 busy: manager.busyProfileIDs.contains(summary.id),
                                 proxy: (try? repository.loadConfiguration(summary.id))?.proxy)
    }

    private func profile(_ reference: String, _ body: (ProfileSummary) async -> AutomationHTTP.Response) async -> AutomationHTTP.Response {
        switch AutomationProfiles.find(reference, in: repository.list()) {
        case .failure(let refusal): return refusal.response
        case .success(let summary): return await body(summary)
        }
    }
}
