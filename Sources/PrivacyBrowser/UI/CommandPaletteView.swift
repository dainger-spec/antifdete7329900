import BrowserCore
import SwiftUI

/// ⌘K (the design's palette): every profile, the proxies, the settings and the actions of the app,
/// found by typing — arrows choose, Return runs, Esc closes. Before anything is typed, in groups:
/// the actions, the profiles, the settings; typed, the best matches first.
struct CommandPaletteView: View {
    struct Command: Identifiable {
        enum Group: Int, CaseIterable { case actions, profiles, settings }

        let id: String
        let title: String
        /// Searched with the title, shown under it (a profile's tags, where it exits).
        var detail: String?
        let symbol: String
        var group: Group = .actions
        /// Its keys, at the row's end ("⌘N").
        var shortcut: String?
        /// A command that is not listed before anything is typed, and is found only when the words
        /// typed are really in this text — a single setting (`SettingsSearch.paletteCommands`):
        /// fifty of them would bury the list, and letters in order are found in any of their names.
        var foundBy: String?
        /// When typing a profile name, raise the action that opens it above
        /// shorter, incidental matches such as Stop, Edit or Unpin.
        var opensProfileNamed: String?
        /// An exact title should beat another item with the same words in a different order.
        var preferExactTitle = false
        /// Tags use an explicit # so they do not displace ordinary profile actions.
        var requiredPrefix: String?
        /// Alternative terms are searchable without cluttering the row.
        var aliases: String?
        var run: () -> Void
    }

    let commands: [Command]
    let findingField: Bool
    var onClose: () -> Void = {}
    @State private var query: String
    /// The app's model, where the palette is the app's own and not a picture of it (`AppPalette`).
    @Environment(\.appModelForCommands) private var appModel
    @Environment(\.openSettings) private var openSettings

    static let size = CGSize(width: 560, height: 420)

    init(commands: [Command], findingField: Bool = false, onClose: @escaping () -> Void = {}, query: String = "") {
        self.commands = commands
        self.findingField = findingField
        self.onClose = onClose
        _query = State(initialValue: query)
    }

    /// What it was given, and the app's own commands with it: their keys, Check for Updates, every
    /// single setting.
    private var offered: [Command] {
        guard !findingField, let appModel else { return commands }
        let open = openSettings
        return AppPalette.completed(commands, model: appModel, openSettings: { open() })
    }

    var results: [Command] {
        if findingField { return Self.matchFields(commands, query: query) }
        return Self.rank(offered, query: query)
    }

    // Field names are short. Require actual words or stems so an unrelated
    // sequence of letters in several aliases cannot look like a setting.
    private static func matchFields(_ fields: [Command], query: String) -> [Command] {
        guard !TextSearch.words(query).isEmpty else { return fields }
        return fields.enumerated().compactMap { index, field -> (Int, Int, Command)? in
            let label = field.title + " " + (field.detail ?? "")
            guard let score = TextSearch.score(query, in: label + " " + (field.aliases ?? "")) else { return nil }
            let direct = TextSearch.score(query, in: field.title) != nil
            return (score + (direct ? 100 : 0), index, field)
        }
        .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
        .map(\.2)
    }

    /// The commands that match `query`, best first; for none, all of them by group, in their order.
    static func rank(_ commands: [Command], query: String) -> [Command] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            return commands.enumerated()
                .filter { $0.element.foundBy == nil && $0.element.requiredPrefix == nil }
                .sorted { ($0.element.group.rawValue, $0.offset) < ($1.element.group.rawValue, $1.offset) }
                .map(\.element)
        }
        return commands.enumerated()
            .compactMap { index, command -> (Bool, Int, Int, Command)? in
                if let prefix = command.requiredPrefix, !text.hasPrefix(prefix) { return nil }
                if let words = command.foundBy, !TextSearch.finds(text, in: words) { return nil }
                let label = command.title + " " + (command.detail ?? "")
                guard let score = CommandSearch.score(text, label) else { return nil }
                let name = command.opensProfileNamed
                let exactName = command.preferExactTitle ? command.title : name
                let exact = exactName?.caseInsensitiveCompare(text) == .orderedSame
                let code = text.hasPrefix("#") && command.detail?.localizedCaseInsensitiveContains(text) == true
                let opens = name != nil && (name?.localizedCaseInsensitiveContains(text) == true || code)
                return (exact, score + (opens ? 100 : 0), index, command)
            }
            .sorted {
                if $0.0 != $1.0 { return $0.0 }
                return $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2
            }
            .map(\.3)
    }

    var body: some View {
        PaletteResults(shown: results, findingField: findingField, query: $query, onClose: onClose)
    }
}

