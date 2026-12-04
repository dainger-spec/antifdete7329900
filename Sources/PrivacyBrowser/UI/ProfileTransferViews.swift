import AppKit
import BrowserCore
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A profile export (`ProfileTransfer`): one file, encrypted with a password of its own.
    static let privacyBrowserProfile = UTType(filenameExtension: ProfileTransfer.fileExtension, conformingTo: .data) ?? .data
}

/// A spinner and what is being done meanwhile, at the left of a sheet's footer: a spinner alone said
/// nothing of a wait that can take a minute (a whole profile's website data, a profile started to be read).
struct SheetWorking: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.lumenSecondary)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Show in Finder" for a file a sheet has just written.
struct RevealSavedFile: View {
    let url: URL

    var body: some View {
        Button(L("transfer.reveal")) { SystemOpen.revealInFinder([url]) }
            .buttonStyle(.lumenGhost)
    }
}

/// Only opening an export can tell us about its header. A failure while writing
/// the destination may concern the local vault or disk instead.
func profileImportErrorText(_ error: Error, opening: Bool) -> String {
    if opening {
        if error is DecodingError { return L("transfer.error.damaged") }
        if let file = error as? CocoaError {
            switch file.code {
            case .fileReadNoSuchFile, .fileNoSuchFile: return L("transfer.error.missing")
            case .fileReadNoPermission: return L("transfer.error.access")
            default: break
            }
        }
    }
    switch error as? CoreError {
    case .authenticationFailed?: return L("transfer.error.password")
    case ProfileTransfer.unrecognizedFile?: return L("transfer.error.notExport")
    case .unsupportedFormat? where opening: return L("transfer.error.version")
    case .corruptData? where opening: return L("transfer.error.damaged")
    default: return errorText(error)
    }
}

/// Writes one profile — settings and proxy, passwords, history, bookmarks, cookies and website
/// data, Safari's own state of it — into a `.pbprofile` file encrypted with a password of its own,
/// for another Mac, a backup or a colleague. A running profile is stopped first: only then is its
/// website data sealed, and only sealed is it whole.
struct ProfileExportView: View {
    let profile: ProfileSummary
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var working = false
    @State private var saved: URL?
    @State private var error: String?
    /// It ran when Export was pressed: it is stopped first, and the wait says so.
    @State private var stoppingFirst = false

    static let minimumPasswordLength = 8

    private var isRunning: Bool { model.isRunning(profile.id) }
    private var canExport: Bool {
        !working && saved == nil && password.count >= Self.minimumPasswordLength && password == confirmation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(format: L("transfer.export.title"), profile.name), subtitle: L("transfer.export.explanation"))
            // The app's own fields, not the system's grouped form: there the two password fields had
            // no box at all (CI run's sheet-profile-export).
            VStack(alignment: .leading, spacing: 14) {
                if isRunning && saved == nil {
                    Label(L("transfer.export.running"), systemImage: "exclamationmark.triangle")
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SheetField(L("transfer.password")) {
                    SecureField(L("transfer.password"), text: $password, prompt: Text(verbatim: ""))
                        .lumenField()
                        .disabled(working || saved != nil)
                }
                SheetField(L("transfer.password.repeat")) {
                    SecureField(L("transfer.password.repeat"), text: $confirmation, prompt: Text(verbatim: ""))
                        .lumenField()
                        .onSubmit { if canExport { export() } }
                        .disabled(working || saved != nil)
                }
                Label(L("transfer.password.note"), systemImage: "exclamationmark.triangle")
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let saved {
                    Label(String(format: L("transfer.export.done"), saved.lastPathComponent), systemImage: "checkmark.circle")
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textPrimary)
                }
                if let error {
                    Text(error).foregroundStyle(Theme.danger).font(.lumenSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 18)
            SheetFooter(leading: {
                if working {
                    SheetWorking(text: L(stoppingFirst ? "transfer.export.working.stopping" : "transfer.export.working"))
                } else if let saved {
                    RevealSavedFile(url: saved)
                } else if !canExport {
                    // Why Export is off.
                    SheetWhy(text: L(password.count < Self.minimumPasswordLength ? "transfer.why.short" : "transfer.why.mismatch"))
                }
            }, buttons: {
                Button(L(saved == nil ? "common.cancel" : "common.done")) { dismiss() }
                    .buttonStyle(.lumenSecondary)
                    .keyboardShortcut(.cancelAction)
                if saved == nil {
                    Button(L(isRunning ? "transfer.export.actionStop" : "transfer.export.action"), action: export)
                        .buttonStyle(.lumenPrimary)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canExport)
                }
            })
        }
        .sheetFrame(width: 480)
        .background(Theme.raised)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(profile.name).\(ProfileTransfer.fileExtension)"
        panel.allowedContentTypes = [.privacyBrowserProfile]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        working = true
        stoppingFirst = isRunning
        error = nil
        Task {
            do {
                _ = try await model.exportProfile(profile.id, to: url, password: password)
                saved = url
            } catch {
                self.error = errorText(error)
            }
            working = false
        }
    }
}

