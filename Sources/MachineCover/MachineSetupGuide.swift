import AppKit
import SwiftUI

/// The first boot of the base Mac. The app supplies its language; the helper and the
/// app's previews render the same continuous, independently scrollable panel.
public struct MachineSetupGuide: View {
    public static let width: CGFloat = 320
    public static func texts(localize: (String) -> String) -> [String: String] {
        let keys = ["title", "intro", "start", "startBody", "account", "accountBody", "fileVault",
                    "fileVaultBody", "later", "skip", "encryption", "tools", "toolsBody", "finder", "finish", "terminal", "after", "afterBody"]
        return Dictionary(uniqueKeysWithValues: keys.map { ("guide." + $0, localize("vm.guide." + $0)) })
    }

    public init(texts: [String: String]) { self.texts = texts }
    private let texts: [String: String]
    private let secondary = MachineTitleBar.secondary
    // The VM helper lives beside the app executable and shares the app’s signed resources.
    private static let icon: NSImage? = Bundle.main.executableURL.flatMap {
        NSImage(contentsOf: $0.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/AppIcon.icns"))
    }
    private func word(_ key: String) -> String { texts["guide." + key] ?? "" }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    if let icon = Self.icon {
                        Image(nsImage: icon).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
                    }
                    Text(verbatim: word("title"))
                        .font(.system(size: 23, weight: .semibold)).tracking(-0.7)
                        .accessibilityAddTraits(.isHeader)
                }
                paragraph("intro").padding(.top, 6).padding(.bottom, 22)
                step(1, "start") { paragraph("startBody") }
                step(2, "account") {
                    HStack(spacing: 8) {
                        Text(verbatim: word("later"))
                        Image(systemName: "arrow.right").foregroundStyle(secondary).imageScale(.small)
                        Text(verbatim: word("skip"))
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MachineTitleBar.primary)
                    .guideIllustration()
                    paragraph("accountBody")
                }
                step(3, "fileVault") {
                    HStack(spacing: 9) {
                        Image(systemName: "square").foregroundStyle(secondary)
                        Text(verbatim: word("encryption"))
                            .font(.system(size: 13))
                    }
                    .guideIllustration()
                    paragraph("fileVaultBody")
                }
                step(4, "tools") {
                    paragraph("toolsBody")
                    finder.padding(.vertical, 4)
                    paragraph("finish")
                    paragraph("terminal").padding(.top, 5)
                    Text(verbatim: #"sh "/Volumes/My Shared Files/install.sh""#)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                Divider().padding(.bottom, 12)
                Text(verbatim: word("after"))
                    .font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                paragraph("afterBody").padding(.top, 6)
            }
            .padding(.horizontal, 20).padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(MachineTitleBar.primary)
        .background(MachineTitleBar.background)
        .overlay(alignment: .trailing) { Rectangle().fill(.white.opacity(0.1)).frame(width: 1) }
        .environment(\.colorScheme, .dark)
    }

    private func paragraph(_ key: String) -> some View {
        Text(verbatim: word(key)).font(.system(size: 13)).foregroundStyle(secondary)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private func step<Content: View>(_ number: Int, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Rectangle().fill(.white.opacity(0.1)).frame(height: 1).padding(.bottom, 4)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: String(number))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(secondary)
                Text(verbatim: word(title)).font(.system(size: 15, weight: .semibold))
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            content()
        }.padding(.bottom, 17)
    }

    private var finder: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(word("finder"), systemImage: "sidebar.left")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(secondary)
                .padding(.horizontal, 10).frame(height: 26)
            Divider()
            VStack(alignment: .leading, spacing: 3) {
                Label { Text(verbatim: "My Shared Files") } icon: { Image(systemName: "externaldrive") }
                Label { Text(verbatim: "Install Lumen Tools") } icon: { Image(systemName: "terminal") }
                    .padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 23, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.09))).padding(.leading, 13)
            }
            .font(.system(size: 12)).padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .accessibilityHidden(true)
    }
}


private extension View {
    /// A static excerpt of a guest setting. The action takes place in the guest to its right.
    func guideIllustration() -> some View {
        self.padding(.horizontal, 11).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.11), lineWidth: 1))
            .accessibilityElement(children: .combine)
    }
}
