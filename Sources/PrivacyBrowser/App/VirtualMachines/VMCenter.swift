import BrowserCore
import Combine
import Foundation
import MachineCover
import os

/// The virtual machines of the unlocked vault (docs/VM.md): the profiles that are whole Macs, the
/// one-time setup that brings their macOS to this Mac — asked of Apple, fetched from Apple, installed
/// and set up once as the base every profile's machine is a clone of — and the machines running now.
///
/// Made at unlock and dropped at lock (`AppModel.virtualMachines`), with the vault it holds. Every
/// machine runs in a helper process of its own (`VMHelperProcess`); at most
/// `VMRequirements.runningLimit` at once, Apple's limit for macOS guests. Lock and Quit shut the
/// machines down first (`stopAll`).
/// Why a machine did not start or stopped, or why the setup did not go on: one short line, what to
/// do behind «Подробнее», and the one action that helps where there is one. A row said all of it
/// at once, in three or four red lines.
struct VMProblem: Equatable {
    enum Action: Equatable {
        /// The machine's editor, for its proxy.
        case editProxy
        /// The section's Storage sheet.
        case storage
    }

    var text: String
    var detail: String?
    var action: Action?

    init(_ text: String, detail: String? = nil, action: Action? = nil) {
        self.text = text
        self.detail = detail
        self.action = action
    }

    /// The line at `key`, what to do at `key.detail` (when the table has it).
    static func keyed(_ key: String, action: Action? = nil) -> VMProblem {
        let detail = L(key + ".detail")
        return VMProblem(L(key), detail: detail == key + ".detail" ? nil : detail, action: action)
    }
}

@MainActor
final class VMCenter: ObservableObject {
    // MARK: Whether this Mac and this build can

    enum Availability: Equatable {
        case available
        /// macOS runs as a guest only on Apple silicon.
        case notAppleSilicon
        /// The build carries no helper (`VM=1 scripts/build-app.sh` puts it in).
        case notInThisBuild
        /// A sandboxed build's helper could not reach the library.
        case sandboxed
        /// This Mac is itself a virtual machine (`VMHostSupport`): macOS runs no virtual machine
        /// inside another, and the helper would only say so after the person asked Apple for
        /// gigabytes. Said at once instead.
        case insideVirtualMachine
    }

    static var availability: Availability {
        #if arch(arm64)
        if AppEnvironment.isSandboxed { return .sandboxed }
        guard VMHelperProcess.executableURL != nil else { return .notInThisBuild }
        return isInsideVirtualMachine ? .insideVirtualMachine : .available
        #else
        return VMHelperProcess.executableURL == nil ? .notInThisBuild : .notAppleSilicon
        #endif
    }

    /// Asked of the system once: a Mac does not stop or start being a virtual machine while the
    /// app runs.
    private static let isInsideVirtualMachine = VMHostSupport.thisMacIsAVirtualMachine

    /// The Profiles window has the section at all: the build carries the machines' helper.
    static var isOffered: Bool { availability != .notInThisBuild }

    // MARK: State

    /// What the one-time setup is doing now.
    enum SetupActivity: Equatable {
        /// Asking Apple which macOS this Mac can run as a guest.
        case asking
        case downloading(VMImageDownloader.Progress)
        case installing(Double)
        /// The base is running in its window, for the person to finish macOS's first-run setup and
        /// the tools in it.
        case guestSetup
    }

    struct Running: Equatable {
        enum Phase: Equatable { case checkingProxy, starting, running, stopping }
        let launchID = UUID()
        var phase: Phase
        // Editing a running machine affects only its next launch.
        var allocation: VMResources?
        var startedAt = Date()
        var bytesUp: UInt64 = 0
        var bytesDown: UInt64 = 0
        var connections = 0
        /// A machine without a proxy whose connections are not being made: why.
        var trouble: VMNetworkTrouble?
        /// The same in the helper's own words (a range, an error's name): a technical detail.
        var troubleDetail: String?
        /// Its connections go through the proxy this Mac's network settings name.
        var viaSystemProxy = false
        /// It was woken from a saved state at this start: it is as it was closed.
        var woke = false
        var reportState: VMGuestStatus.ReportState = .waiting
        var hasCurrentReport: Bool { reportState == .current }
        var requestedToolsUpdate = false
        var restartForTools = false
        /// Its macOS is being shut down (`shutDown`), not put to sleep.
        var shuttingDown = false
        /// Where its UDP (HTTP/3, WebRTC) goes in this run, as the check before the start found it.
        var udp: VMUDPRoute?
    }

    @Published private(set) var list: VMProfiles
    /// Why the stored list could not be read. It is then shown empty and never written.
    let loadError: String?
    /// How far the setup got, from what is on disk.
    @Published private(set) var setup: VMSetupState
    @Published private(set) var activity: SetupActivity?
    @Published private(set) var setupError: VMProblem?
    /// The macOS Apple offered when it was last asked.
    @Published private(set) var offeredImage: VMRestoreImage?
    var onProjectActivity: (() -> Void)?
    var onPlacement: ((UUID, UUID, ProjectWindow?) -> Void)?

    func capturePlacement(_ id: UUID, request: UUID) {
        guard running[id]?.phase == .running, let helper = helpers[id] else {
            onPlacement?(id, request, nil)
            return
        }
        helper.send(.capturePlacement(request))
    }

    func restorePlacement(_ id: UUID, _ placement: ProjectWindow) {
        guard running[id]?.phase == .running else { return }
        helpers[id]?.send(.restorePlacement(placement))
    }
    @Published private(set) var running: [UUID: Running] = [:] {
        didSet {
            if oldValue.mapValues(\.phase) != running.mapValues(\.phase) { onProjectActivity?() }
        }
    }
    /// Why a profile's machine did not start, or ended, the last time; cleared by its next start.
    @Published private(set) var problems: [UUID: VMProblem] = [:] {
        didSet { onProjectActivity?() }
    }
    /// Where each profile's proxy came out at its last start (since unlock).
    @Published private(set) var exits: [UUID: ProxyCheckResult] = [:]
    /// What each machine's macOS said of itself the last time it ran (its version, Safari's).
    @Published private(set) var guests: [UUID: VMGuestStatus] = [:]
    /// What each machine's files take on disk; the base's under `VMCenter.baseID`.
    @Published private(set) var basePrivateBytes: Int64?
    @Published private(set) var diskUsage: [UUID: Int64] = [:]
    /// The machines put to sleep (instant wake): each has a saved state for its next start.
    @Published private(set) var asleep: Set<UUID> = []
    /// Why a machine with instant wake was started anew at its last start instead of woken.
    @Published private(set) var wakeNotes: [UUID: VMWakeRefusal] = [:]
    /// When each machine's macOS last started anew rather than woken (since unlock): what its
    /// status file said before that is of a macOS that has since shut down (`VMGuestStatus.asOf`).
    private var startedAnew: [UUID: Date] = [:]
    /// Where a running machine's macOS connects, while its network panel is open — the person's
    /// browsing: shown, never kept or logged.
    @Published private(set) var hosts: [UUID: [VMHelperEvent.Host]] = [:]

    /// The base's place in `diskUsage`, and the place of what was fetched for it (Apple's restore
    /// image, whole or in part).
    static let baseID = UUID(uuidString: "00000000-0000-0000-0000-0000000000BA")!
    static let downloadsID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D0")!
    /// What the setup is assumed to fetch before Apple's server has said the image's length
    /// (macOS 26's restore image is 25.6 GB).
    static let assumedDownloadBytes: Int64 = 26 * VMRequirements.gibibyte

    /// The plan has virtual machines (`LicenseModel.allowsVirtualMachines`, set by `AppModel`).
    /// Without it the setup does not go on and no machine starts; what is on disk stays, and can
    /// be deleted.
    var isAllowed: () -> Bool = { true }

    let library: VMLibrary
    private let vault: UnlockedVault
    private let onError: (String) -> Void
    private let shutdownWait = VMShutdownWait()
    private var closingLibrary = false
    /// Keep preflight work by launch identity so an old cancellation cannot affect a retry.
    private var startupChecks: [UUID: Task<Void, Never>] = [:]
    private var helpers: [UUID: VMHelperProcess] = [:] {
        didSet { if !hasRunning { shutdownWait.finished() } }
    }
    private var setupHelper: VMHelperProcess? {
        didSet { if !hasRunning { shutdownWait.finished() } }
    }
    private var cancellingInstallation = false
    private var downloader: VMImageDownloader?
    /// A restore image the person already had, being checked (the helper's `inspect`) and then
    /// taken into the library: the setup's first step says so instead of "downloading".
    @Published private(set) var importingFile = false
    private var importer: VMImageImport?
    /// The current run of the setup: what an earlier one still says is not listened to.
    private var setupRun: UUID?
    private var awake: NSObjectProtocol?
    /// When the disk was last measured (`measureDisk`).
    private var pendingInitialStates: Set<UUID> = []
    private var lastMeasure = Date.distantPast
    private var measuringDisk = false
    private var measureAgain = false
    private let log = Logger(subsystem: "PrivacyBrowser", category: "VirtualMachines")

    init(vault: UnlockedVault, library: VMLibrary, onError: @escaping (String) -> Void) {
        self.vault = vault
        self.library = library
        self.onError = onError
        setup = library.setupState()
        do {
            list = try VMProfiles.load(from: vault)
            loadError = nil
        } catch {
            list = VMProfiles()
            loadError = errorText(error)
            log.error("The virtual machines' list could not be read: \(error.logKind, privacy: .public) \(String(describing: error), privacy: .private)")
        }
        readInitialMachineStates()
        // An installation the app did not see end — it was quit or replaced by an update while
        // macOS was being installed, so neither its failure nor Cancel removed what it wrote — left
        // up to twenty gigabytes in the base's folder that are no system: removed at the next
        // start, as at a failure. Only where no base was ever recorded (`base.json` absent, not
        // merely unreadable).
        if !FileManager.default.fileExists(atPath: library.baseInfoURL.path) {
            removeUnfinishedInstallation()
        }
        measureDisk()
    }