/// Brings a `.pbprofile` file in as a new profile: the file is opened with its password and
/// described first — its name, what it holds, its proxy — and imported only when asked, as a
/// profile of its own beside the ones already here.
struct ProfileImportView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private enum Field: Hashable { case password, name }
    @FocusState private var focus: Field?
    @State private var choosingFile = false
    @State private var file: URL?
    @State private var password = ""
    @State private var manifest: ProfileTransfer.Manifest?
    @State private var name = ""
    @State private var working = false
    @State private var imported: ProfileSummary?
    @State private var error: String?
    @State private var checkPassword = false

    init() {}

    #if DEBUG
    init(checking file: URL) {
        _file = State(initialValue: file)
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L("transfer.import.title"), subtitle: L("transfer.import.explanation"))
            Form {
                HStack(spacing: 10) {
                    Button { choosingFile = true } label: { Label(L("transfer.import.choose"), systemImage: "doc") }
                        .buttonStyle(.lumenSecondary)
                        .disabled(working || imported != nil)
                    if let file {
                        Text(file.lastPathComponent)
                            .font(.lumenBody).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if file != nil, manifest == nil {
                    SheetField(L("transfer.password")) {
                        SecureField(L("transfer.password"), text: $password, prompt: Text(verbatim: ""))
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .focused($focus, equals: .password)
                            .lumenField(error: checkPassword)
                            .onAppear { focus = .password }
                            .onSubmit(open)
                            .disabled(working)
                            .onChange(of: password) {
                                if checkPassword { error = nil }
                                checkPassword = false
                            }
                    }
                }
                if let manifest {
                    SheetField(L("transfer.import.name")) {
                        TextField(L("transfer.import.name"), text: $name, prompt: Text(verbatim: ""))
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .focused($focus, equals: .name)
                            .lumenField()
                            .onAppear { focus = .name }
                            .disabled(working || imported != nil)
                    }
                    summary(manifest)
                }
                if let imported {
                    Label(String(format: L("transfer.import.done"), imported.name), systemImage: "checkmark.circle")
                        .foregroundStyle(Theme.textPrimary)
                }
                if let error {
                    Text(error).foregroundStyle(Theme.danger).font(.lumenSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.importProblem(error)))
                        #endif
                }
            }
            .lumenForm()
            SheetFooter(leading: {
                if working { SheetWorking(text: L(manifest == nil ? "transfer.import.working.open" : "transfer.import.working")) }
            }, buttons: {
                Button(L(imported == nil ? "common.cancel" : "common.done")) { dismiss() }
                    .buttonStyle(.lumenSecondary)
                    .keyboardShortcut(.cancelAction)
                if imported == nil {
                    if manifest == nil {
                        Button(L("transfer.import.open"), action: open)
                            .buttonStyle(.lumenPrimary)
                            .keyboardShortcut(.defaultAction)
                            .disabled(working || file == nil || password.isEmpty)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.importOpen))
                            #endif
                    } else {
                        Button(L("transfer.import.action"), action: importProfile)
                            .buttonStyle(.lumenPrimary)
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.importConfirm))
                            #endif
                            .keyboardShortcut(.defaultAction)
                            .disabled(working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            })
        }
        .sheetFrame(width: 480)
        .background(Theme.raised)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.privacyBrowserProfile, .data]) { result in
            switch result {
            case let .success(url):
                file = url
                checkPassword = false
                password = ""
                name = ""
                manifest = nil
                error = nil
                focus = .password
            case let .failure(failure):
                if (failure as? CocoaError)?.code != .userCancelled { error = errorText(failure) }
            }
        }
    }

    private func summary(_ manifest: ProfileTransfer.Manifest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(format: L("transfer.import.contents"), manifest.passwordCount, manifest.historyCount, manifest.bookmarkCount))
            Text(L(manifest.hasWebsiteData ? "transfer.import.websiteData" : "transfer.import.noWebsiteData"))
            Text(manifest.configuration.proxy.map { String(format: L("transfer.import.proxy"), "\($0.host):\($0.port)") }
                 ?? L("transfer.import.direct"))
            Text(String(format: L("transfer.import.exportedAt"),
                        manifest.exportedAt.shown(date: .abbreviated, time: .shortened)))
            // What the import leaves out of the file's settings (APP-08 of the security audit):
            // said before the person imports, so that nothing of the file goes around the proxy
            // unseen.
            let leftOut = ProfileTransfer.LeftOut(of: manifest.configuration)
            if !leftOut.isEmpty {
                Label(String(format: L("transfer.import.leftOut"), leftOutList(leftOut)), systemImage: "exclamationmark.shield")
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            Text(L("transfer.import.trust"))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .font(.lumenSecondary)
        .foregroundStyle(Theme.textSecondary)
    }

    /// The settings left out, in a sentence: the bypassed sites by name (the first few), then the rest.
    private func leftOutList(_ leftOut: ProfileTransfer.LeftOut) -> String {
        var items: [String] = []
        if !leftOut.directDomains.isEmpty {
            let shown = leftOut.directDomains.prefix(4).joined(separator: ", ")
            let more = leftOut.directDomains.count > 4 ? String(format: L("transfer.import.leftOut.more"), leftOut.directDomains.count - 4) : ""
            items.append(String(format: L("transfer.import.leftOut.direct"), shown + more))
        }
        if leftOut.safeBrowsing { items.append(L("transfer.import.leftOut.safeBrowsing")) }
        if leftOut.localRequests { items.append(L("transfer.import.leftOut.localRequests")) }
        return items.joined(separator: "; ")
    }

    private func open() {
        guard let file, !password.isEmpty, !working else { return }
        working = true
        checkPassword = false
        error = nil
        Task {
            do {
                let found = try await model.readProfileExport(file, password: password)
                manifest = found
                name = found.name
            } catch {
                checkPassword = (error as? CoreError) == .authenticationFailed
                self.error = profileImportErrorText(error, opening: true)
            }
            working = false
            focus = manifest != nil ? .name : (checkPassword ? .password : nil)
        }
    }

    private func importProfile() {
        guard let file, manifest != nil, !working else { return }
        working = true
        error = nil
        Task {
            do {
                imported = try await model.importProfile(from: file, password: password,
                                                         name: name.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                self.error = profileImportErrorText(error, opening: false)
            }
            working = false
        }
    }
}

