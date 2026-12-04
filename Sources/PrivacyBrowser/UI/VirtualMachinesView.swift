import BrowserCore
import SwiftUI

/// The Profiles window's Virtual machines section (docs/VM.md): profiles that are whole Macs.
///
/// Signed in, the person adds the machines here: the macOS they run is fetched from Apple by the
/// app — none of it is in the app's own download — installed, and set up once; from then on each
/// profile's machine is made from it in a moment. The section says what that takes before it
/// takes it: the gigabytes, the memory, Apple's limit of two machines at once.
struct VirtualMachinesView: View {
    @EnvironmentObject private var model: AppModel
    var openAccount: () -> Void = {}

    var body: some View {
        if let center = model.virtualMachines {
            VirtualMachinesScreen(center: center, license: model.license, proxyList: model.proxyList, openAccount: openAccount)
        } else {
            LumenEmptyHint(symbol: "macwindow.on.rectangle", text: L("vm.unavailable.build"))
        }
    }
}

struct VirtualMachinesScreen: View {
    @ObservedObject var center: VMCenter
    @ObservedObject var license: LicenseModel
    let proxyList: ProxyListModel?
    let openAccount: () -> Void

    @State private var editing: VMEditorView.Draft?
    @State private var deleting: VMProfile?
    /// The machine whose network panel is open; and the sleeping one the person asked to start anew.
    @State private var networkOf: VMProfile?
    @State private var startingAnew: (id: UUID, name: String, confirmed: VMConfirmedState)?
    @State private var showingStorage = false
    @State private var showingTemplates = false
    @State private var chosenTemplate: VMMachineTemplate?
    @State private var selectedID: UUID?
    @State private var error: String?

    private enum Stage: Equatable { case unavailable(String), signedOut, notInPlan, setup, machines }

    /// The plan has virtual machines: the team plan's (`LicenseModel.allowsVirtualMachines`).
    private var allowed: Bool { license.allowsVirtualMachines }

    private var stage: Stage {
        switch VMCenter.availability {
        case .notAppleSilicon: return .unavailable(L("vm.unavailable.intel"))
        case .sandboxed, .notInThisBuild: return .unavailable(L("vm.unavailable.build"))
        case .insideVirtualMachine: return .unavailable(L("vm.unavailable.insideVM"))
        case .available: break
        }
        if license.isConfigured, !license.record.isSignedIn { return .signedOut }
        // Machines there are stay in the list whatever became of the plan or of the base system —
        // to be seen, started where they can be, and deleted.
        if center.isReady || !center.profiles.isEmpty { return .machines }
        return allowed ? .setup : .notInPlan
    }

