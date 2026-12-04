import AppKit
import SwiftUI

/// Draw the list above the whole sheet so a field inside a scroll view can open
/// in either direction, without clipping the last rows or inheriting the system menu material.
private struct OpenChoiceKey: EnvironmentKey {
    static var defaultValue: Binding<UUID?> { .constant(nil) }
}

private extension EnvironmentValues {
    var openChoice: Binding<UUID?> {
        get { self[OpenChoiceKey.self] }
        set { self[OpenChoiceKey.self] = newValue }
    }
}

/// The field, search and VoiceOver keep the complete label. Display presets also
/// show their resolution in a separate column when the list is open.
private struct ChoiceRow {
    let title: String
    let symbol: String
    let country: String?
    let name: String
    let detail: String?

    init(_ title: String, symbol: String, country: String?, separator: String?) {
        self.country = country
        self.title = title
        self.symbol = symbol
        if let separator, let split = title.range(of: separator, options: .backwards) {
            name = String(title[..<split.lowerBound])
            detail = String(title[split.upperBound...])
        } else {
            name = title
            detail = nil
        }
    }
}

private struct ChoicePresentation {
    let id: UUID
    let anchor: Anchor<CGRect>
    let label: String
    let rows: [ChoiceRow]
    let selected: Int?
    let dividers: Set<Int>
    let preferredWidth: CGFloat
    let choose: (Int) -> Void

    // Measure once when presenting the options. Hovering and filtering keep
    // the same width, including enough room for the heavier selected label.
    static func width(for rows: [ChoiceRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let minimum: CGFloat = rows.contains { $0.detail != nil } ? 343 : (rows.count > 12 ? 260 : 196)
        let widest = rows.reduce(CGFloat.zero) { width, row in
            max(width, (row.title as NSString).size(withAttributes: [.font: font]).width)
        }
        // Outer and row insets, symbol, checkmark, stack spacing and rounding.
        return min(440, max(minimum, ceil(widest) + 96))
    }
}

private struct ChoiceAnchor: PreferenceKey {
    static var defaultValue: ChoicePresentation? { nil }
    static func reduce(value: inout ChoicePresentation?, nextValue: () -> ChoicePresentation?) {
        if let next = nextValue() { value = next }
    }
}

struct EditorChoiceHost: ViewModifier {
    @State private var open: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.openChoice, $open)
            .scrollDisabled(open != nil)
            .allowsHitTesting(open == nil)
            .accessibilityHidden(open != nil)
            .overlayPreferenceValue(ChoiceAnchor.self) { choice in
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        if let choice, choice.id == open {
                            Button { open = nil } label: {
                                Color.clear
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut(.cancelAction)
                            .focusable(false)
                            .accessibilityHidden(true)
                            .transition(.identity)

                            ChoiceList(choice: choice, field: geometry[choice.anchor], room: geometry.size) {
                                open = nil
                            }
                            #if DEBUG
                            .background(SettingsFlowCheck.mark(.openChoice))
                            #endif
                            .id(choice.id)
                            .transition(.opacity)
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                    .animation(Motion.isReduced(reduceMotion) ? nil : .easeOut(duration: open == nil ? 0.11 : 0.18),
                               value: open)
                }
                .allowsHitTesting(open != nil)
            }
    }
}

/// Return and Escape belong to the open list until the user chooses or dismisses it.
private struct EditorShortcut: ViewModifier {
    @Environment(\.openChoice) private var open
    let shortcut: KeyboardShortcut

    func body(content: Content) -> some View {
        content.keyboardShortcut(open.wrappedValue == nil ? shortcut : nil)
    }
}

/// Text views can send cancelOperation instead of invoking the footer shortcut.
/// Give an open choice first refusal, just as the shortcut does.
private struct EditorExit: ViewModifier {
    @Environment(\.openChoice) private var open
    let cancel: () -> Void

    func body(content: Content) -> some View {
        content.onExitCommand {
            if open.wrappedValue != nil { open.wrappedValue = nil }
            else { cancel() }
        }
    }
}

