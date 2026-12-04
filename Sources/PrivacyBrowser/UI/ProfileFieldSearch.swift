import SwiftUI

/// Only labels of fields actually present in the form enter the index. No
/// draft values are searched. A conditional field's parent can supply aliases
/// so finding a setting never changes a mode or enables a permission.
struct ProfileField: Hashable {
    let key: String
    let topic: ProfileEditorForm.Topic

    private var aliases: String? {
        switch key {
        case "editor.name": return "имя название name title"
        case "editor.avatar": return "иконка аватар цвет буквы icon avatar color initials"
        case "editor.tags": return "метки группы labels groups tags"
        case "editor.notes": return "комментарий описание memo description notes"
        case "editor.startURL": return "домашняя стартовая страница homepage home start url"
        case "editor.search": return "поиск поисковая система search engine"
        case "editor.ephemeral.title": return "одноразовый временный temporary disposable"
        case "editor.versions.title": return "откат восстановить версии restore previous settings"
        case "editor.proxy.connection": return "прокси подключение proxy vpn socks ipr icloud private relay частный узел"
        case "editor.webrtc": return "web rtc сетевое расширение network extension"
        case "editor.ua.useCustom": return "ua user agent юзер агент"
        case "editor.window.size": return "экран разрешение ширина высота screen resolution width height"
        case "editor.geo": return "карта gps координаты местоположение широта долгота map location latitude longitude"
        case "editor.locale": return "часовой пояс язык регион локаль timezone time zone language locale"
        case "editor.camera.mode", "editor.camera.plan.title": return "камера видео источник фильтры camera video source filters"
        case "editor.camera.filters": return "яркость контраст размытие brightness contrast blur"
        case "editor.local": return "локальная сеть local network lan"
        case "editor.cookies": return "куки cookies"
        case "editor.history.keep": return "срок хранения history retention"
        case "editor.history.record": return "история history"
        case "editor.passwords.autoFill": return L("editor.section.passwords")
        case "editor.sync.cookies": return L("editor.section.sync") + " облако cloud sync"
        default: return nil
        }
    }

    func command(available: [ProfileField], run: @escaping () -> Void) -> CommandPaletteView.Command {
        var terms = aliases
        if key == "editor.history.record", !available.contains(where: { $0.key == "editor.history.keep" }) {
            terms = "история срок хранения history retention"
        }
        return .init(id: key, title: L(key), detail: L(topic.titleKey), symbol: topic.symbol, aliases: terms, run: run)
    }
}

struct ProfileFields: PreferenceKey {
    static let defaultValue: [ProfileField] = []
    static func reduce(value: inout [ProfileField], nextValue: () -> [ProfileField]) {
        value.append(contentsOf: nextValue())
    }
}

private struct HighlightedField: EnvironmentKey {
    static let defaultValue: ProfileField? = nil
}

extension EnvironmentValues {
    var highlightedProfileField: ProfileField? {
        get { self[HighlightedField.self] }
        set { self[HighlightedField.self] = newValue }
    }
}

private struct SearchTarget: ViewModifier {
    let field: ProfileField
    @Environment(\.highlightedProfileField) private var highlighted

    func body(content: Content) -> some View {
        content
            .overlay {
                if highlighted == field {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.textSecondary, lineWidth: 1)
                        .padding(-5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        #if DEBUG
                        .background(SettingsFlowCheck.mark(.foundField(field.key)))
                        #endif
                }
            }
            .background(Color.clear.preference(key: ProfileFields.self, value: [field]))
            .id(field)
    }
}

extension View {
    func profileField(_ key: String, _ topic: ProfileEditorForm.Topic) -> some View {
        modifier(SearchTarget(field: ProfileField(key: key, topic: topic)))
    }
}
