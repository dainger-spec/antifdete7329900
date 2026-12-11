import BrowserCore
import Darwin
import Foundation
import OpenVPNLink
import PPTPLink
import ServiceManagement

@MainActor
final class PPTPTunnels {
    static let shared = PPTPTunnels()

    enum Failure: String, Error {
        case notInBuild, permission, serverNotFound, gre, control, refused, timedOut
        case authentication, negotiation, request, closed

        var text: String { L("pptp.failure.\(rawValue)") }
    }

    private static var label: String? {
        Bundle.main.bundleIdentifier.map(PPTPGRENames.label)
    }

    static var service: SMAppService? {
        guard let id = Bundle.main.bundleIdentifier, let label, NetworkGuard.requirement(for: label) != nil,
              FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                    .appendingPathComponent("Contents/Library/LaunchDaemons")
                    .appendingPathComponent(PPTPGRENames.plist(bundleID: id)).path) else { return nil }
        return .daemon(plistName: PPTPGRENames.plist(bundleID: id))
    }

    static var isAvailable: Bool { !AppEnvironment.isSandboxed && service?.status == .enabled }

    // A valid bundled daemon may report .notFound before its first registration.
    static func needsRegistration(_ status: SMAppService.Status?) -> Bool {
        status == .notRegistered || status == .notFound
    }

    private var launches: [UUID: UUID] = [:]
    private var callIDs: [UUID: UInt16] = [:]
    private var nextCallID = UInt16.random(in: 1...UInt16.max)
    #if DEBUG
    static var useFixtureDaemon = false
    #endif
    private var sessions: [UUID: PPTPChild] = [:]

    func start(owner: UUID, proxy: ProxySettings, onLost: @escaping (Failure) -> Void) async throws -> ProxyRoutes.Route {
        stop(owner)
        guard let label = Self.label, let requirement = NetworkGuard.requirement(for: label),
              let service = Self.service, !AppEnvironment.isSandboxed else { throw Failure.notInBuild }
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/LumenTunnel")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.notInBuild }
        let serviceEnabled = service.status == .enabled
        #if DEBUG
        guard serviceEnabled || Self.useFixtureDaemon else { throw Failure.permission }
        #else
        guard serviceEnabled else { throw Failure.permission }
        #endif
        guard (try? proxy.validate()) != nil, let user = proxy.username,
              let password = proxy.password, let port = UInt16(exactly: proxy.port) else { throw Failure.request }

        let launch = UUID()
        launches[owner] = launch
        defer {
            if launches[owner] == launch {
                launches[owner] = nil
                if sessions[owner] == nil { callIDs[owner] = nil }
            }
        }
        let remote = await Task.detached { TunnelAddress.resolveServer(proxy.host, family: .v4) }.value
        guard launches[owner] == launch else { throw CancellationError() }
        try Task.checkCancellation()
        guard let remote, remote.family == .v4, remote.bytes[0] > 0, remote.bytes[0] < 224 else {
            throw Failure.serverNotFound
        }
        guard callIDs.count < Int(UInt16.max) else { throw Failure.request }
        let activeCallIDs = Set(callIDs.values)
        repeat {
            nextCallID = nextCallID == .max ? 1 : nextCallID + 1
        } while activeCallIDs.contains(nextCallID)
        let callID = nextCallID
        callIDs[owner] = callID
        let connection = NSXPCConnection(machServiceName: label, options: .privileged)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: PPTPGREService.self)
        connection.resume()
        var handedOver = false
        defer { if !handedOver { connection.invalidate() } }
        let gre = await Self.openGRE(connection, remote: remote, callID: callID)
        guard launches[owner] == launch else { throw CancellationError() }
        try Task.checkCancellation()
        guard let gre else { throw Failure.gre }

        let localName = UUID().uuidString
        let localSecret = UUID().uuidString + UUID().uuidString
        let verifier = CredentialCheck.verifier(username: Array(localName.utf8), password: Array(localSecret.utf8))
        let request = PPTPProgramRequest(callID: callID, username: user, password: password,
                                         requireEncryption: proxy.pptpAllowsUnencrypted != true, verifier: verifier)
        let child = try PPTPChild(executable: executable, connection: connection, gre: gre, request: request,
                                 remote: remote, port: port, credentials: (localName, localSecret))
        handedOver = true
        sessions[owner] = child
        child.onLost = { [weak self, weak child] failure in
            guard let self, let child, self.sessions[owner] === child else { return }
            self.stop(owner)
            onLost(failure)
        }
        do {
            try await child.waitUntilReady()
            try Task.checkCancellation()
            guard sessions[owner] === child else { throw Failure.closed }
            return child.route
        } catch {
            if sessions[owner] === child { stop(owner) }
            throw error
        }
    }

    func stop(_ owner: UUID) {
        launches[owner] = nil
        callIDs[owner] = nil
        sessions.removeValue(forKey: owner)?.stop()
    }

    func stopAll() {
        for id in Set(launches.keys).union(sessions.keys) { stop(id) }
    }

    func isUp(_ owner: UUID) -> Bool { sessions[owner]?.ready == true }

    private static func openGRE(_ connection: NSXPCConnection, remote: TunnelAddress, callID: UInt16) async -> FileHandle? {
        let (stream, result) = AsyncStream<FileHandle?>.makeStream()
        let timer = Task {
            try? await Task.sleep(for: .seconds(5))
            result.finish()
        }
        defer { timer.cancel() }
        guard let service = connection.remoteObjectProxyWithErrorHandler({ _ in result.finish() }) as? PPTPGREService else { return nil }
        service.open(Data(remote.bytes), callID: callID) { handle, _ in
            result.yield(handle)
            result.finish()
        }
        for await answer in stream { return answer }
        return nil
    }
}