extension View {
    func editorExit(_ cancel: @escaping () -> Void) -> some View {
        modifier(EditorExit(cancel: cancel))
    }

    func editorShortcut(_ shortcut: KeyboardShortcut) -> some View {
        modifier(EditorShortcut(shortcut: shortcut))
    }
}

struct EditorChoice<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let symbol: (Value) -> String
    let options: [(value: Value, title: String)]
    var countries: [Value: String] = [:]
    var dividerBefore: Value?
    var detailSeparator: String?
    var groupBySymbol = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.openChoice) private var open
    @State private var id = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var expanded: Bool { open.wrappedValue == id }

    var body: some View {
        let selected = options.firstIndex { $0.value == selection }
        let current = selected.map { ChoiceRow(options[$0].title, symbol: symbol(options[$0].value), country: countries[options[$0].value], separator: detailSeparator) }
        Button {
            open.wrappedValue = expanded ? nil : id
        } label: {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    if let country = current?.country {
                        CountryFlag(code: country, size: 15).accessibilityHidden(true)
                    }
                    Text(verbatim: current?.name ?? "—")
                        .font(.lumenBody)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail = current?.detail {
                        Text(verbatim: detail)
                            .font(.lumenSecondary)
                            .monospacedDigit()
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering || expanded ? Theme.textPrimary : Theme.textSecondary)
            }
            .padding(.horizontal, 11)
            .frame(height: Theme.buttonHeight)
            .editorInput(active: hovering || expanded || focused)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onKeyPress(.downArrow) { open.wrappedValue = id; return .handled }
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 && enabled }
        .animation(Motion.isReduced(reduceMotion) ? nil : Theme.hoverAnimation, value: hovering)
        .animation(Motion.isReduced(reduceMotion) ? nil : Motion.toggle, value: expanded)
        .accessibilityLabel(label)
        .accessibilityValue(current?.title ?? "—")
        .help(current?.title ?? label)
        .anchorPreference(key: ChoiceAnchor.self, value: .bounds) { anchor in
            guard expanded else { return nil }
            let rows = options.map { ChoiceRow($0.title, symbol: symbol($0.value), country: countries[$0.value], separator: detailSeparator) }
            let dividers = Set(rows.indices.dropFirst().filter { index in
                (groupBySymbol && rows[index].symbol != rows[index - 1].symbol)
                    || dividerBefore.map { $0 == options[index].value } == true
            })
            return ChoicePresentation(id: id, anchor: anchor, label: label, rows: rows,
                                      selected: selected, dividers: dividers,
                                      preferredWidth: ChoicePresentation.width(for: rows),
                                      choose: { index in selection = options[index].value })
        }
        .onChange(of: expanded) { wasOpen, isOpen in
            if wasOpen && !isOpen { focused = true }
        }
        .onDisappear { if expanded { open.wrappedValue = nil } }
    }
}

private struct ChoiceList: View {
    let choice: ChoicePresentation
    let field: CGRect
    let room: CGSize
    let dismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var query = ""
    @State private var highlighted: Int?
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool

    private let rowHeight: CGFloat = 30
    private var searchable: Bool { choice.rows.count > 12 }
    private var matches: [Int] {
        choice.rows.indices.filter { query.isEmpty || choice.rows[$0].title.localizedStandardContains(query) }
    }