    /// The opening and the setup stand in the middle of the section when it is taller than they
    /// are; a list starts at its top.
    private var centersContent: Bool { stage != .machines }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header
                GeometryReader { geometry in
                    ScrollView {
                        content(width: geometry.size.width)
                            .padding(.horizontal, geometry.size.width < 500 ? 14 : 28)
                            .padding(.bottom, 28)
                            .frame(maxWidth: 1180, alignment: .leading)
                            .frame(maxWidth: .infinity, minHeight: geometry.size.height,
                                   alignment: centersContent ? .leading : .topLeading)
                    }
                }
            }
            if stage == .machines, let selectedID, let profile = center.profiles.first(where: { $0.id == selectedID }) {
                inspector(profile)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(item: $editing) { draft in
            VMEditorView(center: center, proxies: proxyList?.entries ?? [], draft: draft)
        }
        .sheet(isPresented: $showingTemplates, onDismiss: {
            defer { chosenTemplate = nil }
            guard let template = chosenTemplate, allowed, center.loadError == nil, center.isReady else { return }
            let names = Set(center.profiles.map(\.name))
            let name = names.contains(template.name) ? VMProfile.nameForDuplicate(of: template.name, taken: names) : template.name
            editing = VMEditorView.Draft(profile: template.machine(named: name), isNew: true)
        }) {
            VMTemplatesView(center: center) { chosenTemplate = $0; showingTemplates = false }
        }
        .sheet(isPresented: $showingStorage) {
            VMStorageView(center: center)
        }
        .sheet(item: $networkOf) { profile in
            VMNetworkView(center: center, profile: profile)
        }
        .confirmationDialog(startingAnew.map { String(format: L("vm.startAnew.title"), $0.name) } ?? "",
                            isPresented: Binding(get: { startingAnew != nil }, set: { if !$0 { startingAnew = nil } }),
                            titleVisibility: .visible) {
            Button(L("vm.startAnew.confirm"), role: .destructive) {
                if let choice = startingAnew { center.startAnewBecauseThePersonAsked(choice.id, confirmed: choice.confirmed) }
                startingAnew = nil
            }
        } message: {
            Text(L("vm.startAnew.message"))
        }
        .confirmationDialog(deleting.map { String(format: L("vm.delete.title"), $0.name) } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button(L("vm.delete.confirm"), role: .destructive) {
                if let profile = deleting { delete(profile) }
            }
        } message: {
            Text(L("vm.delete.message"))
        }
    }

    // MARK: The header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                headerTitle.fixedSize()
                Spacer(minLength: 0)
                headerActions.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                headerTitle
                headerActions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: ProfilesScreen.headerHeight)
        .padding(.leading, 28)
        .padding(.trailing, ProfilesScreen.headerTrailing)
        .padding(.top, ProfilesScreen.headerTop)
        .padding(.bottom, 16)
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("vm.title")).lumenPageTitle().minimumScaleFactor(0.78).foregroundStyle(Theme.textPrimary)
            Text(summary).font(.lumenBody).foregroundStyle(Theme.textSecondary).monospacedDigit()
        }
        .lineLimit(1)
    }

    private var headerActions: some View {
        HStack(spacing: 10) {
            if center.totalDiskUsage > 0 {
                Button { showingStorage = true } label: {
                    Label(VMText.bytes(center.totalDiskUsage), systemImage: "internaldrive")
                }
                .buttonStyle(.lumenGhost)
                .help(L("vm.storage.open"))
            }
            if stage == .machines {
                moreMenu
                Button { newMachine() } label: { Label(L("vm.new"), systemImage: "plus") }
                    .buttonStyle(.lumenPrimary)
                    .disabled(center.loadError != nil || !allowed || !center.isReady)
                    .help(center.isReady ? L("vm.new") : L("vm.new.needsBase"))
            }
        }
    }

    private var summary: String {
        guard stage == .machines else { return L("vm.subtitle") }
        return String(format: L("vm.summary"), center.profiles.count, center.running.count)
    }

    private var moreMenu: some View {
        MoreMenu {
            Button(L("vm.templates.title")) { showingTemplates = true }
                .disabled(center.loadError != nil || !allowed || !center.isReady)
            Button(L("vm.storage.open")) { showingStorage = true }
            Button(L("vm.base.open")) { center.openBase() }
                .disabled(center.activity != nil || !allowed || !center.isReady)
            Button(L("vm.reveal")) { SystemOpen.revealInFinder([center.library.root]) }
        }
        .help(L("profiles.menu.more"))
        .accessibilityLabel(L("profiles.menu.more"))
        #if DEBUG
        .background(SettingsFlowCheck.mark(.machineMenu))
        #endif
    }

    // MARK: What is shown

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        switch stage {
        case .unavailable(let why):
            LumenEmptyHint(symbol: "macwindow.on.rectangle", text: why)
                .frame(minHeight: 220)
        case .signedOut:
            VMHero(title: L("vm.intro.title"), text: L("vm.intro.text"), actionTitle: L("vm.signIn"),
                   actionSymbol: "person.crop.circle", footnote: L("vm.signIn.note"), facts: facts, width: width,
                   action: openAccount)
        case .notInPlan:
            // The plan has no machines: the same opening — what a machine is and gives — with the
            // plan that has them named above it, and the way to it in the button's place.
            VMHero(badge: L("vm.plan.badge"), title: L("vm.intro.title"), text: L("vm.plan.text"),
                   actionTitle: L("vm.plan.upgrade"), actionSymbol: "arrow.up.right", footnote: L("vm.plan.note"),
                   facts: facts, width: width, action: choosePlan)
        case .setup:
            if center.activity == nil, center.setup == .none {
                let requirements = center.requirements
                VMHero(title: L("vm.intro.title"), text: L("vm.intro.text"), actionTitle: L("vm.add"),
                       actionEnabled: !requirements.contains(where: VMRequirements.stops),
                       footnote: L("vm.hero.note"), facts: facts,
                       problems: requirements, error: center.setupError, width: width,
                       secondaryTitle: L("vm.import.choose"), secondaryHelp: L("vm.import.choose.help"),
                       secondaryAction: { VMImageFilePanel.choose(for: center) },
                       action: { center.continueSetup() })
            } else {
                VMSetupPanel(center: center, width: width)
            }
        case .machines:
            machines(compact: width < 500)
        }
    }

    /// What the machines take, in three figures: the room on disk while they are set up, the
    /// time, how many run at once.
    private var facts: [VMFact] {
        [VMFact(id: 0, value: VMText.bytes(center.setupNeedsBytes), label: L("vm.fact.disk")),
         VMFact(id: 1, value: L("vm.fact.time.value"), label: L("vm.fact.time")),
         VMFact(id: 2, value: String(VMRequirements.runningLimit), label: L("vm.fact.limit"))]
    }

    /// The plans' page of the site (a key's license without an email is paid for on the key's page),
    /// or the account's settings where the build knows no site.
    private func choosePlan() {
        if let url = license.configuration?.site(license.hasNoEmail ? "/key" : "/pricing") {
            SystemOpen.openWebsite(url)
        } else {
            openAccount()
        }
    }

    @ViewBuilder
    private func machines(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !allowed {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VMNote.keyed("vm.plan.machines", tone: .warning)
                    Button(L("vm.plan.choose"), action: choosePlan)
                        .buttonStyle(.lumenSecondary)
                }
            }
            baseState
            if let loadError = center.loadError {
                VMNote(String(format: L("vm.error.load"), loadError), tone: .warning)
            }
            if let error {
                VMNote(error, tone: .danger)
            }
            if center.isReady, let setupError = center.setupError {
                VMNote(setupError, storage: { showingStorage = true })
            }
            if center.isReady, center.activity == .guestSetup {
                VMNote.keyed("vm.base.isOpen", tone: .plain, symbol: "macwindow")
            }
            if center.isReady, center.activity == nil,
               VMGuestTools.mustBeInstalledAgain(center.recordedBaseInfo?.toolsVersion) {
                // The way to the base system beside what asks for it, not only under ⋯.
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VMNote.keyed("vm.tools.old", tone: .warning)
                    Button(L("vm.base.open")) { center.openBase() }
                        .buttonStyle(.lumenSecondary)
                        .disabled(!allowed)
                }
            }
            if center.runningCount >= VMRequirements.runningLimit {
                VMNote(String(format: L("vm.limit.reached"), VMRequirements.runningLimit), tone: .plain, symbol: "info.circle")
            }
            if let taken = center.memoryTakenIfTight {
                // Each machine fits on its own; two at once on a Mac with 8 GB take all of it.
                VMNote(String(format: L("vm.memory.tight"), VMText.memory(Int64(clamping: ProcessInfo.processInfo.physicalMemory)),
                              VMText.memory(taken)), tone: .warning, symbol: "memorychip", detail: L("vm.memory.tight.detail"))
            }
            if center.profiles.isEmpty {
                VStack(spacing: 14) {
                    LumenEmptyHint(symbol: "macwindow.on.rectangle", text: L("vm.empty"))
                        .frame(height: 130)
                    Button { newMachine() } label: { Label(L("vm.new"), systemImage: "plus") }
                        .buttonStyle(.lumenPrimary)
                        .disabled(center.loadError != nil || !allowed || !center.isReady)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(center.profiles) { profile in
                        row(for: profile, compact: compact)
                    }
                }
            }
            baseLine
            VMNote.keyed("vm.note.disks", tone: .plain, symbol: "lock.open")
        }
        .frame(maxWidth: 980, alignment: .leading)
    }

    private func row(for profile: VMProfile, compact: Bool = false) -> VMRow {
        VMRow(profile: profile, state: center.running[profile.id], problem: center.problems[profile.id],
              exit: center.exits[profile.id], guest: center.guests[profile.id],
              disk: center.diskUsage[profile.id], forecast: center.forecast(for: profile),
              asleep: center.asleep.contains(profile.id), wakeNote: center.wakeNotes[profile.id],
              canStart: allowed && center.runningCount < VMRequirements.runningLimit,
              startRefusal: allowed ? nil : L("vm.error.notInPlan"),
              start: { center.start(profile.id) }, stop: { center.stop(profile.id) },
              forceStop: { center.forceStop(profile.id) },
              shutDown: { center.shutDown(profile.id) },
              updateTools: { center.updateTools(profile.id) },
              restartForTools: { center.restartForTools(profile.id) },
              startAnew: {
                  if let confirmed = center.stateForConfirmation(profile.id) {
                      startingAnew = (profile.id, profile.name, confirmed)
                  }
              },
              network: { networkOf = profile },
              guestFullScreen: { center.toggleGuestFullScreen(profile.id) },
              edit: { editing = VMEditorView.Draft(profile: profile, isNew: false) },
              delete: { deleting = profile },
              openStorage: { showingStorage = true },
              canDuplicate: center.loadError == nil && allowed && center.isReady,
              duplicate: { newMachine(like: profile) },
              selected: selectedID == profile.id, select: { selectedID = profile.id }, compact: compact)
    }

    private func inspector(_ profile: VMProfile) -> some View {
        VMInspector(row: row(for: profile), library: center.library, proxyEntry: profile.proxy.flatMap { proxyList?.list.entry(for: $0) },
                    dismiss: { selectedID = nil })
            .id(profile.id)
    }

    /// Above the list, while there is no base system to make new machines from: its setup, where
    /// it stands — or, with nothing of it left, the way to add it again.
    @ViewBuilder
    private var baseState: some View {
        if !center.isReady {
            if center.activity != nil || center.setup != .none {
                VMSetupPanel(center: center, compact: true)
            } else if allowed {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VMNote.keyed("vm.base.missing", tone: .plain, symbol: "internaldrive")
                    Button(L("vm.base.add")) { center.continueSetup() }
                        .buttonStyle(.lumenSecondary)
                        .disabled(center.requirements.contains(where: VMRequirements.stops))
                }
                if let setupError = center.setupError {
                    VMNote(setupError, storage: { showingStorage = true })
                }
            }
        }
    }

    /// Which macOS the machines are made from, and what the base takes.
    @ViewBuilder
    private var baseLine: some View {
        if case .ready(let info) = center.setup {
            let size = center.diskUsage[VMCenter.baseID].map { VMText.bytes($0) } ?? "…"
            let version = info.build.isEmpty ? info.version : "\(info.version) (\(info.build))"
            Text(String(format: L("vm.base.line"), version, size))
                .font(.lumenSecondary)
                .foregroundStyle(Theme.textTertiary)
                .padding(.top, 6)
        }
    }

    // MARK: Actions

    private func newMachine() {
        error = nil
        let names = Set(center.profiles.map(\.name))
        var number = center.profiles.count + 1
        var name = String(format: L("vm.new.name"), number)
        while names.contains(name) {
            number += 1
            name = String(format: L("vm.new.name"), number)
        }
        // A new machine gets an accent colour at random, as Macs differ in theirs: the editor
        // shows it, and the person may change it.
        // As much memory as this Mac can spare a machine: with too little, macOS in it stutters.
        let memory = VMRequirements.recommendedMemoryGB(hostMemory: Int64(clamping: ProcessInfo.processInfo.physicalMemory))
        // And scroll bars as the Mac its screen is has them: a MacBook's show only while scrolling.
        editing = VMEditorView.Draft(profile: VMProfile(name: name, memoryGB: memory, accent: VMAccent.random().rawValue,
                                                        scrollBars: VMScrollBars.standard(for: .standard)?.rawValue,
                                                        keyboard: VMKeyboardLayout.automatic), isNew: true)
    }

    /// A new machine with another's settings: the editor opens with them under a name of its own,
    /// for the person to change what differs — the proxy, as a rule. It is another Mac
    /// (`VMProfile.duplicate`): nothing of the first machine's disk is in it.
    private func newMachine(like profile: VMProfile) {
        error = nil
        let name = VMProfile.nameForDuplicate(of: profile.name, taken: Set(center.profiles.map(\.name)))
        editing = VMEditorView.Draft(profile: profile.duplicate(named: name), isNew: true, likeName: profile.name)
    }

    /// The person's Delete, confirmed: the one caller of the machines' one deletion path.
    private func delete(_ profile: VMProfile) {
        do {
            try center.deleteMachineBecauseThePersonAsked(profile.id)
            if selectedID == profile.id { selectedID = nil }
            error = nil
        } catch {
            self.error = errorText(error)
        }
        deleting = nil
    }
}

// MARK: - Small parts

/// The section's words for sizes and speeds, as the interface says them.
enum VMText {
    static func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file).locale(Localization.locale))
    }

    static func bytes(_ value: UInt64) -> String {
        bytes(Int64(clamping: value))
    }

    /// Memory as macOS says it: in binary units, so that a Mac with 8 GB reads "8 GB", not "8.59 GB".
    static func memory(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .memory).locale(Localization.locale))
    }

    /// "about 12 min left", from what is still to fetch and how fast it comes.
    static func remaining(bytes: Int64, speed: Double?) -> String? {
        guard let speed, speed > 50_000, bytes > 0 else { return nil }
        let minutes = Int((Double(bytes) / speed / 60).rounded(.up))
        if minutes >= 60 {
            return String(format: L("vm.setup.remaining.hours"), minutes / 60, minutes % 60)
        }
        return String(format: L("vm.setup.remaining.minutes"), max(1, minutes))
    }

    static func problem(_ problem: VMRequirements.Problem) -> String {
        switch problem {
        case .notAppleSilicon: return L("vm.unavailable.intel")
        case .unavailableInThisBuild: return L("vm.unavailable.build")
        case .notEnoughDisk(let needed, let free):
            return String(format: L("vm.requirement.disk"), bytes(needed), bytes(free))
        case .littleMemory(let machine, let host):
            return String(format: L("vm.requirement.memory"), bytes(host), bytes(machine))
        }
    }
}