/// Moving the highlight should not rank every command again. Keep the selected
/// identity across live model updates so Return cannot follow a different row.
private struct PaletteResults: View {
    typealias Command = CommandPaletteView.Command
    let shown: [Command]
    let findingField: Bool
    @Binding var query: String
    let onClose: () -> Void
    @State private var selectedID: String?
    @FocusState private var searching: Bool

    private var selected: Int {
        guard let selectedID else { return 0 }
        return shown.firstIndex { $0.id == selectedID } ?? -1
    }

    private func move(_ offset: Int) {
        guard !shown.isEmpty else { return }
        selectedID = shown[min(max(0, selected + offset), shown.count - 1)].id
    }

    var body: some View {
        let selected = self.selected
        let prompt = L(findingField ? "editor.find.prompt" : "palette.search")
        let grouped = !findingField && query.trimmingCharacters(in: .whitespaces).isEmpty
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textTertiary)
                TextField(prompt, text: $query, prompt: Text(prompt))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.paletteSearch))
                    #endif
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($searching)
                    .onSubmit { run(shown) }
                    .onKeyPress(.downArrow) {
                        move(1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        move(-1)
                        return .handled
                    }
                KeyCap(keys: "esc", small: true) // l10n: not text
            }
            .padding(.horizontal, 18)
            .frame(height: 54)
            Rectangle().fill(Theme.divider).frame(height: 1)
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, command in
                            if grouped, index == 0 || shown[index - 1].group != command.group {
                                Text(Self.title(of: command.group))
                                    .lumenCaps()
                                    .padding(.horizontal, 10)
                                    .padding(.top, index == 0 ? 6 : 14)
                                    .padding(.bottom, 4)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            row(command, selected: index == selected)
                                #if DEBUG
                                .background(SettingsFlowCheck.mark(.paletteRow(command.id)))
                                #endif
                                .id(command.id)
                                .onTapGesture { perform(command) }
                        }
                    }
                    .padding(8)
                }
                .onChange(of: selected) { _, index in
                    if shown.indices.contains(index) { scroller.scrollTo(shown[index].id) }
                }
                .onChange(of: query) {
                    if let first = shown.first { scroller.scrollTo(first.id, anchor: .top) }
                }
                .overlay {
                    if shown.isEmpty {
                        Text(L("palette.nothing"))
                            .font(.lumenBody)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 14) {
                hint("↑↓", L("palette.hint.choose")) // l10n: not text
                hint("↵", L(findingField ? "editor.find.go" : "palette.hint.run")) // l10n: not text
                hint("esc", L("palette.hint.close")) // l10n: not text
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 34)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L(findingField ? "editor.find.hint" : "palette.hint"))
        }
        .sheetFrame(width: CommandPaletteView.size.width, height: CommandPaletteView.size.height)
        .background(Theme.raised)
        .onChange(of: query) { _, _ in selectedID = nil }
        .onAppear { searching = true }
        .onExitCommand(perform: onClose)
    }

    static func title(of group: Command.Group) -> String {
        switch group {
        case .actions: return L("palette.group.actions")
        case .profiles: return L("palette.group.profiles")
        case .settings: return L("palette.group.settings")
        }
    }

    private func hint(_ keys: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            KeyCap(keys: keys, small: true)
            Text(text).font(.lumenSecondary).foregroundStyle(Theme.textTertiary)
        }
    }

    private func row(_ command: Command, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: command.symbol)
                .font(.system(size: 13))
                .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(command.title)
                    .font(.lumenLabel)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let detail = command.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let shortcut = command.shortcut {
                KeyCap(keys: shortcut, small: true)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: command.detail?.isEmpty == false ? 44 : 34)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .fill(selected ? Theme.rowSelected : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { perform(command) }
    }

    private func run(_ shown: [Command]) {
        let selected = self.selected
        guard shown.indices.contains(selected) else { return }
        perform(shown[selected])
    }

    private func perform(_ command: Command) {
        onClose()
        // After the palette has gone: what the command opens may be a sheet of its own.
        DispatchQueue.main.async { command.run() }
    }
}