    var body: some View {
        let rows = matches
        let gap: CGFloat = 4
        let below = room.height - field.maxY - gap - 8
        let above = field.minY - gap - 8
        let ideal = CGFloat(max(1, min(8, choice.rows.count))) * rowHeight
            + (searchable ? 37 : 0) + CGFloat(choice.dividers.count * 9) + 10
        let opensDown = below >= ideal || below >= above
        let height = min(ideal, max(rowHeight, opensDown ? below : above))
        let width = min(choice.preferredWidth, room.width - 16)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                if searchable {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary)
                        TextField(L("editor.choice.search"), text: $query)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                            .onSubmit { commit() }
                    }
                    .font(.lumenBody)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    Theme.hairline.frame(height: 1).padding(.bottom, 4)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if rows.isEmpty {
                            Text(L("editor.choice.empty")).font(.lumenSecondary)
                                .foregroundStyle(Theme.textSecondary).padding(10)
                        }
                        ForEach(rows, id: \.self) { index in
                            VStack(spacing: 0) {
                                if query.isEmpty && choice.dividers.contains(index) {
                                    Theme.hairline.frame(height: 1).padding(.vertical, 4).padding(.horizontal, 9)
                                }
                                row(index)
                            }
                            .id(index)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .focusable(!searchable)
                .focusEffectDisabled()
                .focused($listFocused)
                .onAppear {
                    highlighted = choice.selected ?? rows.first
                    if let highlighted {
                        // Start on a whole row, even with an even number of visible choices.
                        scroll.scrollTo(max(0, highlighted - 3), anchor: .top)
                    }
                    if searchable { searchFocused = true } else { listFocused = true }
                }
                .onChange(of: query) {
                    highlighted = rows.first
                    if let first = rows.first { scroll.scrollTo(first, anchor: .top) }
                }
            }
            .onKeyPress(.upArrow) { move(-1, through: rows, scroll: scroll) }
            .onKeyPress(.downArrow) { move(1, through: rows, scroll: scroll) }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(5)
        .frame(width: width, height: height)
        .background(Theme.field)
        .clipShape(shape)
        .overlay(shape.strokeBorder(LinearGradient(colors: [Theme.edge, Theme.strongBorder],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
            .allowsHitTesting(false))
        .shadow(color: .black.opacity(0.65), radius: 15, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(choice.label)
        .onKeyPress(.return) { commit(); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onExitCommand(perform: dismiss)
        // Keep the edge next to the field anchored, including when the list opens upwards.
        .scaleEffect(appeared ? 1 : 0.985, anchor: opensDown ? .topLeading : .bottomLeading)
        .offset(y: appeared ? 0 : (opensDown ? -4 : 4))
        .onAppear {
            withAnimation(Motion.isReduced(reduceMotion) ? nil : Theme.appearAnimation) { appeared = true }
        }
        .offset(x: min(max(field.minX, 8), room.width - width - 8),
                y: opensDown ? field.maxY + gap : field.minY - gap - height)
    }

    private func row(_ index: Int) -> some View {
        let item = choice.rows[index]
        let selected = choice.selected == index
        let active = highlighted == index
        return Button {
            dismiss()
            choice.choose(index)
        } label: {
            HStack(spacing: 10) {
                Group {
                    if let country = item.country {
                        CountryFlag(code: country, size: 15)
                    } else {
                        Image(systemName: item.symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(selected ? Theme.backdrop : Theme.textSecondary)
                    }
                }
                .frame(width: 18)
                .accessibilityHidden(true)
                Text(verbatim: item.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.backdrop : Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if let detail = item.detail {
                    Text(verbatim: detail)
                        .font(.lumenSecondary)
                        .monospacedDigit()
                        .foregroundStyle(selected ? Theme.backdrop.opacity(0.68) : Theme.textSecondary)
                        .fixedSize()
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.backdrop)
                    .frame(width: 12)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight - 1)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Theme.textPrimary : (active ? Theme.hairline : .clear)))
            .padding(.bottom, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { if $0 { highlighted = index } }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(item.title)
        .help(item.title)
    }

    private func move(_ delta: Int, through rows: [Int], scroll: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .handled }
        let current = highlighted.flatMap { rows.firstIndex(of: $0) } ?? (delta > 0 ? -1 : rows.count)
        let next = rows[min(max(current + delta, 0), rows.count - 1)]
        highlighted = next
        scroll.scrollTo(next)
        return .handled
    }

    private func commit() {
        guard let highlighted, matches.contains(highlighted) else { return }
        dismiss()
        choice.choose(highlighted)
    }
}