/// A note of the section or of a machine: one short line, what to do behind «Подробнее», and the
/// one action that helps, where there is one. Errors were three or four red lines at once.
struct VMNote: View {
    enum Tone { case plain, warning, danger }
    let text: String
    var tone: Tone = .plain
    var symbol: String?
    var detail: String?
    var actionTitle: String?
    var action: (() -> Void)?
    /// Open at first (the snapshots).
    var expanded = false
    @State private var showsDetail: Bool?

    init(_ text: String, tone: Tone = .plain, symbol: String? = nil, detail: String? = nil,
         actionTitle: String? = nil, action: (() -> Void)? = nil, expanded: Bool = false) {
        self.text = text
        self.tone = tone
        self.symbol = symbol
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
        self.expanded = expanded
    }

    /// A problem (`VMProblem`) with its action: the machine's proxy, or the disk.
    init(_ problem: VMProblem, tone: Tone = .danger, editProxy: (() -> Void)? = nil, storage: (() -> Void)? = nil, expanded: Bool = false) {
        var title: String?
        var action: (() -> Void)?
        switch problem.action {
        case .editProxy?: if let editProxy { title = L("vm.action.editProxy"); action = editProxy }
        case .storage?: if let storage { title = L("vm.action.storage"); action = storage }
        case nil: break
        }
        self.init(problem.text, tone: tone, detail: problem.detail, actionTitle: title, action: action, expanded: expanded)
    }

    /// A line at `key`, with what the table has at `key.detail`.
    static func keyed(_ key: String, tone: Tone = .plain, symbol: String? = nil) -> VMNote {
        let problem = VMProblem.keyed(key)
        return VMNote(problem.text, tone: tone, symbol: symbol, detail: problem.detail)
    }

    private var color: Color {
        switch tone {
        case .plain: return Theme.textSecondary
        case .warning: return Theme.warning
        case .danger: return Theme.danger
        }
    }

    private var isOpen: Bool { showsDetail ?? expanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label(text, systemImage: symbol ?? (tone == .plain ? "info.circle" : "exclamationmark.triangle.fill"))
                    .font(.lumenSecondary)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                if detail != nil {
                    Button(isOpen ? L("vm.row.less") : L("vm.row.more")) { showsDetail = !isOpen }
                        .buttonStyle(.plain)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize()
                        .accessibilityHint(detail ?? "")
                }
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.lumenGhost)
                        .fixedSize()
                }
            }
            if isOpen, let detail {
                Text(detail)
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 21)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One profile's machine: what it is (where its proxy comes out, its screen, memory, system),
/// what it is doing, and what can be done with it.
private struct VMRow: View {
    let profile: VMProfile
    let state: VMCenter.Running?
    let problem: VMProblem?
    let exit: ProxyCheckResult?
    let guest: VMGuestStatus?
    let disk: Int64?
    var forecast: VMResources.Forecast?
    /// The machine sleeps: a saved state waits for its next start (instant wake).
    var asleep = false
    /// Why it was started anew at this start instead of woken.
    var wakeNote: VMWakeRefusal?
    let canStart: Bool
    /// Why Start is off, when it is not Apple's limit (the plan has no machines).
    var startRefusal: String?
    let start: () -> Void
    let stop: () -> Void
    let forceStop: () -> Void
    var shutDown: () -> Void = {}
    var updateTools: () -> Void = {}
    var restartForTools: () -> Void = {}
    var startAnew: () -> Void = {}
    var network: () -> Void = {}
    var guestFullScreen: () -> Void = {}
    let edit: () -> Void
    let delete: () -> Void
    /// The section's Storage sheet: a problem of room says how to have it back.
    var openStorage: () -> Void = {}
    /// The notes' «Подробнее» open at first (the snapshots).
    var expanded = false
    /// A new machine can be made now (the base system is there, the plan has machines).
    var canDuplicate = true
    var duplicate: () -> Void = {}
    var selected = false
    var select: (() -> Void)?
    var compact = false

