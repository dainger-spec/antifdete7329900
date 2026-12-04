import AppKit
import BrowserCore
import Foundation
import os

/// One run of the machines' helper (`LumenVM`, `VMHelperRequest`): started with its request on its
/// standard input, its events read from its standard output in the order it said them, and its
/// end told last. The helper is the only code of the app that holds Apple's virtualization right;
/// the app itself never loads the framework.
@MainActor
final class VMHelperProcess {
    /// Its name in `Contents/MacOS`, beside the app's own executable (`VM=1 scripts/build-app.sh`).
    static let name = "LumenVM"

    /// Where the helper is in this build; nil when the build carries none.
    static var executableURL: URL? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        let url = bundle.appendingPathComponent("Contents/MacOS/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    enum Failure: LocalizedError {
        case noHelper

        var errorDescription: String? { L("vm.error.noHelper") }
    }

    #if DEBUG
    // Only the isolated timeout fixture uses this. Never look up another process by name.
    func pauseTestChild() -> Bool { process.isRunning && process.suspend() }
    func resumeTestChild() { if process.isRunning { _ = process.resume() } }
    #endif

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let onEvent: (VMHelperEvent) -> Void
    /// The helper has ended; `failure` is what it said went wrong (a `failed` event), or that it
    /// ended without saying how.
    private let onEnd: (_ failure: VMProblem?) -> Void
    private var failure: VMProblem?
    /// The helper said how its work ended: `stopped`, `installed`, `catalog` — or `failed`.
    private var concluded = false
    private(set) var hasEnded = false
    /// The app ended the helper itself (`kill`'s last resort): the person's Force Stop, not a crash.
    private var endedOnPurpose = false
    private let log = Logger(subsystem: "PrivacyBrowser", category: "VirtualMachines")

    init(onEvent: @escaping (VMHelperEvent) -> Void, onEnd: @escaping (_ failure: VMProblem?) -> Void) {
        self.onEvent = onEvent
        self.onEnd = onEnd
    }

    func start(_ request: VMHelperRequest) throws {
        guard let url = Self.executableURL else { throw Failure.noHelper }
        process.executableURL = url
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // A helper that has ended is written to at most once more: an error, not a signal that
        // ends the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let line = Data((try request.line() + "\n").utf8)
        try process.run()
        // A helper the system ended as it started (its signature refused, a Mac that will not
        // run it) has closed its input: the write fails, and its end — read below, with its
        // status — is what is said, in the person's words. Thrown from here, it was the system's
        // "Broken pipe" alone, and the process was never waited for.
        do {
            try input.fileHandleForWriting.write(contentsOf: line)
        } catch {
            log.error("The machines' helper did not take its request: \(error.logKind, privacy: .public)")
        }

        // What the helper says beside its events — what a machine's network did, in kinds and
        // counts (never a name or an address) — goes where this app's own words go: its standard
        // error (the terminal it was started from, if any) and the system's log.
        let said = errors.fileHandleForReading
        let log = self.log
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = said.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard !line.isEmpty else { continue }
                    FileHandle.standardError.write(Data((line + "\n").utf8))
                    // The system's log keeps the helper's own lines only (`HelperIO.log`), not
                    // what a framework may have printed beside them.
                    guard line.hasPrefix("LumenVM: ") else { continue }
                    let helperLine = String(line.prefix(400))
                    log.notice("\(helperLine, privacy: .public)")
                }
                if buffer.count > 1 << 20 { buffer.removeAll() }
            }
        }

        // One thread reads to the end and hands everything to the main queue in order: the events,
        // then the end.
        let reader = output.fileHandleForReading
        let process = self.process
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let event = VMHelperEvent.parse(line) else { continue }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(event) } }
                }
                // A line that never ends is not an event.
                if buffer.count > 1 << 20 { buffer.removeAll() }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(status: status) } }
        }
    }

    private func take(_ event: VMHelperEvent) {
        switch event.kind {
        case .failed:
            // In the person's language where the app has words for the kind of failure, with the
            // system's own under them; the system's alone otherwise (`VMCenter.failureText`).
            failure = VMCenter.failureText(kind: event.failureKind, message: event.message)
            concluded = true
        case .stopped, .installed, .catalog:
            concluded = true
        case .progress, .started, .traffic, .hosts, .notKept, .placement:
            break
        }
        onEvent(event)
    }

    private func ended(status: Int32) {
        guard !hasEnded else { return }
        hasEnded = true
        if !concluded, failure == nil, !endedOnPurpose {
            // Ended without a word (killed, or it crashed): never taken for a clean end. Said in the
            // person's words, the status as a technical detail.
            failure = .keyed("vm.error.helperEnded")
            log.error("The machines' helper ended without saying how: status \(Int(status), privacy: .public)")
        }
        onEnd(failure)
    }

    #if DEBUG
    var isFrontmostForCheck: Bool {
        process.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == process.processIdentifier
    }
    #endif

    func bringToFront() {
        guard process.isRunning else { return }
        NSRunningApplication(processIdentifier: process.processIdentifier)?.activate(options: [.activateAllWindows])
    }

    /// Closes the machine (the helper then ends): put to sleep where its state is kept, else its
    /// macOS is asked to shut down, as its own menu would.
    func stop() { send(.stop) }

    /// One of the helper's commands (`VMHelperCommand`), while the machine runs.
    func send(_ command: VMHelperCommand) { send(command.line) }

    /// Ends the machine now, as pulling a Mac's plug would.
    ///
    /// The helper is asked first (it ends the machine and then itself). One that has not ended
    /// eight seconds on is not going to — its main thread is busy or stuck, and a polite signal
    /// is one it takes for another request to shut down — so it is ended by the system: the
    /// machine goes with it, and the row does not stay "running" for good.
    func kill() {
        send("kill")
        let process = self.process
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard process.isRunning else { return }
            // Asked for: its end is the person's Force Stop, not a helper that crashed.
            MainActor.assumeIsolated { self?.endedOnPurpose = true }
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Ends the helper at once: for an installation or a question to Apple the person called off.
    func terminate() {
        if process.isRunning { process.terminate() }
    }

    private func send(_ command: String) {
        guard process.isRunning else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
    }
}