/// Writes a profile's cookies to a file another browser, a cookie extension or an automation tool
/// reads (`CookieExport`). The file is not encrypted — a session cookie in it is the session —
/// which the sheet says before anything is written. A stopped profile is started without a window
/// to be read, and stopped again.
struct CookieExportView: View {
    let profile: ProfileSummary
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var format: CookieExport.Format = .netscape
    @State private var working = false
    @State private var saved: (url: URL, count: Int)?
    @State private var error: String?

    private func label(_ format: CookieExport.Format) -> String {
        switch format {
        case .netscape: return L("cookieExport.format.netscape")
        case .extensionJSON: return L("cookieExport.format.extension")
        case .playwright: return L("cookieExport.format.playwright")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: String(format: L("cookieExport.title"), profile.name), subtitle: L("cookieExport.explanation"))
            Form {
                Picker(L("cookieExport.format"), selection: $format) {
                    ForEach(CookieExport.Format.allCases, id: \.self) { Text(label($0)).tag($0) }
                }
                .disabled(working || saved != nil)
                Label(L("cookieExport.warning"), systemImage: "exclamationmark.triangle")
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                if !model.isRunning(profile.id) && saved == nil {
                    Text(L("cookieExport.stopped"))
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let saved {
                    Label(String(format: L("cookieExport.done"), saved.count, saved.url.lastPathComponent), systemImage: "checkmark.circle")
                        .foregroundStyle(Theme.textPrimary)
                }
                if let error {
                    Text(error).foregroundStyle(Theme.danger).font(.lumenSecondary)
                }
            }
            .lumenForm()
            SheetFooter(leading: {
                if working {
                    SheetWorking(text: L("cookieExport.working"))
                } else if let saved {
                    RevealSavedFile(url: saved.url)
                }
            }, buttons: {
                Button(L(saved == nil ? "common.cancel" : "common.done")) { dismiss() }
                    .buttonStyle(.lumenSecondary)
                    .keyboardShortcut(.cancelAction)
                if saved == nil {
                    Button(L("cookieExport.action"), action: export)
                        .buttonStyle(.lumenPrimary)
                        .keyboardShortcut(.defaultAction)
                        .disabled(working)
                }
            })
        }
        .sheetFrame(width: 480)
        .background(Theme.raised)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(profile.name) cookies.\(format.fileExtension)"
        panel.allowedContentTypes = [format == .netscape ? .plainText : .json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        working = true
        error = nil
        let format = format
        Task {
            do {
                let cookies = try await model.exportCookies(of: profile.id)
                try CookieExport.data(cookies, format: format).write(to: url, options: .atomic)
                saved = (url, CookieExport.count(cookies, format: format))
            } catch {
                self.error = String(format: L("cookieExport.failed"), errorText(error))
            }
            working = false
        }
    }
}
