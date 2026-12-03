import SwiftUI

/// A sheet's title block: the title (15 / semibold) and, when there is one, a sentence under it.
struct SheetHeader: View {
    let title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle)
                    .font(.lumenBody)
                    .lineSpacing(2)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 14)
        // The horizon's light along the sheet's top edge: brightest at the middle, gone by the corners.
        .overlay(alignment: .top) {
            LinearGradient(stops: [.init(color: .clear, location: 0.04), .init(color: Theme.rim.opacity(0.34), location: 0.5),
                                   .init(color: .clear, location: 0.96)], startPoint: .leading, endPoint: .trailing)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }
}

/// A field of a sheet under its label (12 / medium, `t2`): the label is the field's name for
/// VoiceOver too, so the field inside is given the same title.
struct SheetField<Field: View>: View {
    let label: String
    @ViewBuilder let field: () -> Field

    init(_ label: String, @ViewBuilder field: @escaping () -> Field) {
        self.label = label
        self.field = field
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            field()
        }
    }
}

/// Why a sheet's main action is off, at the foot's left (12, `t3`).
struct SheetWhy: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.lumenSecondary)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A sheet's bottom bar: a hairline, a note or status on the left, its buttons on the right.
struct SheetFooter<Leading: View, Buttons: View>: View {
    let leading: Leading
    let buttons: Buttons

    init(@ViewBuilder leading: () -> Leading, @ViewBuilder buttons: () -> Buttons) {
        self.leading = leading()
        self.buttons = buttons()
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 8) {
                leading
                Spacer(minLength: 12)
                buttons
            }
            .padding(.horizontal, 24)
            .frame(height: 60)
        }
    }
}

extension SheetFooter where Leading == EmptyView {
    init(@ViewBuilder buttons: () -> Buttons) {
        self.init(leading: { EmptyView() }, buttons: buttons)
    }
}

extension View {
    /// A native grouped `Form` on the sheet's own surface (no second background behind its groups).
    func lumenForm() -> some View {
        self
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
    }
}

// MARK: - One size rule for every sheet

/// How much of the Profiles window a sheet may take: the window's content less a margin around
/// the sheet (`providesSheetRoom` measures it). Zero: not known — a sheet then takes the size it
/// asks for (the UI snapshots, which set it to show a sheet in the narrowest window).
private struct SheetRoomKey: EnvironmentKey {
    static let defaultValue: CGSize = .zero
}

extension EnvironmentValues {
    var sheetRoom: CGSize {
        get { self[SheetRoomKey.self] }
        set { self[SheetRoomKey.self] = newValue }
    }
}

/// The size a sheet asks for, but never more than the window has room for: what does not fit
/// scrolls in the sheet's own list or scroll view. A sheet of a fixed size used to be cut by a
/// window narrower or lower than it. Without a height, the sheet is as tall as its content, up to
/// the room there is.
private struct SheetFrame: ViewModifier {
    let width: CGFloat?
    let height: CGFloat?
    @Environment(\.sheetRoom) private var room

    func body(content: Content) -> some View {
        content
            .frame(width: width.map { capped($0, room.width) }, height: height.map { capped($0, room.height) })
            .frame(maxHeight: height == nil && room.height > 0 ? room.height : nil)
    }

    private func capped(_ wanted: CGFloat, _ available: CGFloat) -> CGFloat {
        available > 0 ? min(wanted, available) : wanted
    }
}

/// The room every sheet of a window has: the window's content, measured, less a margin around the
/// sheet. The Profiles window's root view gives it (`RootView`); the UI snapshots give it to a
/// window with a real sheet, to check that the sheet fits.
struct SheetRoomProvider: ViewModifier {
    @State private var windowSize: CGSize = .zero

    /// A sheet hangs under the title bar: 20 pt of margin on each side, the title bar's band above
    /// and 28 pt below.
    static func room(in window: CGSize) -> CGSize {
        guard window.width > 0, window.height > 0 else { return .zero }
        return CGSize(width: max(0, window.width - 40), height: max(0, window.height - 56))
    }

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { windowSize = geometry.size }
                    .onChange(of: geometry.size) { _, size in windowSize = size }
            })
            .environment(\.sheetRoom, Self.room(in: windowSize))
    }
}

extension View {
    /// A sheet's size: see `SheetFrame`.
    func sheetFrame(width: CGFloat? = nil, height: CGFloat? = nil) -> some View {
        modifier(SheetFrame(width: width, height: height))
    }