    var body: some View {
        HStack(alignment: .center, spacing: compact ? 8 : 14) {
            VMGlyph(profile: profile, running: state != nil)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(profile.name)
                        .font(.lumenRowTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if let status {
                        Text(status)
                            .font(.lumenCaption)
                            .foregroundStyle(state?.phase == .running ? Theme.running : Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 6) {
                    if let country {
                        CountryFlag(code: country, size: 12)
                    }
                    Text(details)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(allDetails)
                }
                if let forecast, forecast.tight, canStart {
                    Label(forecast.balance, systemImage: "exclamationmark.triangle")
                        .font(.lumenSecondary).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(L("vm.budget.advice"))
                }
                if !profile.notes.isEmpty {
                    Text(profile.notes)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let problem {
                    VMNote(problem, editProxy: edit, storage: openStorage, expanded: expanded)
                }
                if let guest, VMGuestTools.mustBeInstalledAgain(guest.toolsVersion) {
                    // A machine made from a base with the first tools: its boot script takes no
                    // newer one, so what later versions set is not applied in it.
                    VMNote.keyed("vm.row.tools.old", tone: .warning)
                } else if profile.lumenWallpaper, let guest, guest.wallpaperFailed {
                    // What the guest's macOS said is English, and kept in its status file: not shown.
                    VMNote(L("vm.row.wallpaper.failed"), tone: .warning)
                }
                if let wakeNote, state?.phase == .running {
                    // A machine with instant wake that started its macOS anew: why.
                    VMNote.keyed("vm.row.notWoken.\(wakeNote.rawValue)", tone: wakeNote == .unsupported ? .warning : .plain)
                }
                if let guest, state?.phase == .running {
                    let settings = VMGuestSettings(profile: profile)
                    if state?.hasCurrentReport == true && guest.toolsRestartPending {
                        VMNote(L("vm.tools.restartPending"), tone: .warning)
                    } else if state?.hasCurrentReport == true, guest.toolsUpdatePending(for: settings) {
                        let manual = (guest.toolsVersion ?? 0) >= VMGuestTools.readOnlyToolsFrom
                        VMNote(L("vm.row.tools.updatePending"), tone: .warning,
                               detail: L(manual ? "vm.row.tools.updateManual" : "vm.row.tools.updatePending.detail"),
                               expanded: expanded)
                    }
                    // What the machine's macOS has, read back by its script, where it is not what
                    // was asked for: said, not assumed.
                    let differences = guest.differences(from: settings)
                    if !differences.isEmpty {
                        VMNote(String(format: L("vm.row.differs"), differences.map { difference in
                            String(format: L("vm.row.differs.\(difference.what.rawValue)"), difference.has, difference.asked)
                        }.joined(separator: "; ")), tone: .warning, detail: L("vm.row.differs.detail"))
                    }
                    if let note = nextStartNote {
                        VMNote(note, detail: closeShutsDown ? L("vm.row.next.wake.detail") : nil)
                    }
                }
                if let trouble = state?.trouble, state?.phase == .running {
                    // A machine without a proxy that reaches nothing: why, in the person's words.
                    // The helper's own words for it (a range, an error's name) are in the log, not here.
                    VMNote.keyed("vm.row.trouble.\(trouble.rawValue)", tone: .danger, symbol: "wifi.exclamationmark")
                } else if state?.viaSystemProxy == true, state?.phase == .running {
                    Text(L("vm.row.viaSystemProxy"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                if let udp = udpNote {
                    // Whether HTTP/3 and WebRTC (UDP) leave the machine in this run, and why not.
                    Label(udp.text, systemImage: udp.carried ? "checkmark.circle" : "nosign")
                        .font(.lumenSecondary)
                        .foregroundStyle(udp.carried ? Theme.textTertiary : Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            if !compact, let state, state.phase == .running {
                Text(verbatim: "↑ \(VMText.bytes(state.bytesUp))  ↓ \(VMText.bytes(state.bytesDown))")
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textTertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(L("vm.row.traffic.help"))
            }
            if compact {
                action.labelStyle(.iconOnly)
            } else {
                action
            }
            menu
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 0)
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                    .strokeBorder(Theme.edgeStrong, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { select?() }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text(L("vm.inspector.open"))) { select?() }
        .contextMenu { menuItems }
    }

    /// What the row says of the machine's UDP while it runs: with a proxy, whether the proxy carries
    /// it (the check before this start); without one, only that it is off while this Mac's own
    /// settings name a proxy — otherwise it goes as the machine's TCP does, which needs no word.
    private var udpNote: (text: String, carried: Bool)? {
        guard let state, state.phase == .running, let udp = state.udp else { return nil }
        if udp == .direct {
            return state.viaSystemProxy ? (L("vm.row.udp.directViaSystemProxy"), false) : nil
        }
        return (L("vm.row.udp.\(udp.rawValue)"), udp.carriesUDP)
    }

    /// The keyboard's layouts, or browser mode's menu bar, were written in the machine's macOS at
    /// its last start, and macOS takes them only at its next (`VMGuestStatus.waitsForTheNextStart`).
    private var keyboardWaits: Bool { profile.keyboard != nil && guest?.keyboardFromNextStart == true }
    private var menuBarWaits: Bool { guest?.menuBarFromNextStart == true }

    /// With instant wake a machine put to sleep is woken, never started: it is shut down this once,
    /// and its button says so. (A machine macOS cannot save is shut down when closed anyway.)
    private var closeShutsDown: Bool { profile.instantWake && wakeNote != .unsupported && (keyboardWaits || menuBarWaits) }

    /// What waits for the machine's next start, said while it runs.
    private var nextStartNote: String? {
        if closeShutsDown { return L(keyboardWaits ? "vm.row.keyboard.next.wake" : "vm.row.menuBar.next.wake") }
        return keyboardWaits ? L("vm.row.keyboard.next") : nil
    }

    private var country: String? {
        guard profile.proxy != nil || profile.localeFollowsConnection else { return nil }
        return (exit?.countryCode ?? profile.countryCode)?.uppercased()
    }

    fileprivate var status: String? {
        switch state?.phase {
        case .checkingProxy?: return L(profile.proxy == nil ? "vm.row.checkingConnection" : "vm.row.checkingProxy")
        case .starting?: return L("vm.row.starting")
        case .running?: return L(state?.woke == true ? "vm.row.running.woke" : "vm.row.running")
        case .stopping?: return L(profile.instantWake && state?.shuttingDown != true ? "vm.row.sleeping" : "vm.row.stopping")
        case nil: return asleep ? L("vm.row.asleep") : nil
        }
    }

    /// "Germany · 203.0.113.7 · MacBook Air 13″ · macOS 26.1": where it goes out and which Mac it
    /// is. Its memory, Safari and what it takes on disk are in the line's tooltip (`allDetails`):
    /// six facts in a row were more than a row is read for.
    private var details: String {
        var parts: [String] = []
        if let proxy = profile.proxy {
            if let country { parts.append(CountryNames.name(for: country)) }
            parts.append(exit?.exitIP ?? "\(proxy.host):\(proxy.port)")
        } else {
            parts.append(L("vm.row.direct"))
            if let country { parts.append(CountryNames.name(for: country)) }
        }
        parts.append(profile.display.name)
        if let system = guest?.systemVersion, !system.isEmpty { parts.append(String(format: L("vm.row.system"), system)) }
        return parts.joined(separator: " · ")
    }

    /// Every fact of the machine: "Germany · 203.0.113.7 · MacBook Air 13″ · 4 GB · macOS 26.1, Safari 26.1 · 6.2 GB on disk".
    private var allDetails: String {
        var parts: [String] = []
        if let proxy = profile.proxy {
            if let country { parts.append(CountryNames.name(for: country)) }
            parts.append(exit?.exitIP ?? "\(proxy.host):\(proxy.port)")
        } else {
            parts.append(L("vm.row.direct"))
            // Where this Mac's connection came out, for a machine that follows it.
            if let country { parts.append(CountryNames.name(for: country)) }
        }
        parts.append(profile.display.name)
        parts.append(String(format: L("vm.row.memory"), state?.allocation?.memoryGB ?? profile.memoryGB))
        if let guest, let system = guest.systemVersion, !system.isEmpty {
            if let safari = guest.safariVersion, !safari.isEmpty {
                parts.append(String(format: L("vm.row.system.safari"), system, safari))
            } else {
                parts.append(String(format: L("vm.row.system"), system))
            }
        }
        if let disk, disk > 0 { parts.append(String(format: L("vm.row.disk"), VMText.bytes(disk))) }
        return parts.joined(separator: " · ")
    }

    private var startHint: String {
        let hint = L(asleep ? "vm.row.wake.help" : "vm.row.start.help")
        guard let forecast else { return hint }
        return [hint, forecast.summary, forecast.balance].joined(separator: "\n")
    }

    @ViewBuilder
    fileprivate var action: some View {
        switch state?.phase {
        case nil:
            // The sleeping machine already has a saved-state label beside its name.
            // (the owner, 15 November: no lightning on Open).
            Button(action: start) { Label(L(asleep ? "vm.row.wake" : "vm.row.start"), systemImage: "play.fill") }
                .buttonStyle(.lumenSecondary)
                .disabled(!canStart)
                .help(canStart ? startHint
                    : startRefusal ?? String(format: L("vm.limit.reached"), VMRequirements.runningLimit))
                #if DEBUG
                .background(SettingsFlowCheck.mark(.machineStart(profile.id)))
                #endif
        case .checkingProxy?, .starting?:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                // A sleeping machine being woken is closed as it is: put back to sleep once awake.
                Button(L(profile.instantWake && asleep ? "vm.row.sleep" : "vm.row.stop"), action: stop)
                    .buttonStyle(.lumenGhost)
            }
        case .running?:
            if closeShutsDown {
                Button(L("vm.row.stop"), action: shutDown)
                    .buttonStyle(.lumenGhost)
                    .help(L("vm.row.stop.help"))
            } else {
                Button(L(profile.instantWake ? "vm.row.sleep" : "vm.row.stop"), action: stop)
                    .buttonStyle(.lumenGhost)
                    .help(L(profile.instantWake ? "vm.row.sleep.help" : "vm.row.stop.help"))
            }
        case .stopping?:
            ProgressView().controlSize(.small)
        }
    }

    private var menu: some View {
        MoreMenu { menuItems }
            .help(L("profiles.menu.more"))
            .accessibilityLabel(L("profiles.menu.more"))
    }

    /// The row's actions: under its ⋯, and on a right click anywhere on the row.
    @ViewBuilder
    private var menuItems: some View {
        Group {
            if state?.phase == .running {
                Button(L("vm.row.network"), action: network)
                Button(L("vm.row.guestFullScreen"), action: guestFullScreen)
                Divider()
            }
            Button(L("vm.row.edit"), action: edit)
            Button(L("vm.row.duplicate"), action: duplicate)
                .disabled(!canDuplicate)
            if state?.phase == .running, profile.instantWake {
                Button(L("vm.row.shutDown"), action: shutDown)
            }
            if state == nil, asleep {
                Button(L("vm.row.startAnew"), action: startAnew)
                    .disabled(!canStart)
            }
            if state != nil {
                Button(L("vm.row.forceStop"), action: forceStop)
            }
            Divider()
            Button(L("vm.row.delete"), role: .destructive, action: delete)
                .disabled(state != nil)
        }
    }
}

private struct VMInspector: View {
    let row: VMRow
    let library: VMLibrary
    let proxyEntry: ProxyListEntry?
    let dismiss: () -> Void
    private var profile: VMProfile { row.profile }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        VMGlyph(profile: profile, running: row.state?.phase == .running, size: 54)
                        Spacer()
                        Button(action: row.edit) { Image(systemName: "pencil") }
                            .accessibilityLabel(L("vm.row.edit")).help(L("vm.row.edit"))
                        Button(action: dismiss) { Image(systemName: "xmark") }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityLabel(L("common.close")).help(L("common.close"))
                    }.buttonStyle(.lumenGhost)
                    Text(verbatim: profile.name).lumenHeadingTitle().textSelection(.enabled)
                    Text(row.status ?? L("vm.inspector.off"))
                        .font(.lumenSecondary).foregroundStyle(row.state?.phase == .running ? Theme.running : Theme.textSecondary)
                    Text(profile.lastLaunchedAt.map { String(format: L("vm.inspector.lastLaunch"), date($0)) }
                         ?? L("vm.inspector.neverLaunched"))
                        .font(.lumenSecondary).foregroundStyle(Theme.textSecondary)
                    row.action
                }.padding(20)
                if !profile.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    InspectorNoteSection(notes: profile.notes)
                }
                VMToolsStatusView(guest: row.guest, state: row.state,
                                  allowed: row.startRefusal == nil, canStart: row.canStart,
                                  update: row.updateTools, restart: row.restartForTools)
                if let state = row.state, state.phase == .running, state.hasCurrentReport,
                   row.guest?.toolsRestartPending != true || (row.guest?.toolsVersion ?? 0) >= VMGuestTools.usageFrom {
                    VMGuestUsageView(files: library.machine(for: profile.id), toolsVersion: row.guest?.toolsVersion,
                                     starting: row.guest?.stage != nil && row.guest?.stage != .ready)
                        .id(state.launchID)
                }
                if let forecast = row.forecast {
                    VMResourceView(forecast: forecast, library: library, id: profile.id, openStorage: row.openStorage)
                }
                inspectorSection(L("inspector.network")) {
                    if let proxy = profile.proxy {
                        if let label = proxyEntry?.label, !label.isEmpty { inspectorFact(L("inspector.proxy"), label) }
                        inspectorFact(L(proxyEntry?.label.isEmpty == false ? "vm.inspector.address" : "inspector.proxy"),
                                      proxy.redactedAddress, mono: true)
                        if proxy.kind != .xray { inspectorFact(L("proxies.column.type"), ProxyReport.kindName(of: proxy)) }
                        if let check = proxyEntry?.lastCheck, check.isAlive, let ip = check.exitIP {
                            inspectorFact(L("vm.inspector.checkedIP"), ip, mono: true)
                        }
                    } else {
                        inspectorFact(L("inspector.exit"), L("vm.row.direct"))
                    }
                    if row.state?.phase == .running {
                        Button(L("vm.row.network"), action: row.network).buttonStyle(.lumenSecondary)
                    }
                }
                inspectorSection(L("vm.editor.section.system")) {
                    inspectorFact(L("inspector.device"), profile.display.name)
                    if let allocation = row.state?.allocation {
                        inspectorFact(L("vm.editor.memory"), String(format: L("vm.row.memory"), allocation.memoryGB))
                        inspectorFact(L("vm.editor.cores"), String(format: L("vm.editor.cores.count"), allocation.cores))
                    } else if row.forecast == nil {
                        inspectorFact(L("vm.editor.memory"), String(format: L("vm.row.memory"), profile.memoryGB))
                    }
                    if let system = row.guest?.systemVersion { inspectorFact("macOS", system) } // l10n: not text
                    if let disk = row.disk, disk > 0 { inspectorFact(L("vm.inspector.disk"), VMText.bytes(disk)) }
                    inspectorFact(L("vm.inspector.created"), date(profile.createdAt))
                }
            }
        }
        .frame(width: ProfilesScreen.inspectorWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, ProfilesScreen.inspectorTop)
        .background(Theme.sidebar.opacity(0.8))
        .overlay(alignment: .leading) { Rectangle().fill(Theme.divider).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("vm.inspector.open"))
    }

    private func date(_ value: Date) -> String {
        value.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Localization.locale))
    }
}