    var profiles: [VMProfile] { list.profiles }

    func machineTemplates() throws -> VMMachineTemplates { try VMMachineTemplates.load(from: vault) }

    func saveTemplate(_ template: VMMachineTemplate, into items: inout VMMachineTemplates) throws {
        try items.add(template, in: vault)
    }

    func removeTemplate(_ template: VMMachineTemplate, from items: inout VMMachineTemplates) throws {
        try items.remove(template, in: vault)
    }

    /// Machines that count against Apple's limit now: the profiles', and the base while it is
    /// being installed or set up.
    var runningCount: Int {
        var count = helpers.count
        switch activity {
        case .installing?, .guestSetup?: count += 1
        default: break
        }
        return count
    }

    var hasRunning: Bool { !helpers.isEmpty || setupHelper != nil }

    /// The memory (GB) of every machine that holds some now: the profiles' that run or start, and
    /// the base while it is installed or set up.
    private func runningMemoryGB(excluding edited: UUID? = nil) -> [Int] {
        var memory = running.compactMap { id, state -> Int? in
            guard id != edited else { return nil }
            return state.allocation?.memoryGB ?? list.profile(id)?.memoryGB
        }
        switch activity {
        case .installing?: memory.append(VMRequirements.standardMemoryGB)
        case .guestSetup?: memory.append(Self.setupMemoryGB)
        default: break
        }
        return memory
    }

    /// What the machines running at once take, when that leaves this Mac less than macOS needs
    /// (`VMRequirements.isMemoryTight`) — two machines on a Mac with 8 GB; nil otherwise, and
    /// for one machine alone (the editor already says when one machine's memory is too much).
    var memoryTakenIfTight: Int64? {
        let host = Int64(clamping: ProcessInfo.processInfo.physicalMemory)
        let memory = runningMemoryGB()
        guard memory.count >= 2, VMRequirements.isMemoryTight(hostMemory: host, runningGB: memory) else { return nil }
        return host - VMRequirements.memoryLeft(hostMemory: host, runningGB: memory)
    }
    var isReady: Bool { if case .ready = setup { return true } else { return false } }

    var recordedBaseInfo: VMBaseInfo? {
        switch setup {
        case .ready(let info), .needsGuestSetup(let info): return info
        // Storage can still describe an incomplete base when its metadata survived.
        default: return library.baseInfo()
        }
    }

    /// What the machines take on disk in all: the base, what was fetched for it, every machine,
    /// and the leftovers no profile names.
    var totalDiskUsage: Int64 { diskUsage.values.reduce(0, +) + leftoverBytes }

    /// Machines' folders on disk that no profile in the list names (`measureDisk`), with what
    /// removing each would give back: a machine's whole macOS that nothing can start any more and
    /// that the list, the Disk Space sheet's rows and its total did not show — the person found
    /// them as "disk.img" after "disk.img" in the Mac's own Storage settings. Only read while the
    /// list itself read (`loadError` nil): a list that did not read names no machine, and every
    /// folder would look left over.
    @Published private(set) var leftovers: [UUID: Int64] = [:]
    var leftoverBytes: Int64 { leftovers.values.reduce(0, +) }

    /// What the setup still needs free on disk, as far as is known now — for the section to say
    /// before anything is fetched.
    var setupNeedsBytes: Int64 {
        VMRequirements.setupBytes(downloadBytes: offeredDownloadBytes ?? Self.assumedDownloadBytes)
    }

    /// The restore image's length, once Apple's server has said it.
    private var offeredDownloadBytes: Int64? {
        if case .downloading(let progress)? = activity, let total = progress.total { return total }
        if case .downloading(_, let total) = setup { return total }
        return nil
    }

    func isRunning(_ id: UUID) -> Bool { running[id] != nil }

    /// What stands in the way of the setup on this Mac now (`VMRequirements`).
    var requirements: [VMRequirements.Problem] {
        var download = Self.assumedDownloadBytes
        switch setup {
        case .downloading(let have, let total): download = max(0, (total ?? Self.assumedDownloadBytes) - have)
        case .downloaded, .needsGuestSetup, .ready: download = 0
        case .none: break
        }
        if case .downloading(let progress)? = activity, let total = progress.total { download = max(0, total - progress.have) }
        // Only an installation still to be done needs its disk space checked.
        let free: Int64
        switch setup {
        case .needsGuestSetup, .ready: free = .max
        default: free = startRoom.free ?? .max
        }
        return VMRequirements.problems(appleSilicon: Self.availability != .notAppleSilicon, helperAvailable: true,
                                       freeDisk: free, downloadBytes: download,
                                       hostMemory: Int64(clamping: ProcessInfo.processInfo.physicalMemory))
    }

    /// Free room on the volume the library is on, as the setup and a start go by it (`startRoom`):
    /// the figure "for important usage" alone was zero on a disk that is not APFS, and the setup
    /// refused a disk with hundreds of gigabytes free.
    var freeDisk: Int64 { startRoom.free ?? 0 }

    private var startRoom: (free: Int64?, clones: Bool?) { library.volumeRoom }

    func projectBudget(_ ids: Set<UUID>) -> VMResources.Forecast? {
        let pending = profiles.filter { ids.contains($0.id) && running[$0.id] == nil }
        guard let first = pending.first else { return nil }
        let host = ProcessInfo.processInfo
        return .init(machine: VMResources(profile: first, hostCores: host.activeProcessorCount),
                     hostBytes: Int64(clamping: host.physicalMemory),
                     otherMemoryGB: runningMemoryGB() + pending.dropFirst().map(\.memoryGB))
    }

    func forecast(for profile: VMProfile) -> VMResources.Forecast? {
        guard running[profile.id] == nil else { return nil }
        return nextLaunch(of: profile)
    }

    /// The edited machine will replace its current allocation on restart.
    func nextLaunch(of profile: VMProfile) -> VMResources.Forecast {
        let host = ProcessInfo.processInfo
        return .init(machine: VMResources(profile: profile, hostCores: host.activeProcessorCount),
                     hostBytes: Int64(clamping: host.physicalMemory), otherMemoryGB: runningMemoryGB(excluding: profile.id))
    }

    // MARK: The setup

    /// Starts the setup, or goes on with it from where it stopped: what Apple offers is asked and
    /// fetched, macOS installed from it, and the base opened for its first-run setup.
    func continueSetup() {
        guard activity == nil, Self.availability == .available else { return }
        guard isAllowed() else {
            setupError = .keyed("vm.error.notInPlan")
            return
        }
        setupError = nil
        setup = library.setupState()
        switch setup {
        case .ready:
            return
        case .needsGuestSetup:
            openBase()
        case .downloaded:
            install()
        case .none, .downloading:
            guard !requirements.contains(where: VMRequirements.stops) else { return }
            askCatalog()
        }
    }

    private func beginRun() -> UUID {
        let run = UUID()
        setupRun = run
        return run
    }

    private func askCatalog() {
        let run = beginRun()
        activity = .asking
        var image: VMRestoreImage?
        let helper = VMHelperProcess(onEvent: { event in
            if event.kind == .catalog { image = event.image }
        }, onEnd: { [weak self] failure in
            guard let self, self.setupRun == run else { return }
            self.setupHelper = nil
            guard let image, failure == nil else {
                return self.setupFailed(failure ?? .keyed("vm.error.unknown"))
            }
            self.offeredImage = image
            self.download(image)
        })
        start(helper, VMHelperRequest(mode: .catalog))
    }