    /// The room for this window's sheets: see `SheetRoomProvider`.
    func providesSheetRoom() -> some View {
        modifier(SheetRoomProvider())
    }
}

// MARK: - Profile, machine and connection editors

private struct EditorSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isLumenEditor: Bool {
        get { self[EditorSurfaceKey.self] }
        set { self[EditorSurfaceKey.self] = newValue }
    }
}

extension View {
    func editorSurface() -> some View {
        background(Theme.backdrop)
            .modifier(EditorChoiceHost())
            .environment(\.isLumenEditor, true)
    }
}

/// Reuse the main window's navigation rows. Scrolling the index on a short screen
/// must never move the fields, so it has its own reader and separate row identifiers.
struct EditorSidebar<Item: Hashable, Icon: View, Actions: View>: View {
    let name: String
    let detail: String
    let items: [Item]
    let selected: Item
    let title: (Item) -> String
    let symbol: (Item) -> String
    let select: (Item) -> Void
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let actions: () -> Actions

    private struct RowID: Hashable { let item: Item }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                icon().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .help(name)
                    Text(detail)
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 86)
            Theme.divider.frame(height: 1).padding(.horizontal, 16)
            ScrollViewReader { index in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(items, id: \.self) { item in
                            SidebarItem(symbol: symbol(item), title: title(item), count: nil,
                                        selected: selected == item) { select(item) }
                                .id(RowID(item: item))
                        }
                    }
                    .padding(10)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: selected, initial: true) { index.scrollTo(RowID(item: selected)) }
            }
            actions()
        }
        .lumenFrost()
        .overlay(alignment: .trailing) { Theme.divider.frame(width: 1) }
    }
}

private struct EditorPositions: PreferenceKey {
    struct Value: Equatable {
        var height: CGFloat = 0
        var sections: [String: CGRect] = [:]
    }

    static var defaultValue: Value { Value() }

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.height = max(value.height, next.height)
        value.sections.merge(next.sections, uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func editorAnchor(_ id: String) -> some View {
        padding(.top, 20)
            .background(GeometryReader { geometry in
                Color.clear.preference(key: EditorPositions.self, value: .init(
                    sections: [id: geometry.frame(in: .named("editorScroll"))]))
            })
            .id(id)
    }

    func trackEditorSection(_ update: @escaping (String) -> Void) -> some View {
        coordinateSpace(name: "editorScroll")
            .background(GeometryReader { geometry in
                Color.clear.preference(key: EditorPositions.self, value: .init(height: geometry.size.height))
            })
            .onPreferenceChange(EditorPositions.self) { positions in
                let sections = positions.sections.sorted { $0.value.minY < $1.value.minY }
                guard let current = sections.last(where: { $0.value.minY <= positions.height * 0.20 }) else { return }
                // A short final section can reach the bottom before its heading reaches the top.
                if let last = sections.last, last.value.maxY <= positions.height, current.value.minY < -32 {
                    update(last.key)
                } else {
                    update(current.key)
                }
            }
    }

    func editorInput(active: Bool = false, error: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        let edge = error ? Theme.danger : (active ? Theme.edgeStrong : Theme.strongBorder)
        return background(shape.fill(Theme.editorField))
            .overlay(shape.strokeBorder(edge, lineWidth: 1).allowsHitTesting(false))
            .shadow(color: active ? Theme.rim.opacity(0.07) : .clear, radius: 8)
    }
}

struct EditorHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .lumenHeadingTitle()
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.lumenSecondary)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }
}

struct EditorSectionTitle: View {
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Theme.hairline.frame(height: 1).accessibilityHidden(true)
        }
    }
}

/// Size short connection sheets to their fields. Keep the actions visible when space runs out.
struct ConnectionEditorFields<Content: View>: View {
    let error: String?
    @ViewBuilder let content: () -> Content
    @State private var height: CGFloat?
    @Namespace private var end

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16, content: content)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height = $0 }
                    .id(end)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealHeight: height, maxHeight: height)
            .onChange(of: error) {
                if error != nil { scroll.scrollTo(end, anchor: .bottom) }
            }
        }
    }
}

struct EditorSwatch: View {
    let tint: Color
    let selected: Bool
    var automatic = false

    var body: some View {
        Circle().fill(tint.opacity(0.83))
            .padding(4)
            .overlay {
                if automatic || selected {
                    Image(systemName: automatic ? "sparkles" : "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.backdrop)
                }
            }
            .overlay(Circle().strokeBorder(selected ? Theme.rim : .clear, lineWidth: 1.5))
            .frame(width: 26, height: 26)
            .contentShape(Circle())
    }
}