/// The machines' rows as they say what happened, with sample machines — for
/// `--render-ui-snapshots`, which has no vault and runs no machine: running, asleep, a proxy that
/// did not pass the start's check, a disk that is nearly full, a start macOS refused, a machine
/// shut down instead of kept.
struct VMListPreview: View {
    struct Sample: Identifiable {
        var profile: VMProfile
        var state: VMCenter.Running?
        var problem: VMProblem?
        var exit: ProxyCheckResult?
        var guest: VMGuestStatus?
        var disk: Int64?
        var asleep = false
        /// Its notes' «Подробнее» open.
        var expanded = false
        var id: UUID { profile.id }
    }

    let samples: [Sample]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(samples) { sample in
                VMRow(profile: sample.profile, state: sample.state, problem: sample.problem, exit: sample.exit,
                      guest: sample.guest, disk: sample.disk, asleep: sample.asleep, canStart: true,
                      start: {}, stop: {}, forceStop: {}, edit: {}, delete: {}, expanded: sample.expanded)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface)
    }
}

// MARK: - The editor

/// A small hardware portrait. Only the horizon inside the display takes the profile’s colour.
struct VMGlyph: View {
    let profile: VMProfile
    var running = false
    var size: CGFloat = 34

    /// The machine's colour: the one chosen for it, or one by its id.
    static func colorIndex(of profile: VMProfile) -> Int {
        let count = ProfileAvatar.palette.count
        if let chosen = profile.colorIndex, (0..<count).contains(chosen) { return chosen }
        return ProfileAvatarStyle.color(for: profile.id) % count
    }

    var body: some View {
        let tint = Color(hex: ProfileAvatar.palette[Self.colorIndex(of: profile)].text)
        let notebook = profile.display.id.hasPrefix("macbook")
        Canvas { context, bounds in
            context.scaleBy(x: bounds.width / 36, y: bounds.height / 36)
            let shell = CGRect(x: notebook ? 3.5 : 2, y: notebook ? 6.5 : 4.5,
                               width: notebook ? 29 : 32, height: notebook ? 20 : 22)
            let metal = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [Color(white: 0.78), Color(white: 0.46), Color(white: 0.65)]),
                startPoint: CGPoint(x: 4, y: 4), endPoint: CGPoint(x: 28, y: 31))
            context.fill(Path(roundedRect: shell, cornerRadius: 2.6), with: metal)
            let screen = CGRect(x: shell.minX + 1, y: shell.minY + 1, width: shell.width - 2,
                                height: shell.height - (notebook ? 2.2 : 4))
            let panel = Path(roundedRect: screen, cornerRadius: 1.7)
            var display = context
            display.clip(to: panel)
            display.fill(panel, with: .color(Color(white: 0.075)))
            let light = CGPoint(x: screen.midX + 3, y: screen.maxY)
            display.fill(panel, with: .radialGradient(
                Gradient(colors: [tint.opacity(0.79), tint.opacity(0.32), tint.opacity(0)]),
                center: light, startRadius: 0, endRadius: screen.width * 0.76))
            let planet = Path(ellipseIn: CGRect(x: screen.midX - 31, y: screen.maxY - 5,
                                                 width: 62, height: 30))
            display.fill(planet, with: .color(Color(white: 0.075)))
            display.stroke(planet, with: .color(tint.opacity(0.8)), lineWidth: 0.65)

            if notebook {
                var base = Path()
                base.move(to: CGPoint(x: 0.7, y: 27))
                base.addLine(to: CGPoint(x: 35.3, y: 27))
                base.addQuadCurve(to: CGPoint(x: 32, y: 29.3), control: CGPoint(x: 35, y: 29.3))
                base.addLine(to: CGPoint(x: 4, y: 29.3))
                base.addQuadCurve(to: CGPoint(x: 0.7, y: 27), control: CGPoint(x: 1, y: 29.3))
                base.closeSubpath()
                context.fill(base, with: metal)
                context.fill(Path(roundedRect: CGRect(x: 14, y: 26.8, width: 8, height: 0.9),
                                  cornerRadius: 0.4), with: .color(Color(white: 0.26)))
            } else {
                context.fill(Path(CGRect(x: 15.8, y: 26, width: 4.4, height: 4.5)), with: metal)
                context.fill(Path(roundedRect: CGRect(x: 11, y: 30, width: 14, height: 1.4),
                                  cornerRadius: 0.7), with: metal)
            }
        }
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if running {
                    Circle().fill(Theme.greenDot)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(Theme.surface, lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
            }
            .accessibilityHidden(true)
    }
}

/// A virtual machine's profile, new or changed, by what the settings are about: the machine
/// itself, where it goes out, where it says it is, the Mac it is, how its system looks, and what
/// happens at its start. What is changed here takes effect at the machine's next start.
struct VMEditorView: View {
    struct Draft: Identifiable {
        var profile: VMProfile
        var isNew: Bool
        /// The machine whose settings a new one starts from ("New Machine with These Settings…").
        var likeName: String?
        var id: UUID { profile.id }
    }

    @ObservedObject var center: VMCenter
    let proxies: [ProxyListEntry]
    let draft: Draft
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var notes: String
    @State private var colorIndex: Int
    /// "": this Mac's connection. "current": the proxy the profile has, which the list no longer
    /// holds. Else a list entry's id.
    @State private var proxyChoice: String
    @State private var followsProxy: Bool
    @State private var timeZone: String
    @State private var language: String
    @State private var displayID: String
    @State private var memoryGB: Int
    /// 0: as a Mac has them.
    @State private var cores: Int
    @State private var soundEnabled: Bool
    @State private var sleepsScreenWhenHidden: Bool
    /// "": as the base system has it.
    @State private var appearance: String
    @State private var accent: String
    @State private var computerName: String
    @State private var opensSafari: Bool
    @State private var lumenWallpaper: Bool
    @State private var startURL: String
    @State private var morePages: String
    @State private var sharesClipboard: Bool
    @State private var transfersFiles: Bool
    @State private var startsFullScreen: Bool
    @State private var instantWake: Bool
    @State private var browserMode: Bool
    @State private var macAddress: String
    @State private var blockedHosts: String
    @State private var regionCode: String
    @State private var hourCycle: String
    @State private var firstWeekday: Int
    @State private var scrollBars: String
    @State private var keyboard: String
    @State private var dockPosition: String
    /// "", "show" or "hide": as the base has it, always shown, hiding itself.
    @State private var dockHiding: String
    @State private var dockSize: String
    /// A machine without a proxy: whose time zone and language it has — "mac" (this Mac's),
    /// "connection" (where this Mac's connection comes out) or "manual".
    @State private var directLocale: String
    @State private var error: String?
    /// Saves refused so far: each one brings the reason into view.
    @State private var failures = 0

    init(center: VMCenter, proxies: [ProxyListEntry], draft: Draft) {
        self.center = center
        // A machine's network speaks to a proxy in the clear (SOCKS5, HTTP): one reached over TLS
        // is not offered, and a proxy whose type no check has found is given to no profile.
        let usable = proxies.filter { $0.kindKnown && !$0.proxy.tlsToProxy }
        self.proxies = usable
        self.draft = draft
        let profile = draft.profile
        _name = State(initialValue: profile.name)
        _notes = State(initialValue: profile.notes)
        _colorIndex = State(initialValue: VMGlyph.colorIndex(of: profile))
        var choice = ""
        if let proxy = profile.proxy {
            let identity = ProxyList.identity(of: proxy)
            choice = usable.first { ProxyList.identity(of: $0.proxy) == identity }?.id.uuidString ?? "current"
        }
        _proxyChoice = State(initialValue: choice)
        _followsProxy = State(initialValue: profile.localeFollowsProxy)
        _timeZone = State(initialValue: VMGuestSettings.automaticTimeZone(profile.timeZoneIdentifier) ?? VMGuestSettings.automaticTimeZone(TimeZone.current.identifier) ?? "")
        _language = State(initialValue: profile.language ?? "")
        _displayID = State(initialValue: profile.displayID)
        _memoryGB = State(initialValue: profile.memoryGB)
        _cores = State(initialValue: profile.cores ?? 0)
        _soundEnabled = State(initialValue: profile.soundEnabled)
        _sleepsScreenWhenHidden = State(initialValue: profile.sleepsScreenWhenHidden)
        _appearance = State(initialValue: profile.appearance ?? "")
        _accent = State(initialValue: profile.accent ?? "")
        _computerName = State(initialValue: profile.computerName ?? "")
        _opensSafari = State(initialValue: profile.opensSafari)
        _lumenWallpaper = State(initialValue: profile.lumenWallpaper)
        _startURL = State(initialValue: profile.startURL ?? "")
        _morePages = State(initialValue: profile.moreStartURLs.joined(separator: "\n"))
        _sharesClipboard = State(initialValue: profile.sharesClipboard)
        _transfersFiles = State(initialValue: profile.transfersFiles)
        _startsFullScreen = State(initialValue: profile.startsFullScreen)
        _instantWake = State(initialValue: profile.instantWake)
        _browserMode = State(initialValue: profile.browserMode)
        _macAddress = State(initialValue: profile.macAddress)
        _blockedHosts = State(initialValue: profile.blockedHosts.joined(separator: "\n"))
        _regionCode = State(initialValue: profile.regionCode ?? "")
        _hourCycle = State(initialValue: profile.hourCycle ?? "")
        _firstWeekday = State(initialValue: profile.firstWeekday ?? 0)
        _scrollBars = State(initialValue: profile.scrollBars ?? "")
        _keyboard = State(initialValue: profile.keyboard ?? "")
        _dockPosition = State(initialValue: profile.dockPosition ?? "")
        _dockHiding = State(initialValue: profile.dockAutohide.map { $0 ? "hide" : "show" } ?? "")
        _dockSize = State(initialValue: profile.dockSize ?? "")
        _directLocale = State(initialValue: !profile.localeFollowsProxy ? "manual" : (profile.localeFollowsConnection ? "connection" : "mac"))
    }