    private func download(_ image: VMRestoreImage) {
        let run = beginRun()
        holdAwake(true)
        excludeFromBackups()
        let saved = library.downloadState().flatMap { $0.image == image ? $0 : nil }
        activity = .downloading(VMImageDownloader.Progress(have: saved.map { library.downloadedBytes($0) } ?? 0,
                                                           total: saved?.expectedLength, speed: nil))
        let downloader = VMImageDownloader(library: library, image: image, onProgress: { [weak self] progress in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.setupRun == run else { return }
                    self.activity = .downloading(progress)
                    // What is fetched so far is on disk, and the section says how much the
                    // machines take: counted again now and then, not at every step.
                    if !self.measuringDisk, Date().timeIntervalSince(self.lastMeasure) > 8 { self.measureDisk() }
                }
            }
        }, onFinish: { [weak self] result in
            let failure: VMProblem?
            if case .failure(let error) = result {
                failure = (error as? VMImageDownloader.Failure)?.problem ?? VMProblem(errorText(error))
            } else {
                failure = nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.setupRun == run else { return }
                    self.downloader = nil
                    if let failure { return self.setupFailed(failure) }
                    self.install()
                }
            }
        })
        self.downloader = downloader
        downloader.start()
    }

    /// Stops the download where it is; `continueSetup` goes on from there.
    func pauseDownload() {
        guard case .downloading? = activity else { return }
        downloader?.pause()
        downloader = nil
        // A copy of the person's file is called off, not paused: it starts over if chosen again.
        importer?.cancel()
        importer = nil
        importingFile = false
        setupRun = nil
        activity = nil
        holdAwake(false)
        setup = library.setupState()
        measureDisk()
    }

    /// The person chose a restore image they already have (`VMImageImport`): the helper loads it
    /// as the installer would and says which macOS it is and that it runs on this Mac; it is then
    /// cloned or copied into the download's place, and the setup goes on with the installation as
    /// after a download. The person's own file is never moved or changed.
    func useImageFile(_ source: URL) {
        guard activity == nil, Self.availability == .available else { return }
        guard isAllowed() else {
            setupError = .keyed("vm.error.notInPlan")
            return
        }
        switch library.setupState() {
        case .ready, .needsGuestSetup:
            return
        case .none, .downloading, .downloaded:
            break
        }
        if let problem = VMImageImport.problem(with: source) {
            setupError = VMProblem(Self.text(of: problem))
            return
        }
        setupError = nil
        importingFile = true
        let run = beginRun()
        activity = .asking
        var image: VMRestoreImage?
        var known = false
        let helper = VMHelperProcess(onEvent: { event in
            if event.kind == .catalog { image = event.image }
            if event.kind == .failed { known = event.failureKind != nil }
        }, onEnd: { [weak self] failure in
            guard let self, self.setupRun == run else { return }
            self.setupHelper = nil
            guard let image, failure == nil else {
                // A reason the app has words for is a whole sentence, with what to do; the
                // system's own words are said as what is wrong with the file.
                if known, let failure { return self.setupFailed(failure) }
                return self.setupFailed(VMProblem(L("vm.import.error.notAnImage"), detail: failure?.text))
            }
            self.offeredImage = image
            self.takeImage(from: source, run: run)
        })
        start(helper, VMHelperRequest(mode: .inspect, restoreImagePath: source.path))
    }

    private func takeImage(from source: URL, run: UUID) {
        holdAwake(true)
        excludeFromBackups()
        activity = .downloading(VMImageDownloader.Progress(have: 0, total: VMLibrary.fileSize(source), speed: nil))
        let importer = VMImageImport(source: source, library: library, onProgress: { [weak self] progress in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.setupRun == run else { return }
                    self.activity = .downloading(progress)
                }
            }
        }, onFinish: { [weak self] result in
            let failure: Error?
            if case .failure(let error) = result { failure = error } else { failure = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.setupRun == run else { return }
                    self.importer = nil
                    self.importingFile = false
                    if let failure {
                        return self.setupFailed(VMProblem((failure as? VMImageImport.Problem).map(Self.text(of:)) ?? errorText(failure)))
                    }
                    self.measureDisk()
                    self.install()
                }
            }
        })
        self.importer = importer
        importer.start()
    }

    /// What is wrong with a file the person chose, in their language.
    static func text(of problem: VMImageImport.Problem) -> String {
        switch problem {
        case .notAFile: return L("vm.import.error.notAFile")
        case .tooSmall: return L("vm.import.error.tooSmall")
        case .notARestoreImage: return L("vm.import.error.notAZip")
        case .unreadable: return L("vm.import.error.unreadable")
        case .notEnoughSpace(let needed, let free):
            return String(format: L("vm.import.error.space"), VMText.bytes(needed), VMText.bytes(free))
        }
    }

    private func install() {
        let run = beginRun()
        holdAwake(true)
        excludeFromBackups()
        activity = .installing(0)
        var installed = false
        var refusedBusy = false
        let helper = VMHelperProcess(onEvent: { [weak self] event in
            if event.failureKind == .inUse { refusedBusy = true }
            guard let self, self.setupRun == run, !self.cancellingInstallation else { return }
            switch event.kind {
            case .progress: self.activity = .installing(min(1, max(0, event.fraction ?? 0)))
            case .installed: installed = event.image != nil
            default: break
            }
        }, onEnd: { [weak self] failure in
            guard let self, self.setupRun == run else { return }
            self.setupHelper = nil
            if self.cancellingInstallation {
                self.cancellingInstallation = false
                self.setupRun = nil
                if !refusedBusy { self.removeUnfinishedInstallation() }
                self.activity = nil
                self.holdAwake(false)
                self.setup = self.library.setupState()
                self.measureDisk()
                return
            }
            guard failure == nil, installed, self.library.base.isComplete, self.library.baseInfo() != nil else {
                if !refusedBusy { self.removeUnfinishedInstallation() }
                self.measureDisk()
                return self.setupFailed(failure ?? .keyed("vm.failure.installation"))
            }
            // The restore image stays until the base is set up: starting the setup over is then
            // an installation, not another download of its gigabytes.
            self.activity = nil
            self.holdAwake(false)
            self.setup = self.library.setupState()
            self.measureDisk()
            self.openBase()
        })
        start(helper, VMHelperRequest(mode: .install, restoreImagePath: library.restoreImageURL.path,
                                      machineDirectory: library.baseDirectory.path,
                                      cores: VMRequirements.cores(hostCores: ProcessInfo.processInfo.activeProcessorCount),
                                      memoryBytes: Int64(VMRequirements.standardMemoryGB) * VMRequirements.gibibyte))
    }

    /// Stops an installation under way. What it wrote is not a system: the next one starts over.
    func cancelInstallation() {
        guard case .installing? = activity, !cancellingInstallation else { return }
        // The installer still owns the base's files until the helper exits. Keep the run active
        // so a second installation cannot start writing into the same directory.
        cancellingInstallation = true
        setupHelper?.terminate()
    }

    /// What an installation that did not finish wrote into the base's folder — a disk of up to
    /// twenty gigabytes, its firmware variables — is no system (the next installation starts over
    /// and removes it first), but it took the room a full disk needed: removed now, not left until
    /// then. Only while no base is recorded (`base.json`, written once an installation is whole);
    /// the share and its tools stay. The downloaded image stays too: Continue installs again.
    private func removeUnfinishedInstallation() {
        let base = library.base
        guard let access = try? base.claim() else { return }
        defer { withExtendedLifetime(access) {} }
        guard !FileManager.default.fileExists(atPath: library.baseInfoURL.path) else { return }
        for url in [base.disk, base.auxiliaryStorage, base.hardwareModel, base.machineIdentifier] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The memory the base gets while it is set up: macOS's first run is the heaviest thing a
    /// machine does, and the setup is the one time the person waits on it.
    static var setupMemoryGB: Int {
        let host = Int(ProcessInfo.processInfo.physicalMemory / UInt64(VMRequirements.gibibyte))
        return host >= 16 ? 8 : (host >= 12 ? 6 : VMRequirements.standardMemoryGB)
    }

    /// Opens the base in its window — for macOS's first-run setup and the tools, or later to change
    /// something every new profile's machine should have.
    ///
    /// `online` nil: a base not set up yet has **no network card** — macOS's setup asks nothing of
    /// Apple's servers then, is shorter by the screens that need them, and cannot hang waiting for
    /// them (the owner's Mac, 13 November: the setup stood on a screen with its buttons off); a
    /// base that is ready has this Mac's own connection, for what the person wants to add to it.
    func openBase(online: Bool? = nil) {
        guard activity == nil, Self.availability == .available, library.base.isComplete, let info = library.baseInfo() else { return }
        let network: VMHelperRequest.Network = (online ?? (info.stage == .ready)) ? .direct : .absent
        guard isAllowed() else {
            setupError = .keyed("vm.error.notInPlan")
            return
        }
        guard runningCount < VMRequirements.runningLimit else {
            setupError = .keyed("vm.error.limit")
            return
        }
        // A machine that is being made right now is a copy of the base's disk: the base is not
        // started — and its disk written — under the copy.
        guard !running.contains(where: { id, state in
            (state.phase == .checkingProxy || state.phase == .starting) && !library.machine(for: id).isComplete
        }) else {
            setupError = .keyed("vm.error.machineStarting")
            return
        }
        setupError = nil
        guard let tools = Bundle.main.resourceURL?.appendingPathComponent("VMGuest"),
              FileManager.default.fileExists(atPath: tools.path) else {
            setupError = VMProblem(errorText(VMHelperProcess.Failure.noHelper))
            return
        }
        // A base not set up yet says in its own window what is left to do in it.
        var baseTexts = Self.helperTexts
        if info.stage != .ready {
            baseTexts["guide"] = L("vm.base.guide")
            baseTexts.merge(MachineSetupGuide.texts(localize: L)) { _, new in new }
        }
        let run = beginRun()
        activity = .guestSetup
        let helper = VMHelperProcess(onEvent: { _ in }, onEnd: { [weak self] failure in
            guard let self, self.setupRun == run else { return }
            self.setupHelper = nil
            self.activity = nil
            if let failure { return self.setupFailed(failure) }
            // The tools' installer says in the shared folder that it has done its work — read off
            // the main thread, as a file the guest may have made anything of (`VMShareFile`).
            let files = self.library.base
            Task { [weak self] in
                let (status, updatedTools) = await Task.detached(priority: .userInitiated) {
                    let receipt = try? VMShareFile.read(files.toolsUpdateReceipt, maximumBytes: 16).get()
                    let updatedTools = receipt.flatMap { Int($0.trimmingCharacters(in: .newlines)) }
                    return (VMGuestStatus.read(from: files.status), updatedTools)
                }.value
                guard let self, self.setupRun == run else { return }
                self.finishBaseSetup(info, status: self.accepted(status), updatedTools: updatedTools)
            }
        })
        var request = VMHelperRequest(mode: .run, machineDirectory: library.baseDirectory.path,
                                      cores: VMRequirements.cores(hostCores: ProcessInfo.processInfo.activeProcessorCount),
                                      memoryBytes: Int64(Self.setupMemoryGB) * VMRequirements.gibibyte,
                                      macAddress: VMProfile.randomMACAddress(), network: network,
                                      windowTitle: L("vm.base.window"), texts: baseTexts)
        request.guestToolsDirectory = tools.path
        start(helper, request)
    }

    /// Record setup and tools updates after the base has shut down.
    private func finishBaseSetup(_ info: VMBaseInfo, status: VMGuestStatus?, updatedTools: Int?) {
        var ready = info
        if let status, status.setupDone {
            removeDownloads()
            ready.stage = .ready
            ready.recordToolsVersion(status.toolsVersion)
            if let version = status.systemVersion, !version.isEmpty { ready.version = version }
            if let build = status.systemBuild, !build.isEmpty { ready.build = build }
        }
        // The manual installer records success separately from the running guest script.
        // The script may still report the old version until its next boot.
        if ready.stage == .ready, updatedTools == VMGuestTools.version {
            ready.recordToolsVersion(updatedTools)
        }
        if ready != info {
            do { try library.saveBaseInfo(ready) }
            catch { setupError = VMProblem(errorText(error)) }
        }
        setup = library.setupState()
        measureDisk()
    }

    /// Shuts the base down (its window's own close button does the same).
    func closeBase() {
        guard case .guestSetup? = activity else { return }
        setupHelper?.stop()
    }

    /// Removes the base system — to set the machines up anew. A restore image still there (the
    /// base was not set up yet) stays, so the setup starts over from the installation, not from
    /// the download. The profiles' machines stay: each has a disk of its own.
    func removeBase() {
        guard activity == nil else { return }
        let access: VMMachineAccess?
        do { access = try VMMachineAccess.claimIfPresent(library.baseDirectory) }
        catch {
            setupError = Self.failureText(kind: VMFailureKind.of(error), message: error.localizedDescription)
            return
        }
        defer { withExtendedLifetime(access) {} }
        try? FileManager.default.removeItem(at: library.baseDirectory)
        try? FileManager.default.removeItem(at: library.baseInfoURL)
        setupError = nil
        setup = library.setupState()
        measureDisk()
    }

    private func start(_ helper: VMHelperProcess, _ request: VMHelperRequest) {
        var request = request
        if request.mode == .run || request.mode == .install { request.libraryDirectory = library.root.path }
        do {
            try helper.start(request)
            setupHelper = helper
        } catch {
            setupFailed(VMProblem(errorText(error)))
        }
    }

    private func setupFailed(_ problem: VMProblem) {
        setupRun = nil
        setupHelper = nil
        downloader = nil
        importer?.cancel()
        importer = nil
        importingFile = false
        activity = nil
        holdAwake(false)
        setupError = problem
        setup = library.setupState()
        log.error("The virtual machines' setup stopped: \(problem.text, privacy: .private)")
    }

    private func removeDownloads() {
        for url in [library.restoreImageURL, library.partialRestoreImageURL, library.downloadStateURL] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Stops the setup where it is and removes what was fetched for it: the gigabytes of a
    /// download the person called off go back to the disk. The base, if there is one, stays.
    func removeDownloadedImage() {
        switch activity {
        case .downloading?: pauseDownload()
        case .installing?: cancelInstallation()
        case .asking?, .guestSetup?: return
        case nil: break
        }
        removeDownloads()
        setupError = nil
        setup = library.setupState()
        measureDisk()
    }

    /// Removes everything the machines have on this Mac — every profile's machine with its disk,
    /// the base system, what was fetched — and gives the disk back. Only from the person's own
    /// "Delete everything", confirmed (scripts/check_deletion_paths.py); never while a machine
    /// runs or the setup is at work.
    func deleteEverythingBecauseThePersonAsked() throws {
        guard !hasRunning, running.isEmpty, activity == nil else { throw Refusal.busy }
        // A list that did not read names no machine: their folders are then not this call's to remove.
        guard loadError == nil else { throw Refusal.listUnreadable }
        let access = try claimForRemoval(library.root, refusal: .busy)
        defer { withExtendedLifetime(access) {} }
        for profile in list.profiles {
            try deleteMachineBecauseThePersonAsked(profile.id)
        }
        if access != nil {
            try FileManager.default.removeItem(at: library.root)
        }
        setupError = nil
        offeredImage = nil
        setup = library.setupState()
        measureDisk()
    }

    /// The machines' folders no profile in the list names: each named by a machine's identifier
    /// exactly as `VMLibrary.machineDirectory` writes it (anything else in the folder is not a
    /// machine's, and is not this app's to count or remove).
    nonisolated static func leftoverMachineIDs(in library: VMLibrary, named: Set<UUID>) throws -> [UUID] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: library.machinesDirectory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return names.compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name, !named.contains(id) else { return nil }
            return id
        }
    }

    /// Removes the machines' folders that no profile names (`leftovers`) — machines nothing can
    /// start, whose disks only took room. Only from the Disk Space sheet's own confirmation
    /// (scripts/check_deletion_paths.py); never while a machine runs or the setup is at work, nor
    /// while the list did not read. Each folder is looked at again here, not taken on the last
    /// count's word: one a profile names now stays.
    func deleteLeftoversBecauseThePersonAsked() throws {
        guard !hasRunning, running.isEmpty, activity == nil else { throw Refusal.busy }
        guard loadError == nil else { throw Refusal.listUnreadable }
        defer { measureDisk() }
        for id in try Self.leftoverMachineIDs(in: library, named: Set(list.profiles.map(\.id))) where helpers[id] == nil {
            guard let access = try claimForRemoval(library.machineDirectory(for: id), refusal: .machineRunning) else { continue }
            defer { withExtendedLifetime(access) {} }
            try FileManager.default.removeItem(at: library.machineDirectory(for: id))
            leftovers.removeValue(forKey: id)
        }
    }

    // MARK: Profiles

    enum Refusal: LocalizedError {
        /// The stored list did not read: nothing is written over it.
        case listUnreadable
        case machineRunning
        /// A machine runs, or the setup is at work: not while everything is removed.
        case busy

        var errorDescription: String? {
            switch self {
            case .listUnreadable: return L("vm.error.listUnreadable")
            case .machineRunning: return L("vm.error.deleteRunning")
            case .busy: return L("vm.error.busy")
            }
        }
    }

    private func claimForRemoval(_ directory: URL, refusal: Refusal) throws -> VMMachineAccess? {
        do { return try VMMachineAccess.claimIfPresent(directory) }
        catch where VMFailureKind.of(error) == .inUse { throw refusal }
    }

    /// Saves a new profile or a changed one; throws what is wrong with it (`VMProfile.validate`).
    func save(_ profile: VMProfile) throws {
        guard loadError == nil else { throw Refusal.listUnreadable }
        let isNew = list.profile(profile.id) == nil
        var updated = list
        try updated.save(profile)
        try updated.save(to: vault)
        list = updated
        if isNew { measureDisk() }
    }

    /// An entry of the Proxies section was edited (`AppModel.followProxyEntry`): the machines
    /// whose proxy it was take it from their next start (`VMProfiles.follow`) — a corrected
    /// password, a new port — as the Safari profiles do.
    func followProxyEntry(_ proxy: ProxySettings, previous: ProxySettings) {
        guard loadError == nil else { return }
        var updated = list
        guard !updated.follow(proxy, previous: previous).isEmpty else { return }
        do {
            try updated.save(to: vault)
            list = updated
        } catch {
            log.error("The machines' list was not saved after a proxy was edited: \(error.logKind, privacy: .public)")
        }
    }

    /// Deletes a profile's machine — its disk, with everything in its macOS — and the profile.
    /// Only from the person's Delete, confirmed (scripts/check_deletion_paths.py); never while the
    /// machine runs.
    func deleteMachineBecauseThePersonAsked(_ id: UUID) throws {
        guard running[id] == nil, helpers[id] == nil else { throw Refusal.machineRunning }
        guard loadError == nil else { throw Refusal.listUnreadable }
        let access = try claimForRemoval(library.machineDirectory(for: id), refusal: .machineRunning)
        defer { withExtendedLifetime(access) {} }
        var updated = list
        updated.remove(id)
        try updated.save(to: vault)
        list = updated
        pendingInitialStates.remove(id)
        defer { measureDisk() }
        problems[id] = nil
        exits[id] = nil
        guests[id] = nil
        diskUsage[id] = nil
        asleep.remove(id)
        wakeNotes[id] = nil
        guard access != nil else { return }
        do {
            try FileManager.default.removeItem(at: library.machineDirectory(for: id))
        } catch CocoaError.fileNoSuchFile {
            // A profile that was never started has no machine directory.
        }
    }

    // MARK: Running

    #if DEBUG
    func isFrontmostForCheck(_ id: UUID) -> Bool { helpers[id]?.isFrontmostForCheck == true }
    #endif

    func showRunningMachine(_ id: UUID) {
        guard running[id]?.phase == .running else { return }
        helpers[id]?.bringToFront()
    }

    /// Starts the profile's machine: its proxy is checked first (a machine whose proxy is down
    /// would reach nothing), its time zone and language follow where the proxy comes out when the
    /// profile says so, and the guest is told them through its shared folder.
    func start(_ id: UUID) { start(id, startAnew: nil) }

    func startAnewBecauseThePersonAsked(_ id: UUID, confirmed: VMConfirmedState) {
        start(id, startAnew: confirmed)
    }

    private func start(_ id: UUID, startAnew: VMConfirmedState?) {
        // A machine that has its disk starts without the base (the base may have been removed to
        // free the disk); one not made yet needs it, to be cloned from.
        guard running[id] == nil, helpers[id] == nil, let profile = list.profile(id) else { return }
        guard Self.availability == .available else {
            problems[id] = VMProblem(Self.availability == .insideVirtualMachine ? L("vm.unavailable.insideVM") : L("vm.unavailable.build"))
            return
        }
        guard isReady || library.machine(for: id).isComplete else {
            problems[id] = .keyed("vm.error.noBase")
            return
        }
        guard isAllowed() else {
            problems[id] = .keyed("vm.error.notInPlan")
            return
        }
        guard runningCount < VMRequirements.runningLimit else {
            problems[id] = .keyed("vm.error.limit")
            return
        }
        // A machine not made yet is a clone of the base's disk: not of one the base is writing now.
        if activity == .guestSetup, !library.machine(for: id).isComplete {
            problems[id] = .keyed("vm.error.baseOpen")
            return
        }
        // Not onto a disk that is nearly full — a machine's macOS writes all the time, and writes
        // that fail are a failing disk to it — and not a copy of the base's whole disk where
        // there is no room for one: said now, with the numbers, not after minutes of copying.
        if let problem = library.startEstimate(for: id).problem {
            problems[id] = Self.roomText(of: problem)
            return
        }
        problems[id] = nil
        wakeNotes[id] = nil
        guard let proxy = profile.proxy else {
            // Without a proxy the machine's UDP goes out as this Mac's own, as its TCP does — not
            // while the Mac's settings name a proxy, which the helper's connector then refuses.
            guard profile.asksWhereTheConnectionComesOut else {
                running[id] = Running(phase: .starting, udp: .direct)
                return launch(profile, through: nil, udp: .direct, startAnew: startAnew)
            }
            // The person's choice for this machine: its time zone and language are those of the
            // place this Mac's own connection comes out at (its VPN, when one is on) — asked now,
            // by this Mac, as a profile without a proxy asks. No answer does not keep the machine
            // from starting: it keeps the time zone and language it had, and the row says so.
            let attempt = Running(phase: .checkingProxy, udp: .direct)
            running[id] = attempt
            startupChecks[attempt.launchID] = Task { [weak self] in
                defer { self?.startupChecks.removeValue(forKey: attempt.launchID) }
                guard self?.checkedProfile(id, attempt: attempt, proxy: nil) != nil else { return }
                let userAgent = ProfileConfiguration().userAgent(hostSafariVersion: HostSafari.version)
                let exit = ProxyChecker.result(of: await ProxyGeoLookup.lookUp(proxy: nil, userAgent: userAgent,
                                                                              timeout: ProxyChecker.timeout))
                guard let self, var profile = self.checkedProfile(id, attempt: attempt, proxy: nil) else { return }
                if exit.isAlive, exit.countryCode != nil {
                    self.exits[id] = exit
                    let followed = profile.followingConnection(exit: exit)
                    if followed != profile {
                        profile = followed
                        try? self.save(profile)
                    }
                } else {
                    self.problems[id] = .keyed("vm.note.connectionUnknown")
                }
                guard self.runningCount < VMRequirements.runningLimit else {
                    self.running[id] = nil
                    self.problems[id] = .keyed("vm.error.limit")
                    return
                }
                if self.activity == .guestSetup, !self.library.machine(for: id).isComplete {
                    self.running[id] = nil
                    self.problems[id] = .keyed("vm.error.baseOpen")
                    return
                }
                self.running[id]?.phase = .starting
                self.launch(profile, through: nil, udp: .direct, startAnew: startAnew)
            }
            return
        }
        let attempt = Running(phase: .checkingProxy)
        running[id] = attempt
        startupChecks[attempt.launchID] = Task { [weak self] in
            defer { self?.startupChecks.removeValue(forKey: attempt.launchID) }
            guard self?.checkedProfile(id, attempt: attempt, proxy: proxy) != nil else { return }
            var transport = proxy
            // Resolve a VPN or link to this launch's own local SOCKS5 endpoint.
            // The helper must never receive the VPN server as its proxy.
            if proxy.localRelay != nil {
                do {
                    let route = try await LocalRelays.start(for: proxy, owner: attempt.launchID) { [weak self] _ in
                        guard let self, self.running[id]?.launchID == attempt.launchID else { return }
                        self.relayEnded(id, relay: proxy.localRelay)
                    }
                    guard self?.running[id]?.launchID == attempt.launchID else {
                        LocalRelays.stop(owner: attempt.launchID)
                        return
                    }
                    transport = ProxyRoutes.socks5(route, excludedDomains: proxy.excludedDomains)
                } catch {
                    guard let self, self.running[id]?.launchID == attempt.launchID else { return }
                    LocalRelays.stop(owner: attempt.launchID)
                    self.running[id] = nil
                    if case LocalRelays.Failure.openVPN(let failure) = error {
                        self.problems[id] = VMProblem(L("vm.error.openVPN"), detail: failure.text, action: .editProxy)
                    } else if case LocalRelays.Failure.pptp(let failure) = error {
                        self.problems[id] = VMProblem(L("vm.error.pptp"), detail: failure.text, action: .editProxy)
                    } else {
                        self.problems[id] = .keyed("vm.error.relay", action: .editProxy)
                    }
                    return
                }
            }
            let check = await VMCenter.checkProxy(transport, protocolSelection: proxy.localRelay == nil ? .configuredThenAlternative : .configured)
            guard let self, var profile = self.checkedProfile(id, attempt: attempt, proxy: proxy) else {
                LocalRelays.stop(owner: attempt.launchID)
                return
            }
            // A private VPN can be healthy while public geolocation hosts are
            // unreachable. Its authenticated packet tunnel is the startup check.
            let canLaunch: Bool
            switch proxy.localRelay {
            case .openVPN: canLaunch = OpenVPNTunnels.shared.isUp(attempt.launchID)
            case .pptp: canLaunch = PPTPTunnels.shared.isUp(attempt.launchID)
            default: canLaunch = check.isAlive
            }
            self.exits[id] = check.isAlive ? check : nil
            guard canLaunch else {
                LocalRelays.stop(owner: attempt.launchID)
                self.running[id] = nil
                switch proxy.localRelay {
                case .openVPN: self.problems[id] = .keyed("vm.error.openVPNEnded", action: .editProxy)
                case .pptp: self.problems[id] = .keyed("vm.error.pptpEnded", action: .editProxy)
                default: self.problems[id] = VMCenter.proxyProblem(proxy, check: check)
                }
                return
            }
            let followed = profile.followingProxy(check: check)
            if followed != profile {
                profile = followed
                try? self.save(profile)
            }
            // UDP (HTTP/3, WebRTC) for this run only where the check found the proxy carries it,
            // from where its pages leave; what could not be told keeps it off.
            transport = check.diagnosis?.transport(for: transport) ?? transport
            let udp = VMUDPRoute.forProxy(transport, check: check)
            self.running[id]?.udp = udp
            // The limit again: another machine may have started while the proxy was asked.
            guard self.runningCount < VMRequirements.runningLimit else {
                LocalRelays.stop(owner: attempt.launchID)
                self.running[id] = nil
                self.problems[id] = .keyed("vm.error.limit")
                return
            }
            // And the base again: it may have been opened meanwhile, and a machine not made yet
            // would be a copy of a disk the base is writing.
            if self.activity == .guestSetup, !self.library.machine(for: id).isComplete {
                LocalRelays.stop(owner: attempt.launchID)
                self.running[id] = nil
                self.problems[id] = .keyed("vm.error.baseOpen")
                return
            }
            self.running[id]?.phase = .starting
            self.launch(profile, through: transport, udp: udp, startAnew: startAnew)
        }
    }

    /// An earlier check may finish after Stop and a new Start, or while the saved proxy is edited.
    private func checkedProfile(_ id: UUID, attempt: Running, proxy: ProxySettings?) -> VMProfile? {
        guard running[id]?.launchID == attempt.launchID, running[id]?.phase == .checkingProxy else { return nil }
        guard let current = list.profile(id), current.proxy == proxy else {
            running[id] = nil
            problems[id] = .keyed("vm.error.proxyChanged")
            return nil
        }
        return current
    }

    /// The check of a machine's proxy before its start: does it work, where does it come out, its
    /// time zone — and, for a SOCKS5 proxy, whether it carries UDP: a UDP association and a STUN
    /// request through it to a STUN server named so that the proxy resolves it, then where its
    /// UDP leaves from against where its pages do (`ProxyChecker.udp`; only the proxy is talked
    /// to, never anything from this Mac directly). A machine's UDP (HTTP/3, WebRTC) goes through
    /// the proxy in that run only when it does (`VMUDPRoute`). The UDP check runs beside the
    /// lookup of where the proxy comes out: a proxy that answers costs a second or two more, one
    /// that takes the association and carries nothing up to nine. The Proxies section's two more
    /// tunnels for a steady latency, which the machines' list does not show, are not made.
    static func checkProxy(_ proxy: ProxySettings, protocolSelection: ProxyProbe.ProtocolSelection = .configuredThenAlternative) async -> ProxyCheckResult {
        await ProxyChecker.check(proxy, latencySamples: 1, triesUDP: true, protocolSelection: protocolSelection)
    }

    /// Why a machine whose proxy did not pass its check was not started: what the check found, in
    /// the words the Proxies section has for it (`ProxyReport`) — a login the proxy rejects is not
    /// a proxy that is down, and asks something else of the person — and what to do about it.
    static func proxyProblem(_ proxy: ProxySettings, check: ProxyCheckResult) -> VMProblem {
        let report = ProxyReport(proxy: proxy, check: check)
        guard let explanation = report.explanation else { return .keyed("vm.error.proxyDown", action: .editProxy) }
        return VMProblem(report.state.title, detail: ([explanation] + [report.advice].compactMap { $0 }).joined(separator: " "),
                         action: .editProxy)
    }

    /// `udp`: where the machine's UDP goes in this run (`VMUDPRoute`); nil keeps it off.
    private func launch(_ profile: VMProfile, through transport: ProxySettings?, udp: VMUDPRoute?, startAnew: VMConfirmedState?) {
        let id = profile.id
        do {
            excludeFromBackups()
            var routed = profile
            routed.proxy = transport
            let helper = VMHelperProcess(onEvent: { [weak self] event in self?.take(event, of: id) },
                                         onEnd: { [weak self] failure in self?.ended(id, failure: failure) })
            var words = Self.helperTexts
            if profile.transfersFiles {
                words.merge(Self.fileTransferTexts(for: profile.language ?? guests[id]?.languageNow)) { _, new in new }
            }
            let hostCores = ProcessInfo.processInfo.activeProcessorCount
            var request = VMHelperRequest.run(profile: routed, library: library,
                                              hostCores: hostCores, texts: words, udp: udp)
            if profile.transfersFiles, profile.language == nil {
                request.fileTransferLocalizations = Dictionary(uniqueKeysWithValues: Localization.supported.map {
                    ($0, Self.fileTransferTexts(for: $0))
                })
            }
            // The app's own "animations off": the start's cover moves nothing, as under Reduce Motion.
            if !AppearancePreferences.animationsEnabled { request.reducesMotion = true }
            request.windowBar = Self.windowBar(for: profile, exit: exits[id], udp: udp)
            request.guestSettingsText = VMGuestSettings(profile: profile).text
            request.guestToolsDirectory = Bundle.main.resourceURL?.appendingPathComponent("VMGuest").path
            request.placesWallpaper = profile.lumenWallpaper ? true : nil
            request.startAnew = startAnew
            running[id]?.allocation = VMResources(profile: profile, hostCores: hostCores)
            try helper.start(request)
            helpers[id] = helper
        } catch {
            if let state = running[id] { LocalRelays.stop(owner: state.launchID) }
            running[id] = nil
            problems[id] = VMProblem(errorText(error))
        }
    }

    private func take(_ event: VMHelperEvent, of id: UUID) {
        switch event.kind {
        case .started:
            if running[id]?.phase == .starting {
                running[id]?.phase = .running
                var updated = list
                updated.markLaunched(id)
                if (try? updated.save(to: vault)) != nil { list = updated }
            }
            running[id]?.woke = event.woke == true
            wakeNotes[id] = event.notWoken.flatMap(VMWakeRefusal.init(rawValue:))
            // Started anew, its macOS has what the one before wrote for "the next start"; woken,
            // it is the macOS that wrote it.
            if event.woke == true {
                startedAnew[id] = nil
            } else {
                let start = running[id]?.startedAt ?? Date()
                startedAnew[id] = start
                guests[id] = guests[id]?.asOf(start: start, written: nil)
            }
            // Woken or started anew, the saved state is used up.
            asleep.remove(id)
            readGuestStatus(of: id)
        case .traffic:
            // Said every two seconds while the machine's network carries anything: the rows that
            // show it are told once, and only of a change — not once for each of six fields.
            guard var state = running[id] else { break }
            state.bytesUp = event.bytesUp ?? 0
            state.bytesDown = event.bytesDown ?? 0
            state.connections = event.connections ?? 0
            state.trouble = event.trouble.flatMap(VMNetworkTrouble.init(rawValue:))
            state.troubleDetail = event.troubleDetail
            state.viaSystemProxy = event.viaSystemProxy ?? false
            if state != running[id] { running[id] = state }
        case .hosts:
            // Only while the panel asks: an answer that comes after it was closed is dropped.
            if hosts[id] != nil { hosts[id] = event.hosts ?? [] }
        case .stopped where event.notWoken == VMWakeRefusal.failed.rawValue:
            problems[id] = .keyed(event.asleep == true ? "vm.row.wakeRetry" : "vm.row.wakeLost")
        case .placement:
            if let request = event.placementRequest { onPlacement?(id, request, event.placement) }
        case .notKept:
            // Instant wake could not keep the machine as it was — its state was not saved: its
            // macOS is shut down instead, which the row says from now on ("shutting down…", not
            // "saving…"), and why stays in the row until the machine's next start.
            running[id]?.shuttingDown = true
            problems[id] = Self.notKeptText(kind: event.failureKind, message: event.message, lowSpace: event.lowSpaceAtSave == true)
        default:
            break
        }
    }

    /// The local relay no longer serves the machine. End the run using the same
    /// shutdown or save path as closing its window.
    private func relayEnded(_ id: UUID, relay: ProxySettings.LocalRelay?) {
        guard let state = running[id], state.phase != .stopping else { return }
        switch relay {
        case .openVPN: problems[id] = .keyed("vm.error.openVPNEnded")
        case .pptp: problems[id] = .keyed("vm.error.pptpEnded")
        default: problems[id] = .keyed("vm.error.relayEnded")
        }
        running[id]?.restartForTools = false
        stop(id)
    }

    private func ended(_ id: UUID, failure: VMProblem?) {
        let restart = running[id]?.restartForTools == true && failure == nil && !closingLibrary
        if let state = running[id] { LocalRelays.stop(owner: state.launchID) }
        helpers[id] = nil
        let files = library.machine(for: id)
        if let access = try? files.claim() {
            withExtendedLifetime(access) { try? VMClipboardTransfer(files: files).discard() }
        }
        running[id] = nil
        hosts[id] = nil
        if let failure { problems[id] = failure }
        if library.machine(for: id).hasSavedState { asleep.insert(id) } else { asleep.remove(id) }
        readGuestStatus(of: id)
        measureDisk()
        if restart { start(id) }
    }

    func restartForTools(_ id: UUID) {
        guard running[id]?.phase == .running, !closingLibrary, isAllowed() else { return }
        running[id]?.restartForTools = true
        shutDown(id)
    }

    func updateTools(_ id: UUID) {
        guard let state = running[id] else {
            start(id)
            running[id]?.requestedToolsUpdate = true
            return
        }
        guard state.phase == .running, isAllowed() else { return }
        let version = guests[id]?.toolsVersion ?? 0
        guard version < VMGuestTools.version, guests[id]?.toolsRestartPending != true else { return }
        if version >= VMGuestTools.checksOnWakeFrom {
            let files = library.machine(for: id)
            do {
                try VMShareFile.write(Data(), to: files.share.appendingPathComponent("lumen-check-tools"),
                                      stagingIn: files.directory)
            } catch {
                problems[id] = VMProblem(errorText(error))
                return
            }
        }
        if version >= VMGuestTools.readOnlyToolsFrom {
            helpers[id]?.send(.toolsGuide(true))
        }
        showRunningMachine(id)
    }

    /// Shuts the machine's macOS down as its own menu would, whatever its instant wake says:
    /// nothing is kept for the next start.
    func shutDown(_ id: UUID) {
        guard let state = running[id], state.phase != .checkingProxy else { return stop(id) }
        running[id]?.phase = .stopping
        running[id]?.shuttingDown = true
        helpers[id]?.send(.shutdown)
    }

    /// Take the identity before showing the confirmation. Never remove anything
    /// here. The helper will hold the machine lock when it acts on the choice.
    func stateForConfirmation(_ id: UUID) -> VMConfirmedState? {
        guard running[id] == nil, helpers[id] == nil else { return nil }
        let files = library.machine(for: id)
        do {
            let access = try files.claim()
            defer { withExtendedLifetime(access) {} }
            return try VMConfirmedState(files)
        } catch {
            problems[id] = Self.failureText(kind: VMFailureKind.of(error) ?? .stateChanged, message: error.localizedDescription)
            if !files.hasSavedState { asleep.remove(id) }
            return nil
        }
    }

    /// The network panel of a running machine was opened or closed: the helper says where the
    /// machine connects only while it is open.
    func watchNetwork(of id: UUID, _ watching: Bool) {
        if watching {
            guard helpers[id] != nil else { return }
            if hosts[id] == nil { hosts[id] = [] }
            helpers[id]?.send(.hosts(true))
        } else {
            hosts[id] = nil
            helpers[id]?.send(.hosts(false))
        }
    }

    /// Blocks a host for the machine: at once in the running machine, and — written into its
    /// profile — at every later start. Throws what is wrong with the name or the list.
    func block(_ host: String, in id: UUID) throws {
        guard let name = VMProfile.blockedHost(host), var profile = list.profile(id) else {
            throw CoreError.invalidConfiguration("a blocked name must be a host name such as ads.example.com")
        }
        if !profile.blockedHosts.contains(name) {
            profile.blockedHosts.append(name)
            try save(profile)
        }
        helpers[id]?.send(.block(name))
    }

    /// Whether a host is one the machine's profile blocks, or under one.
    func isBlocked(_ host: String, in id: UUID) -> Bool {
        guard let profile = list.profile(id) else { return false }
        return profile.blockedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Puts the front window of the machine's macOS full screen, or back (the key a person would
    /// press for it).
    func toggleGuestFullScreen(_ id: UUID) {
        helpers[id]?.send(.fullScreen)
    }

    /// Closes the machine: with instant wake it is put to sleep as it is; otherwise its macOS is
    /// shut down as its own menu would.
    func stop(_ id: UUID) {
        guard let state = running[id] else { return }
        // Publish the requested stop even when no helper exists yet, so
        // observers can distinguish cancellation from startup failure.
        running[id]?.phase = .stopping
        if state.phase == .checkingProxy {
            running[id] = nil
            startupChecks.removeValue(forKey: state.launchID)?.cancel()
            LocalRelays.stop(owner: state.launchID)
            return
        }
        helpers[id]?.stop()
    }

    /// Ends the machine now, as pulling a Mac's plug would: for one that does not shut down. One
    /// whose proxy is still being checked has no machine yet: its start is called off.
    func forceStop(_ id: UUID) {
        if running[id]?.restartForTools == true { running[id]?.restartForTools = false }
        guard let helper = helpers[id] else { return stop(id) }
        helper.kill()
    }

    /// Lock and Quit: every machine is shut down, the setup paused, and this waits until the
    /// helpers have ended — a machine that does not shut down in time is ended.
    func stopAll(mayExtendSave: @MainActor () -> Bool = { false }) async {
        // This center belongs to the closing vault. Do not start another full
        // disk inventory for every machine that finishes during shutdown.
        closingLibrary = true
        measureAgain = false
        switch activity {
        case .asking?:
            setupRun = nil
            setupHelper?.terminate()
            setupHelper = nil
            activity = nil
            importingFile = false
        case .downloading?: pauseDownload()
        case .installing?: cancelInstallation()
        case .guestSetup?: closeBase()
        case nil: break
        }
        for id in Array(running.keys) { stop(id) }
        // Only an ordinary Quit may give a progressing save extra time.
        // Keep separate deadlines so one writer cannot prolong a stalled guest.
        let start = ContinuousClock.now
        var watches: [UUID: VMStateWriteWatch] = [:]
        var samplers: [Task<Void, Never>] = []
        defer { samplers.forEach { $0.cancel() } }
        if mayExtendSave() {
            for id in helpers.keys {
                let watch = VMStateWriteWatch()
                watches[id] = watch
                samplers.append(watch.observe(library.machine(for: id).state))
            }
        }
        await shutdownWait.wait(upTo: .seconds(75)) { self.hasRunning }
        guard hasRunning else { return }
        setupHelper?.kill()
        var ending = Set<UUID>()
        while true {
            let allow = mayExtendSave()
            var writing = false
            for (id, helper) in helpers where !ending.contains(id) {
                if allow, watches[id]?.stillWriting(since: start) == true {
                    writing = true
                } else {
                    ending.insert(id)
                    helper.kill()
                }
            }
            guard writing else { break }
            await shutdownWait.wait(upTo: .seconds(2)) { self.hasRunning }
        }
        await shutdownWait.wait(upTo: .seconds(12)) { self.hasRunning }
    }

    // MARK: What the machines say and take

    /// Read the saved states once off the UI thread when the vault opens. A machine that has
    /// started, stopped or been removed in the meantime takes its state from that action.
    private func readInitialMachineStates() {
        let ids = list.profiles.map(\.id)
        guard !ids.isEmpty else { return }
        pendingInitialStates = Set(ids)
        let library = self.library
        Task { [weak self] in
            let records = await Task.detached(priority: .utility) {
                let entries = try? FileManager.default.contentsOfDirectory(atPath: library.machinesDirectory.path)
                let onDisk = entries.map { Set($0.compactMap(UUID.init(uuidString:))) }
                var records: [UUID: (sleeping: Bool, guest: Result<VMGuestStatus, VMShareFile.Refusal>)] = [:]
                for id in ids where onDisk?.contains(id) != false {
                    let files = library.machine(for: id)
                    records[id] = (files.hasSavedState, VMGuestStatus.readMachine(files))
                }
                return records
            }.value
            guard let self else { return }
            var sleeping = self.asleep
            var guests = self.guests
            for profile in self.list.profiles where self.pendingInitialStates.contains(profile.id) {
                guard let record = records[profile.id] else { continue }
                if record.sleeping { sleeping.insert(profile.id) }
                if let status = self.accepted(record.guest) {
                    guests[profile.id] = self.currentStatus(status, of: profile, written: nil)
                }
            }
            self.pendingInitialStates.removeAll()
            if sleeping != self.asleep { self.asleep = sleeping }
            if guests != self.guests { self.guests = guests }
        }
    }

    private func currentStatus(_ status: VMGuestStatus, of profile: VMProfile, written: Date?) -> VMGuestStatus {
        let current = status.asOf(start: startedAnew[profile.id], written: written)
        if let installed = current.toolsVersion {
            let settings = VMGuestSettings(profile: profile)
            if current.toolsUpdatePending(for: settings), guests[profile.id]?.toolsUpdatePending(for: settings) != true {
                log.notice("Guest tools update pending after startup: installed version \(installed, privacy: .public)")
            }
        }
        return current
    }

    /// What a machine's guest says of itself (`VMGuestStatus`), read off the main thread as a file
    /// the guest may have made anything of: a link, a pipe or a file too large is ignored, and the
    /// log says of it its kind only.
    private func readGuestStatus(of id: UUID) {
        pendingInitialStates.remove(id)
        let launchID = running[id]?.launchID
        let files = library.machine(for: id)
        Task { [weak self] in
            // Read serially for the lifetime of this launch. The installer can finish
            // at any time, even when the machine has been awake for hours.
            var waitingSince = ContinuousClock.now
            var lastRefusal: VMShareFile.Refusal?
            repeat {
                let (read, written) = await Task.detached(priority: .utility) {
                    let written = (try? FileManager.default.attributesOfItem(atPath: files.status.path))?[.modificationDate] as? Date
                    return (VMGuestStatus.readMachine(files), written)
                }.value
                guard let self, self.running[id]?.launchID == launchID, let profile = self.list.profile(id) else { return }
                let status: VMGuestStatus?
                switch read {
                case .success(let report):
                    lastRefusal = nil
                    status = report
                case .failure(let refusal):
                    if refusal != lastRefusal { _ = self.accepted(read) }
                    lastRefusal = refusal
                    status = nil
                }
                let reportState = VMGuestStatus.ReportState.resolve(
                    status, written: written, startedAnew: self.startedAnew[id],
                    waitingFor: waitingSince.duration(to: .now))
                if reportState == .current { waitingSince = .now }
                if let state = self.running[id], state.reportState != reportState {
                    self.running[id]?.reportState = reportState
                }
                // Preserve the last known version if the report disappears or is incomplete.
                if let status, (status.toolsVersion ?? 0) > 0 {
                    let current = self.currentStatus(status, of: profile, written: written)
                    if self.guests[id] != current {
                        self.guests[id] = current
                        if (current.installedToolsVersion ?? 0) >= VMGuestTools.version {
                            self.helpers[id]?.send(.toolsGuide(false))
                        }
                    }
                    if self.running[id]?.requestedToolsUpdate == true, self.running[id]?.hasCurrentReport == true {
                        self.running[id]?.requestedToolsUpdate = false
                        self.updateTools(id)
                    }
                }
                guard self.running[id]?.phase == .running else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            } while !Task.isCancelled
        }
    }

    /// The status, or nil — with a word in the log when the file was there and was not one to read.
    private func accepted(_ read: Result<VMGuestStatus, VMShareFile.Refusal>) -> VMGuestStatus? {
        switch read {
        case .success(let status):
            return status
        case .failure(let refusal):
            if refusal != .missing {
                log.notice("A machine's status file was not read: \(refusal.rawValue, privacy: .public)")
            }
            return nil
        }
    }

    /// What each machine, and the base, takes on disk — counted off the main thread (a sparse
    /// disk's written blocks, not its length).
    func measureDisk() {
        guard !closingLibrary else { return }
        lastMeasure = Date()
        if measuringDisk {
            measureAgain = true
            return
        }
        measuringDisk = true
        let library = self.library
        let ids = list.profiles.map(\.id)
        let listRead = loadError == nil
        let baseID = Self.baseID
        let downloadsID = Self.downloadsID
        Task.detached(priority: .utility) { [weak self] in
            var usage: [UUID: Int64] = [:]
            // Count a machine’s private blocks where the filesystem reports them.
            for id in ids { usage[id] = VMLibrary.allocatedSize(of: library.machineDirectory(for: id), ownOnly: true) }
            let base = VMLibrary.baseAllocation(of: library.baseDirectory)
            usage[baseID] = base.total
            usage[downloadsID] = VMLibrary.allocatedSize(of: library.downloadsDirectory)
            var leftovers: [UUID: Int64] = [:]
            if listRead {
                for id in (try? VMCenter.leftoverMachineIDs(in: library, named: Set(ids))) ?? [] {
                    // What removing it gives back: its own blocks — all of them, for a machine
                    // cloned from a base that has since been set up again.
                    leftovers[id] = VMLibrary.allocatedSize(of: library.machineDirectory(for: id), ownOnly: true)
                }
            }
            let counted = usage
            let found = leftovers
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.measuringDisk = false
                if self.measureAgain {
                    self.measureAgain = false
                    self.measureDisk()
                } else {
                    self.basePrivateBytes = base.privateBytes
                    self.diskUsage = counted
                    self.leftovers = found
                }
            }
        }
    }

    /// Tens of gigabytes that change all the time: not this Mac's backups' to carry.
    private func excludeFromBackups() {
        try? FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true)
        var url = library.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// A download or an installation of hours is not for the Mac's sleep to cut.
    private func holdAwake(_ hold: Bool) {
        if hold, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                          reason: "Setting up virtual machines")
        } else if !hold, let token = awake {
            ProcessInfo.processInfo.endActivity(token)
            awake = nil
        }
    }

    /// What a failure the helper reports is said as: for a kind the app has words for
    /// (`VMFailureKind`), a short line and what to do; for any other, that the machine did not
    /// start. The system's own words, English whatever the interface, go to the log, never to the
    /// screen (a row said "Техническая подробность: The maximum supported number of active
    /// virtual machines has been reached.").
    static func failureText(kind: VMFailureKind?, message: String?) -> VMProblem {
        let detail = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !detail.isEmpty {
            let log = Logger(subsystem: "PrivacyBrowser", category: "VirtualMachines")
            if let kind {
                log.error("A machine's failure (\(kind.rawValue, privacy: .public)): \(detail, privacy: .private)")
            } else {
                log.error("A machine's failure of no kind the app knows: \(detail, privacy: .private)")
            }
        }
        guard let kind else { return .keyed(detail.isEmpty ? "vm.error.unknown" : "vm.failure.other") }
        return .keyed("vm.failure.\(kind.rawValue)", action: kind == .noRoom ? .storage : nil)
    }

    /// What the row says of a machine with instant wake that was shut down instead of kept as it
    /// was, because its state could not be saved: a full disk by name, anything else as that.
    static func notKeptText(kind: VMFailureKind?, message: String?, lowSpace: Bool = false) -> VMProblem {
        if kind == .noRoom { return .keyed("vm.row.notKept.noRoom", action: .storage) }
        if let message, !message.isEmpty {
            Logger(subsystem: "PrivacyBrowser", category: "VirtualMachines")
                .error("A machine's state was not kept: \(message, privacy: .private)")
        }
        if lowSpace { return .keyed("vm.row.notKept.lowSpace", action: .storage) }
        return .keyed("vm.row.notKept")
    }

    /// Why a machine is not started onto a disk that is nearly full (`VMStartRoom`), with the
    /// numbers.
    static func roomText(of problem: VMStartRoom.Problem) -> VMProblem {
        switch problem {
        case .full(let needed, let free):
            return VMProblem(String(format: L("vm.error.diskFull"), VMText.bytes(needed), VMText.bytes(free)),
                             detail: L("vm.error.diskFull.detail"), action: .storage)
        case .copy(let needed, let free):
            return VMProblem(String(format: L("vm.error.diskCopy"), VMText.bytes(needed), VMText.bytes(free)),
                             detail: L("vm.error.diskCopy.detail"), action: .storage)
        }
    }

    /// What the bar at the top of the machine's window says (`MachineTitleBar`): the exit's flag and
    /// country, the proxy as the person knows it (a link by its kind and server, never its secret),
    /// the exit's address, whether UDP goes through in this run; and the proxy — or the link's
    /// server — to time the answer of. Nothing to time without a proxy.
    static func windowBar(for profile: VMProfile, exit: ProxyCheckResult?, udp: VMUDPRoute?) -> VMHelperRequest.WindowBar {
        let code = (exit?.countryCode ?? profile.countryCode)?.uppercased()
        let showsCountry = profile.proxy != nil || profile.localeFollowsConnection
        let country = showsCountry ? code.map { CountryNames.name(for: $0) } : nil
        var route = L("vm.bar.direct")
        if let proxy = profile.proxy {
            let host = proxy.host.contains(":") ? "[\(proxy.host)]" : proxy.host
            if proxy.isOpenVPN {
                route = "OpenVPN " + host // l10n: not text — protocol and host
            } else if proxy.kind == .pptp {
                route = "PPTP " + host // l10n: not text — protocol and host
            } else {
                route = proxy.kind == .xray ? (proxy.shareLink?.scheme.displayName ?? "Xray") + " " + host : host // l10n: not text
            }
        }
        return VMHelperRequest.WindowBar(countryCode: showsCountry ? code : nil, country: country, route: route,
                                         exitIP: profile.proxy == nil ? nil : exit?.exitIP,
                                         udp: udp.map(\.carriesUDP), udpText: udp.map { L("vm.row.udp.\($0.rawValue)") },
                                         pingHost: profile.proxy?.host, pingPort: profile.proxy?.port)
    }

    /// The helper's few words, in the person's language (it has no strings of its own).
    private static func fileTransferTexts(for language: String?) -> [String: String] {
        let code = language.flatMap { Locale(identifier: $0).language.languageCode?.identifier }
        let bundle = code.flatMap { Localization.supported.contains($0) ? Bundle.main.path(forResource: $0, ofType: "lproj") : nil }
            .flatMap(Bundle.init(path:)) ?? Localization.bundle
        let keys = ["drop", "dropDetail", "files", "fromVM", "toVM", "choose", "incoming", "unavailable", "receive", "empty", "save", "failed", "sent", "saved", "ready", "waiting", "old", "unmounted", "pending", "image", "cancel", "cancelling", "cancelled", "retry", "close"]
        return Dictionary(uniqueKeysWithValues: keys.map { key in
            ("files." + key, bundle.localizedString(forKey: "vm.files." + key, value: nil, table: nil))
        })
    }

    static var helperTexts: [String: String] {
        ["stop": L("vm.window.stop"), "stopQuestion": L("vm.window.stopQuestion"), "stopDetail": L("vm.window.stopDetail"),
         "stopNow": L("vm.window.stopNow"), "cancel": L("common.cancel"), "stopping": L("vm.window.stopping"),
         "sleep": L("vm.window.sleep"), "sleeping": L("vm.window.sleeping"),
         "clipboard": L("vm.window.clipboard"),
         "toolsTitle": L("vm.tools.updateButton"), "toolsGuide": L("vm.row.tools.updateManual"),
         "clipboardTools": L("vm.window.clipboardTools"),
         "clipboardImportOnly": L("vm.window.clipboardImportOnly"),
         "clipboardWait": L("vm.window.clipboardWait"),
         "clipboardDenied": L("vm.window.clipboardDenied"),
         "clipboardFailed": L("vm.window.clipboardFailed"),
         "guestFullScreen": L("vm.window.guestFullScreen"), "nextStartQuestion": L("vm.window.nextStartQuestion"),
         "nextStartDetail": L("vm.window.nextStartDetail"), "keep": L("vm.window.keep"),
         "bar.ping": L("vm.bar.ping"), "bar.ping.none": L("vm.bar.ping.none"), "bar.ping.help": L("vm.bar.ping.help"),
         "bar.traffic.help": L("vm.row.traffic.help"), "bar.locale": Localization.locale.identifier]
            .merging(VMNetworkTrouble.allCases.map { ("trouble." + $0.rawValue, L("vm.window.trouble")) }) { first, _ in first }
            .merging(coverTexts) { first, _ in first }
    }

    /// The words of the cover over a machine's start (MachineCover), as its request carries them.
    static var coverTexts: [String: String] {
        [MachineCoverTexts.captionKey: L("vm.cover.caption"), MachineCoverTexts.key(.boot): L("vm.cover.boot"),
         MachineCoverTexts.key(.signin): L("vm.cover.signin"), MachineCoverTexts.key(.locale): L("vm.cover.locale"),
         MachineCoverTexts.key(.look): L("vm.cover.look"), MachineCoverTexts.key(.wallpaper): L("vm.cover.wallpaper"),
         MachineCoverTexts.key(.safari): L("vm.cover.safari"), MachineCoverTexts.longerKey: L("vm.cover.longer"),
         MachineCoverTexts.showKey: L("vm.cover.show"), MachineCoverTexts.timedOutKey: L("vm.cover.timedOut"),
         MachineCoverTexts.labelKey: L("vm.cover.label")]
    }
}