@MainActor
private final class PPTPChild {
    let route: ProxyRoutes.Route
    private let connection: NSXPCConnection
    private let forwarders: LoopbackForwarders
    private let lifeline: Pipe
    private var lines: LineReader?
    private var status: PPTPTunnels.Failure?
    private(set) var ready = false
    private var stopped = false
    var onLost: ((PPTPTunnels.Failure) -> Void)?

    init(executable: URL, connection: NSXPCConnection, gre: FileHandle, request: PPTPProgramRequest,
         remote: TunnelAddress, port: UInt16, credentials: (String, String)) throws {
        let data = try JSONEncoder().encode(request)
        self.connection = connection
        do { forwarders = try LoopbackForwarders(targets: [.init(address: remote, port: port, transport: .tcp)]) }
        catch { throw PPTPTunnels.Failure.control }
        let tcp = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard tcp >= 0 else { throw PPTPTunnels.Failure.control }
        defer { close(tcp) }
        guard TunnelSystem.connect(tcp, to: TunnelAddress("127.0.0.1")!, port: forwarders.ports[0]) == 0 else {
            throw PPTPTunnels.Failure.control
        }
        guard let listener = TunnelSystem.loopbackListener() else { throw PPTPTunnels.Failure.request }
        defer { close(listener.descriptor) }
        route = .init(port: Int(listener.port), username: credentials.0, password: credentials.1)
        lifeline = Pipe()
        let input = Pipe(), output = Pipe()
        for handle in [input.fileHandleForWriting, output.fileHandleForReading, lifeline.fileHandleForWriting] {
            TunnelSystem.setCloseOnExec(handle.fileDescriptor)
        }
        TunnelSystem.setNoSigPipe(input.fileHandleForWriting.fileDescriptor)
        let maps = [
            (input.fileHandleForReading.fileDescriptor, STDIN_FILENO),
            (output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO),
            (tcp, PPTPProgramRequest.control),
            (gre.fileDescriptor, PPTPProgramRequest.gre),
            (listener.descriptor, PPTPProgramRequest.listener),
            (lifeline.fileHandleForReading.fileDescriptor, PPTPProgramRequest.lifeline),
        ]
        let readFD = fcntl(output.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 16)
        guard readFD >= 0 else { throw PPTPTunnels.Failure.request }
        let process: pid_t
        do {
            process = try Self.spawn(executable, maps: maps)
        } catch {
            close(readFD)
            throw error
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? lifeline.fileHandleForReading.close()
        lines = LineReader(descriptor: readFD) { [weak self] line in self?.heard(line) }
        try? output.fileHandleForReading.close()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var code: Int32 = 0
            while waitpid(process, &code, 0) < 0 && errno == EINTR {}
            // Give the status pipe time to deliver the last line before reporting EOF.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.finish(.closed) }
        }
        connection.invalidationHandler = { [weak self] in
            Task { @MainActor in self?.finish(.gre) }
        }
        let writer = input.fileHandleForWriting
        DispatchQueue.global(qos: .utility).async {
            try? writer.write(contentsOf: data)
            try? writer.close()
        }
    }

    func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + .seconds(37)
        while !ready {
            if let status { throw status }
            if stopped { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw PPTPTunnels.Failure.timedOut }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        ready = false
        onLost = nil
        try? lifeline.fileHandleForWriting.close()
        connection.invalidate()
        lines?.close()
        lines = nil
        forwarders.stop()
    }

    private func finish(_ reason: PPTPTunnels.Failure) {
        guard !stopped, status == nil else { return }
        status = reason
        if ready { onLost?(reason) }
        ready = false
    }

    private func heard(_ line: String) {
        guard !stopped, let message = try? JSONDecoder().decode([String: String].self, from: Data(line.utf8)) else { return }
        switch message["event"] {
        case "up": if status == nil { ready = true }
        case "error", "down":
            finish(message["reason"].flatMap(PPTPTunnels.Failure.init(rawValue:)) ?? .closed)
        default: break
        }
    }

    private static func spawn(_ executable: URL, maps: [(Int32, Int32)]) throws -> pid_t {
        let sources = maps.map { fcntl($0.0, F_DUPFD_CLOEXEC, 16) }
        defer { for fd in sources where fd >= 0 { close(fd) } }
        guard sources.allSatisfy({ $0 >= 16 }) else { throw PPTPTunnels.Failure.request }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw PPTPTunnels.Failure.request }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for (fd, map) in zip(sources, maps) {
            guard posix_spawn_file_actions_adddup2(&actions, fd, map.1) == 0 else { throw PPTPTunnels.Failure.request }
        }
        guard posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
            throw PPTPTunnels.Failure.request
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw PPTPTunnels.Failure.request }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            throw PPTPTunnels.Failure.request
        }
        let sandbox = "/usr/bin/sandbox-exec"
        let arguments = [sandbox, "-p", OpenVPNTunnel.confinement, executable.path(percentEncoded: false), "--pptp"]
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = [strdup("LANG=C"), nil]
        defer { for item in argv + envp { free(item) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, sandbox, &actions, &attributes, &argv, &envp) == 0 else {
            throw PPTPTunnels.Failure.request
        }
        return pid
    }
}