    /// The time zone, language and region are the person's own choice below.
    private static let errorID = "vm.editor.error"

    private var setsLocaleByHand: Bool { proxyChoice.isEmpty ? directLocale == "manual" : !followsProxy }

    /// The regions a system knows, by their names in the interface's language.
    private static let regions: [(code: String, name: String)] = Locale.Region.isoRegions
        .map(\.identifier).filter { $0.count == 2 }
        .map { (code: $0, name: CountryNames.name(for: $0)) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    /// Several lines of text: one thing a line.
    private func lines(_ text: Binding<String>, placeholder: String, height: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: height)
            .editorInput()
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(verbatim: placeholder)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private var chosenEntry: ProxyListEntry? { proxies.first { $0.id.uuidString == proxyChoice } }

    /// The base system's tools are older than the settings of the system's look need: said under
    /// them, with what to do.
    private var toolsAreOld: Bool {
        VMGuestTools.mustBeInstalledAgain(center.recordedBaseInfo?.toolsVersion)
    }

    private enum Section: String, CaseIterable {
        case machine, network, region, device, system, start

        var title: String {
            switch self {
            case .machine: return L("vm.editor.section.machine")
            case .network: return L("vm.editor.section.network")
            case .region: return L("vm.editor.section.region")
            case .device: return L("vm.editor.section.device")
            case .system: return L("vm.editor.section.system")
            case .start: return L("vm.editor.section.start")
            }
        }

        var symbol: String {
            switch self {
            case .machine: return "desktopcomputer"
            case .network: return "network"
            case .region: return "globe"
            case .device: return "cpu"
            case .system: return "gearshape"
            case .start: return "power"
            }
        }
    }

    @State private var visibleSection = Section.machine

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { scroll in
                HStack(spacing: 0) {
                    EditorSidebar(name: name.isEmpty ? L("vm.editor.name") : name, detail: preview.display.name,
                                  items: Section.allCases, selected: visibleSection,
                                  title: { $0.title }, symbol: { $0.symbol }, select: { part in
                                      withAnimation(Theme.appearAnimation) { scroll.scrollTo(part.rawValue, anchor: .top) }
                                  }, icon: { VMGlyph(profile: preview, size: 42) }, actions: { EmptyView() })
                        .frame(width: 192)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(Section.allCases, id: \.self) { part in
                                section(part).editorAnchor(part.rawValue)
                            }
                            if center.isRunning(draft.profile.id) {
                                note(L("vm.editor.nextStart"), warns: true)
                            }
                            if let error {
                                Label(error, systemImage: "exclamationmark.triangle.fill")
                                    .font(.lumenSecondary)
                                    .foregroundStyle(Theme.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .id(Self.errorID)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.bottom, 20)
                    }
                    .trackEditorSection { id in
                        if let part = Section(rawValue: id), part != visibleSection { visibleSection = part }
                    }
                    .onChange(of: failures) { _, _ in
                        withAnimation(Theme.appearAnimation) { scroll.scrollTo(Self.errorID, anchor: .bottom) }
                        if let error { AccessibilityNotification.Announcement(error).post() }
                    }
                }
            }
            .frame(minHeight: 360, maxHeight: 626)
            SheetFooter {
                Button(L("common.cancel")) { dismiss() }
                    .buttonStyle(LumenButtonStyle(kind: .ghost, height: Theme.buttonHeight))
                    .editorShortcut(.cancelAction)
                Button(draft.isNew ? L("vm.editor.create") : L("common.save"), action: save)
                    .buttonStyle(.lumenPrimary)
                    .editorShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.machineSave))
                    #endif
            }
        }
        .sheetFrame(width: 760, height: 686)
        .editorSurface()
    }

    private func section(_ part: Section) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            if part != .machine { EditorSectionTitle(title: part.title) }
            switch part {
            case .machine:
                VStack(alignment: .leading, spacing: 5) {
                    Text(draft.isNew ? L("vm.editor.title.new") : String(format: L("vm.editor.title"), draft.profile.name))
                        .lumenHeadingTitle()
                        .foregroundStyle(Theme.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(L("vm.editor.subtitle"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let likeName = draft.likeName { note(String(format: L("vm.editor.duplicate.note"), likeName)) }
                machineFields
            case .network: networkFields
            case .region: localeFields
            case .device: deviceFields
            case .system: systemFields
            case .start: startFields
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: VMProfile {
        var profile = draft.profile
        profile.colorIndex = colorIndex
        profile.displayID = displayID
        return profile
    }

    // MARK: The machine

    @ViewBuilder
    private var machineFields: some View {
        EditorField(L("vm.editor.name")) {
            TextField(L("vm.editor.name"), text: $name, prompt: Text(verbatim: ""))
                .lumenField(L("vm.editor.name.placeholder"), isEmpty: name.isEmpty)
        }
        EditorField(L("vm.editor.color")) {
            HStack(spacing: 8) {
                ForEach(Array(ProfileAvatar.palette.enumerated()), id: \.offset) { index, colors in
                    Button {
                        colorIndex = index
                    } label: {
                        EditorSwatch(tint: Color(hex: colors.text), selected: colorIndex == index)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(format: L("editor.avatar.color"), index + 1))
                    .accessibilityAddTraits(colorIndex == index ? .isSelected : [])
                }
            }
        }
        EditorField(L("vm.editor.notes")) {
            LumenNoteEditor(text: $notes, label: L("vm.editor.notes"), placeholder: L("vm.editor.notes.placeholder"))
        }
    }

    // MARK: Where it goes out

    @ViewBuilder
    private var networkFields: some View {
        proxyField
        EditorField(L("vm.editor.blocked")) {
            lines($blockedHosts, placeholder: "ads.example.com", height: 64) // l10n: not text
            note(L("vm.editor.blocked.note"))
        }
        EditorField(L("vm.editor.mac")) {
            HStack(spacing: 8) {
                TextField(L("vm.editor.mac"), text: $macAddress, prompt: Text(verbatim: ""))
                    .lumenField("02:1a:2b:3c:4d:5e", isEmpty: macAddress.isEmpty)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: 190)
                Button(L("vm.editor.mac.new")) { macAddress = VMProfile.randomMACAddress() }
                    .buttonStyle(.lumenSecondary)
            }
            note(L("vm.editor.mac.note"))
        }
    }

    private var proxyOptions: [(value: String, title: String)] {
        var options = [("", L("vm.editor.proxy.none"))]
        if proxyChoice == "current", let proxy = draft.profile.proxy {
            options.append(("current", "\(proxy.host):\(proxy.port)"))
        }
        return options + proxies.map { ($0.id.uuidString, Self.title(of: $0)) }
    }

    private var proxyCountries: [String: String] {
        var countries: [String: String] = [:]
        for entry in proxies where entry.lastCheck?.isAlive == true {
            countries[entry.id.uuidString] = entry.lastCheck?.countryCode
        }
        if proxyChoice == "current" { countries["current"] = draft.profile.countryCode }
        return countries
    }

    private var proxyField: some View {
        EditorField(L("vm.editor.proxy")) {
            EditorChoice(label: L("vm.editor.proxy"), selection: $proxyChoice,
                         symbol: { $0.isEmpty ? "arrow.right" : "network" },
                         options: proxyOptions, countries: proxyCountries)
                #if DEBUG
                .background(SettingsFlowCheck.mark(.machineProxy))
                #endif
            note(proxyChoice.isEmpty ? L("vm.editor.proxy.direct.note") : L("vm.editor.proxy.note"), warns: proxyChoice.isEmpty)
            note(udpNote)
            if proxies.isEmpty {
                note(L("vm.editor.proxy.empty"))
            }
        }
    }

    /// What the machine's UDP (HTTP/3, WebRTC) does with the proxy chosen, as far as its last check
    /// said; it is checked again at every start.
    private var udpNote: String {
        let route: VMUDPRoute
        switch proxyChoice {
        case "":
            route = .direct
        case "current":
            route = VMUDPRoute.expected(for: draft.profile.proxy, check: center.exits[draft.profile.id])
        default:
            guard let entry = chosenEntry else { return L("vm.editor.udp.unknown") }
            route = VMUDPRoute.forProxy(entry.proxy, check: entry.lastCheck)
        }
        return L("vm.editor.udp.\(route.rawValue)")
    }

    // MARK: Where it says it is

    @ViewBuilder
    private var localeFields: some View {
        if proxyChoice.isEmpty {
            // Without a proxy there is no exit to follow by itself: the person says whose time
            // zone and language the machine has — this Mac's, those of the place this Mac's
            // connection comes out at (which is asked of a service, so it is theirs to choose),
            // or their own.
            EditorField(L("vm.editor.locale")) {
                LumenSegmented(selection: $directLocale, options: [
                    (value: "mac", title: L("vm.editor.locale.mac")),
                    (value: "connection", title: L("vm.editor.locale.connection")),
                    (value: "manual", title: L("vm.editor.locale.manual")),
                ])
                note(L("vm.editor.locale.\(directLocale).note"))
            }
        } else {
            EditorToggle(L("vm.editor.follow"), detail: L("vm.editor.follow.detail"), isOn: $followsProxy)
        }
        if setsLocaleByHand {
            EditorField(L("editor.tz")) {
                EditorChoice(label: L("editor.tz"), selection: $timeZone,
                             symbol: { _ in "clock" },
                             options: [("", L("vm.editor.asBase"))] + Set(ProfileEditorForm.timeZones + (timeZone.isEmpty ? [] : [timeZone])).sorted().map { ($0, $0) })
            }
            EditorField(L("editor.language")) {
                EditorChoice(label: L("editor.language"), selection: $language,
                             symbol: { $0.isEmpty ? "desktopcomputer" : "globe" },
                             options: [("", L("vm.editor.language.base"))]
                                 + ProfileEditorForm.languageChoices(including: language).map { ($0, ProfileEditorForm.languageName($0)) })
            }
            EditorField(L("vm.editor.region")) {
                EditorChoice(label: L("vm.editor.region"), selection: $regionCode,
                             symbol: { $0.isEmpty ? "globe" : "mappin.and.ellipse" },
                             options: [("", L("vm.editor.region.language"))]
                                 + Self.regions.map { ($0.code, $0.name) })
                .disabled(language.isEmpty)
                note(L("vm.editor.region.note"))
            }
        }
        EditorField(L("vm.editor.hours")) {
            LumenSegmented(selection: $hourCycle, options: [
                (value: "", title: L("vm.editor.asBase")),
                (value: VMHourCycle.twelve.rawValue, title: L("vm.editor.hours.12")),
                (value: VMHourCycle.twentyFour.rawValue, title: L("vm.editor.hours.24")),
            ])
        }
        EditorField(L("vm.editor.weekday")) {
            LumenSegmented(selection: $firstWeekday, options: [
                (value: 0, title: L("vm.editor.asBase")),
                (value: 2, title: L("vm.editor.weekday.2")),
                (value: 1, title: L("vm.editor.weekday.1")),
                (value: 7, title: L("vm.editor.weekday.7")),
            ])
            note(L("vm.editor.weekday.note"))
        }
        EditorField(L("vm.editor.keyboard")) {
            EditorChoice(label: L("vm.editor.keyboard"), selection: $keyboard,
                         symbol: { $0.isEmpty ? "desktopcomputer" : "keyboard" },
                         options: [("", L("vm.editor.asBase")), (VMKeyboardLayout.automatic, L("vm.editor.keyboard.auto"))]
                             + VMKeyboardLayout.allCases.map { ($0.rawValue, L("vm.editor.keyboard.\($0.rawValue)")) },
                             dividerBefore: VMKeyboardLayout.allCases.first?.rawValue)
            note(L("vm.editor.keyboard.note"))
        }
    }

    // MARK: The Mac it is

    @ViewBuilder
    private var deviceFields: some View {
        EditorField(L("vm.editor.display")) {
            EditorChoice(label: L("vm.editor.display"), selection: $displayID,
                         symbol: { $0.hasPrefix("macbook") ? "laptopcomputer" : "display" },
                         options: VMDisplay.presets.map {
                             ($0.id, "\($0.name) — \($0.pointsWide) × \($0.pointsHigh)")
                         }, detailSeparator: " — ", groupBySymbol: true)
            note(L("vm.editor.display.note"))
        }
        EditorField(L("vm.editor.memory")) {
            LumenSegmented(selection: $memoryGB,
                           options: VMRequirements.memoryChoices
                               .filter { memoryChoices.contains($0) || $0 == memoryGB }
                               .map { (value: $0, title: String(format: L("vm.row.memory"), $0)) })
            let forecast = nextLaunch
            note(forecast.balance, warns: forecast.tight)
            if forecast.tight {
                note(L("vm.budget.advice"), warns: true)
            } else if memoryIsLow {
                note(String(format: L("vm.editor.memory.low"), memoryGB, recommendedMemoryGB), warns: true)
            }
        }
        EditorField(L("vm.editor.cores")) {
            LumenSegmented(selection: $cores, options: [(value: 0, title: L("vm.editor.cores.mac"))]
                + VMRequirements.coreChoices.filter { $0 < VMRequirements.coresWanted }
                    .map { (value: $0, title: String(format: L("vm.editor.cores.count"), $0)) })
            note(cores == 0 ? L("vm.editor.cores.note") : L("vm.editor.cores.fewer"), warns: cores != 0)
        }
        EditorToggle(L("vm.editor.sound"), detail: L(instantWake ? "vm.editor.sound.asleep" : "vm.editor.sound.detail"),
                     isOn: Binding(get: { soundEnabled && !instantWake }, set: { soundEnabled = $0 }))
            .disabled(instantWake)
        EditorToggle(L("vm.editor.screenSleep"), detail: L("vm.editor.screenSleep.detail"), isOn: $sleepsScreenWhenHidden)
        if sleepsScreenWhenHidden, center.guests[draft.profile.id]?.screenSleepWouldLock == true {
            // The machine said so when it was last asked: its display was left on.
            note(L("vm.editor.screenSleep.locks"), warns: true)
        }
    }

    // MARK: How its system looks

    @ViewBuilder
    private var systemFields: some View {
        EditorField(L("vm.editor.appearance")) {
            LumenSegmented(selection: $appearance, options: [
                (value: "", title: L("vm.editor.asBase")),
                (value: VMAppearance.light.rawValue, title: L("vm.editor.appearance.light")),
                (value: VMAppearance.dark.rawValue, title: L("vm.editor.appearance.dark")),
                (value: VMAppearance.auto.rawValue, title: L("vm.editor.appearance.auto")),
            ])
            note(L("vm.editor.appearance.note"))
        }
        EditorField(L("vm.editor.accent")) {
            EditorChoice(label: L("vm.editor.accent"), selection: $accent,
                         symbol: { $0.isEmpty ? "desktopcomputer" : "paintpalette" },
                         options: [("", L("vm.editor.asBase"))]
                             + VMAccent.allCases.map { ($0.rawValue, L("vm.editor.accent.\($0.rawValue)")) })
            note(L("vm.editor.accent.note"))
        }
        EditorField(L("vm.editor.computerName")) {
            TextField(L("vm.editor.computerName"), text: $computerName, prompt: Text(verbatim: ""))
                .lumenField(L("vm.editor.computerName.placeholder"), isEmpty: computerName.isEmpty)
            note(L("vm.editor.computerName.note"))
        }
        EditorField(L("vm.editor.scrollBars")) {
            LumenSegmented(selection: $scrollBars, options: [
                (value: "", title: L("vm.editor.asBase")),
                (value: VMScrollBars.whenScrolling.rawValue, title: L("vm.editor.scrollBars.whenScrolling")),
                (value: VMScrollBars.always.rawValue, title: L("vm.editor.scrollBars.always")),
                (value: VMScrollBars.automatic.rawValue, title: L("vm.editor.scrollBars.automatic")),
            ])
            note(L("vm.editor.scrollBars.note"))
        }
        EditorField(L("vm.editor.dock")) {
            LumenSegmented(selection: $dockPosition, options: [(value: "", title: L("vm.editor.asBase"))]
                + VMDockPosition.allCases.map { (value: $0.rawValue, title: L("vm.editor.dock.\($0.rawValue)")) })
            LumenSegmented(selection: $dockHiding, options: [
                (value: "", title: L("vm.editor.asBase")),
                (value: "show", title: L("vm.editor.dock.show")),
                (value: "hide", title: L("vm.editor.dock.hide")),
            ])
            LumenSegmented(selection: $dockSize, options: [(value: "", title: L("vm.editor.asBase"))]
                + VMDockSize.allCases.map { (value: $0.rawValue, title: L("vm.editor.dock.size.\($0.rawValue)")) })
            note(L("vm.editor.dock.note"))
        }
        EditorToggle(L("vm.editor.wallpaper"), detail: L("vm.editor.wallpaper.detail"), isOn: $lumenWallpaper)
        if toolsAreOld {
            note(L("vm.editor.tools.old"), warns: true)
        }
        EditorToggle(L("vm.editor.clipboard"), detail: L("vm.editor.clipboard.detail"), isOn: $sharesClipboard)
        if sharesClipboard {
            let installed = draft.isNew ? center.recordedBaseInfo?.toolsVersion : center.guests[draft.profile.id]?.toolsVersion
            if let installed, installed < VMGuestTools.clipboardExportFrom {
                note(L(draft.isNew ? "vm.editor.clipboard.oldBase" : "vm.editor.clipboard.oldGuest"), warns: true)
            }
        }
        EditorToggle(L("vm.editor.files"), detail: L("vm.editor.files.detail"), isOn: $transfersFiles)
        if transfersFiles {
            let installed = draft.isNew ? center.recordedBaseInfo?.toolsVersion : center.guests[draft.profile.id]?.toolsVersion
            if let installed, installed < VMGuestTools.fileTransferFrom {
                note(L("vm.editor.files.update"), warns: true)
            }
        }
    }

    // MARK: Its start

    @ViewBuilder
    private var startFields: some View {
        EditorToggle(L("vm.editor.instantWake"), detail: L("vm.editor.instantWake.detail"), isOn: $instantWake)
        if instantWake {
            note(String(format: L("vm.editor.instantWake.note"), memoryGB))
        }
        EditorToggle(L("vm.editor.browserMode"), detail: L("vm.editor.browserMode.detail"), isOn: $browserMode)
        EditorToggle(L("vm.editor.opensSafari"), detail: L("vm.editor.opensSafari.detail"),
                     isOn: Binding(get: { opensSafari || browserMode }, set: { opensSafari = $0 }))
            .disabled(browserMode)
        EditorField(L("vm.editor.start")) {
            TextField(L("vm.editor.start"), text: $startURL, prompt: Text(verbatim: ""))
                .lumenField("https://", isEmpty: startURL.isEmpty)
        }
        .disabled(!(opensSafari || browserMode))
        EditorField(L("vm.editor.start.more")) {
            lines($morePages, placeholder: "https://", height: 64)
            note(String(format: L("vm.editor.start.more.note"), VMProfile.moreStartURLsLimit))
        }
        .disabled(!(opensSafari || browserMode) || startURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        EditorToggle(L("vm.editor.fullScreen"), detail: L("vm.editor.fullScreen.detail"), isOn: $startsFullScreen)
    }

    /// "Berlin 1 — Germany", as the proxy list names it and where it came out at its last check.
    private static func title(of entry: ProxyListEntry) -> String {
        guard let country = entry.lastCheck?.countryCode, entry.lastCheck?.isAlive == true else { return entry.displayName }
        return "\(entry.displayName) — \(CountryNames.name(for: country.uppercased()))"
    }

    private var nextLaunch: VMResources.Forecast {
        var profile = draft.profile
        profile.memoryGB = memoryGB
        profile.cores = cores == 0 ? nil : cores
        return center.nextLaunch(of: profile)
    }

    /// What this Mac is offered for a machine's memory.
    private var memoryChoices: [Int] {
        VMRequirements.memoryChoices(hostMemory: Int64(clamping: ProcessInfo.processInfo.physicalMemory))
    }

    private var recommendedMemoryGB: Int {
        VMRequirements.recommendedMemoryGB(hostMemory: Int64(clamping: ProcessInfo.processInfo.physicalMemory))
    }

    /// Less than this Mac can spare a machine, and little for macOS with Safari: it will stutter.
    private var memoryIsLow: Bool { memoryGB < recommendedMemoryGB }

    private func note(_ text: String, warns: Bool = false) -> some View {
        Text(text)
            .font(.lumenSecondary)
            .foregroundStyle(warns ? Theme.warning : Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Says why the machine was not saved, at the foot of a long form: scrolled to, so that Save
    /// is never a click that seems to do nothing.
    private func fail(_ text: String) {
        error = text
        failures += 1
    }

    private func save() {
        var profile = draft.profile
        profile.name = name
        profile.notes = notes.nonblankNote
        profile.colorIndex = colorIndex
        profile.displayID = displayID
        profile.memoryGB = memoryGB
        profile.cores = cores == 0 ? nil : cores
        profile.soundEnabled = soundEnabled
        profile.sleepsScreenWhenHidden = sleepsScreenWhenHidden
        profile.appearance = appearance.isEmpty ? nil : appearance
        profile.accent = accent.isEmpty ? nil : accent
        profile.opensSafari = opensSafari || browserMode
        profile.lumenWallpaper = lumenWallpaper
        profile.sharesClipboard = sharesClipboard
        profile.transfersFiles = transfersFiles
        profile.startsFullScreen = startsFullScreen
        profile.instantWake = instantWake
        profile.browserMode = browserMode
        profile.hourCycle = hourCycle.isEmpty ? nil : hourCycle
        profile.firstWeekday = firstWeekday == 0 ? nil : firstWeekday
        profile.scrollBars = scrollBars.isEmpty ? nil : scrollBars
        profile.keyboard = keyboard.isEmpty ? nil : keyboard
        profile.dockPosition = dockPosition.isEmpty ? nil : dockPosition
        profile.dockAutohide = dockHiding.isEmpty ? nil : dockHiding == "hide"
        profile.dockSize = dockSize.isEmpty ? nil : dockSize
        // The network card's address, as it is written: lower case, and one a card may have.
        let card = macAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard VMProfile.isMACAddress(card) else {
            fail(L("vm.editor.error.mac"))
            return
        }
        profile.macAddress = card
        // The names to block: one a line, each a host's name; said by name when one is not.
        var blocked: [String] = []
        for line in blockedHosts.split(whereSeparator: \.isNewline) {
            let written = line.trimmingCharacters(in: .whitespaces)
            guard !written.isEmpty else { continue }
            guard let host = VMProfile.blockedHost(written) else {
                fail(String(format: L("vm.editor.error.blocked"), written))
                return
            }
            if !blocked.contains(host) { blocked.append(host) }
        }
        guard blocked.count <= VMProfile.blockedHostsLimit else {
            fail(String(format: L("vm.editor.error.blocked.many"), VMProfile.blockedHostsLimit))
            return
        }
        profile.blockedHosts = blocked
        let computer = computerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if computer.isEmpty {
            profile.computerName = nil
        } else {
            guard let checked = VMGuestSettings.computerName(computer) else {
                fail(L("vm.editor.error.computerName"))
                return
            }
            profile.computerName = checked
        }
        let start = startURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if start.isEmpty {
            profile.startURL = nil
        } else {
            // "example.com" is taken as the address it means.
            let address = start.contains("://") ? start : "https://" + start
            guard let checked = VMGuestSettings.startURL(address) else {
                fail(L("vm.editor.error.start"))
                return
            }
            profile.startURL = checked
        }
        // The pages after the first: one a line, each taken as the address it means.
        var pages: [String] = []
        if profile.startURL != nil {
            for line in morePages.split(whereSeparator: \.isNewline) {
                let written = line.trimmingCharacters(in: .whitespaces)
                guard !written.isEmpty else { continue }
                guard let checked = VMGuestSettings.startURL(written.contains("://") ? written : "https://" + written) else {
                    fail(String(format: L("vm.editor.error.start.more"), written))
                    return
                }
                pages.append(checked)
            }
            guard pages.count <= VMProfile.moreStartURLsLimit else {
                fail(String(format: L("vm.editor.error.start.more.many"), VMProfile.moreStartURLsLimit))
                return
            }
        }
        profile.moreStartURLs = pages
        var lastCheck: ProxyCheckResult?
        switch proxyChoice {
        case "":
            profile.proxy = nil
            profile.countryCode = nil
        case "current":
            break
        default:
            guard let entry = chosenEntry else { break }
            profile.proxy = entry.proxy
            lastCheck = entry.lastCheck
            profile.countryCode = entry.lastCheck?.countryCode?.uppercased()
        }
        let byHand = setsLocaleByHand
        profile.localeFollowsProxy = !byHand
        profile.localeFollowsConnection = profile.proxy == nil && !byHand && directLocale == "connection"
        if byHand {
            profile.timeZoneIdentifier = timeZone.isEmpty ? nil : timeZone
            profile.language = language.isEmpty ? nil : language
        } else if profile.proxy != nil {
            // What the list's last check found, until the check at the machine's start.
            profile = profile.followingProxy(check: lastCheck)
        } else if profile.localeFollowsConnection {
            // Found when the machine starts; until then what it had, or this Mac's time zone.
            profile.timeZoneIdentifier = VMGuestSettings.automaticTimeZone(profile.timeZoneIdentifier) ?? VMGuestSettings.automaticTimeZone(TimeZone.current.identifier)
        } else {
            // This Mac's connection: sites see this Mac's address, and this Mac's time zone.
            profile.timeZoneIdentifier = VMGuestSettings.automaticTimeZone(TimeZone.current.identifier)
            profile.language = nil
        }
        // A region of the person's own goes with a language of their own.
        profile.regionCode = !byHand || language.isEmpty || regionCode.isEmpty ? nil : regionCode
        do {
            try center.save(profile)
            center.measureDisk()
            dismiss()
        } catch {
            fail(errorText(error))
        }
    }
}