#if DEBUG
extension VMCenter {
    static func checkStorageDisplay(vault: UnlockedVault) async throws -> (VMCenter, VMProblem) {
        typealias Failure = SettingsFlowCheck.Failure
        let library = VMLibrary(vaultDirectory: vault.root)
        let center = VMCenter(vault: vault, library: library) { _ in }
        let profile = VMProfile(name: "Studio", opensSafari: false, instantWake: true)
        let files = library.machine(for: profile.id)
        for folder in [library.baseDirectory, files.directory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data(repeating: 7, count: 16 << 20).write(to: library.base.disk)
        guard clonefile(library.base.disk.path, files.disk.path, 0) == 0 else {
            throw Failure(reason: "Need a clone-capable test volume")
        }
        try Data(repeating: 8, count: 2 << 20).write(to: library.base.auxiliaryStorage)
        try center.save(profile)
        center.measureDisk()
        for _ in 0..<100 {
            if !center.measuringDisk { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard center.basePrivateBytes == 2 << 20, center.diskUsage[baseID] == 18 << 20 else {
            throw Failure(reason: "The base measurement did not separate shared blocks")
        }
        let failure = NSError(domain: VMFailureKind.virtualizationDomain, code: 11)
        let event = VMHelperEvent.unsavedState(failure, available: 32 << 20)
        center.take(event, of: profile.id)
        center.ended(profile.id, failure: nil)
        guard let problem = center.problems[profile.id], problem == .keyed("vm.row.notKept.lowSpace", action: .storage) else {
            throw Failure(reason: "Low space action lost after shutdown")
        }
        return (center, problem)
    }

    /// Exercise the actual Lock/Quit deadline. Only the test child is suspended.
    /// Its disk is a clone under a fresh, disposable settings fixture.
    static func checkSaveTimeout(vault: UnlockedVault, base: URL, lateSave: Bool) async throws {
        typealias Failure = SettingsFlowCheck.Failure
        let library = VMLibrary(vaultDirectory: vault.root)
        let center = VMCenter(vault: vault, library: library) { _ in }
        try FileManager.default.createDirectory(at: library.machinesDirectory, withIntermediateDirectories: true)
        let id = UUID()
        let files = library.machine(for: id)
        var request = VMHelperRequest(mode: .run, machineDirectory: files.directory.path,
                                      baseDirectory: base.appendingPathComponent("base").path,
                                      cores: 2, memoryBytes: 4 << 30, diskBytes: 64 << 30,
                                      display: .init(pixelsWide: 1280, pixelsHigh: 800, pixelsPerInch: 110),
                                      network: .closed, sound: false, keepsState: true,
                                      stateStamp: "timeout-fixture", windowTitle: "Lumen VM save check")
        request.libraryDirectory = library.root.path
        request.sharesClipboard = false
        request.transfersFiles = false
        func wait(_ reason: String, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while !ready() {
                guard ContinuousClock.now < deadline else { throw Failure(reason: reason) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func boot() async throws -> VMHelperProcess {
            let helper = VMHelperProcess(onEvent: { [weak center] in center?.take($0, of: id) },
                                         onEnd: { [weak center] in center?.ended(id, failure: $0) })
            center.running[id] = Running(phase: .starting, udp: .direct)
            try helper.start(request)
            center.helpers[id] = helper
            try await wait("No start event") { center.running[id]?.phase == .running || !center.isRunning(id) }
            guard center.isRunning(id) else { throw Failure(reason: center.problems[id]?.text ?? "Test guest failed to start") }
            return helper
        }
        defer {
            if let helper = center.helpers[id] {
                helper.resumeTestChild()
                helper.kill()
            }
        }
        let child = try await boot()
        if lateSave, !child.pauseTestChild() { throw Failure(reason: "Could not delay the save") }
        let start = ContinuousClock.now
        let closing = Task { await center.stopAll(mayExtendSave: { true }) }
        if lateSave {
            // Exercise the real file writer near the deadline, then hold its
            // completion past 75 seconds. Only suspend our own disposable helper.
            try await Task.sleep(for: .seconds(60))
            child.resumeTestChild()
        }
        try await wait("No save in progress") {
            ((try? files.state.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
        }
        guard child.pauseTestChild(), !files.hasSavedState else { throw Failure(reason: "Missed the save") }
        if lateSave {
            center.stop(id)
            try await Task.sleep(until: start + .seconds(84), clock: .continuous)
            guard center.isRunning(id), !files.hasSavedState else {
                throw Failure(reason: "Late writer ended early or appeared saved while paused")
            }
            child.resumeTestChild()
            await closing.value
            guard !center.isRunning(id), center.asleep.contains(id), files.hasSavedState else {
                throw Failure(reason: "Late save failed")
            }
            print("PASS repeated close and late save in", start.duration(to: .now))
            _ = try await boot()
            guard center.running[id]?.woke == true else { throw Failure(reason: "Late save did not wake") }
            await center.stopAll()
            guard !center.isRunning(id), files.hasSavedState else { throw Failure(reason: "Final save failed") }
            print("PASS woke the late save and saved again")
            return
        }
        print("Temporary guest paused during save. Waiting for the normal shutdown deadline.")
        await closing.value
        let elapsed = start.duration(to: .now)
        guard elapsed >= .seconds(75), elapsed < .seconds(95), !center.isRunning(id),
              !center.asleep.contains(id), !files.hasSavedState else {
            throw Failure(reason: "Incorrect deadline or saved state after timeout")
        }
        print("PASS timed out after", elapsed, "without claiming a saved guest")
        _ = try await boot()
        guard center.running[id]?.woke == false, center.wakeNotes[id] == .stale else {
            throw Failure(reason: "Missing stale-state notice")
        }
        await center.stopAll()
        guard center.asleep.contains(id), files.hasSavedState else { throw Failure(reason: "Retry did not save") }
        _ = try await boot()
        guard center.running[id]?.woke == true else { throw Failure(reason: "Retry did not wake") }
        await center.stopAll()
        guard !center.isRunning(id), files.hasSavedState else { throw Failure(reason: "Final stop failed") }
        print("PASS cold start with notice, fresh save, wake and final save")
    }
}
#endif
