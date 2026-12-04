import BrowserCore
import SwiftUI

/// A profile as the Proxies section names it: enough for its glyph and its name.
struct ProxyProfileReference: Identifiable {
    let id: UUID
    let name: String
    var avatar: ProfileAvatarStyle?
    /// Where the profile was last seen to come out (ISO 3166-1 alpha-2), when known: a proxy
    /// offered in this one's place is first of all one of that country.
    var countryCode: String?
}

/// The inspector at the right of the Proxies section (the design's proxy inspector): the selected
/// proxy's last check, step by step, with what to do about it, what it is, and the profiles that
/// use it. 320 pt, over the light at 80 %, as the profiles' inspector.
struct ProxyInspectorView: View {
    let entry: ProxyListEntry
    /// Being checked now.
    var checking = false
    /// The profiles that use it (`ProxyList.identity`).
    var profiles: [ProxyProfileReference] = []
    /// Its IP is being changed now, and how the last change since unlock went.
    var changingIP = false
    var lastIPChange: ProxyListModel.IPChangeReport?
    /// Nil: it has no IP-change link (or the list cannot be written).
    var changeIP: (() -> Void)?
    var check: () -> Void = {}
    /// Nil while the list cannot be written.
    var edit: (() -> Void)?
    var assign: () -> Void = {}
    /// Other proxies for the profiles that use this one (`ProxyListPanel.replace`); nil while no
    /// profile uses it.
    var replace: (() -> Void)?

    var body: some View {
        let report = ProxyReport(proxy: entry.proxy, check: entry.lastCheck, checking: checking)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                head(report)
                if entry.lastCheck == nil, !checking {
                    section(L("inspector.proxy.steps")) {
                        Text(entry.kindKnown ? L("proxies.report.unchecked") : L("proxies.type.unknown.help"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if !report.steps.isEmpty {
                    section(L("inspector.proxy.steps")) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(report.steps.enumerated()), id: \.element.id) { index, step in
                                ProxyStepTimelineRow(step: step, isLast: index == report.steps.count - 1)
                            }
                        }
                        Text(L("inspector.proxy.throughItself"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 10)
                    }
                }
                if report.explanation != nil || report.advice != nil {
                    advice(report)
                }
                if let note = report.kindNote {
                    Label(note, systemImage: "info.circle")
                        .font(.lumenSecondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                }
                section(nil) {
                    fact(L("proxies.column.type"), entry.kindKnown ? entry.kindName : L("proxies.type.unknown"))
                    fact(L("inspector.exit"), exitText)
                    fact(L("inspector.exitIP"), entry.lastCheck?.isAlive == true ? (entry.lastCheck?.exitIP ?? "—") : "—", // l10n: not text
                         mono: true)
                    if let latency = entry.lastCheck?.proxyTimingMilliseconds {
                        fact(L("inspector.latency"), String(format: L("proxies.latency"), latency))
                            .help(L("proxies.timing.help"))
                    } else if entry.lastCheck?.isAlive == true && entry.proxy.localRelay == nil {
                        fact(L("inspector.latency"), L("proxies.tcp.recheck"))
                    }
                    if let check = entry.lastCheck, check.isAlive, let duration = check.latencyMilliseconds {
                        fact(check.diagnosis?.medianLatency == nil ? L("connection.response") : L("proxies.step.latency"),
                             String(format: L("proxies.latency"), duration))
                    }
                    if let check = entry.lastCheck, check.udpLabel != nil {
                        fact(L("inspector.udp"), ProxyUDPText.help(check))
                    }
                    fact(L("inspector.proxy.origin"), entry.originLine)
                    if entry.changeIPURL != nil {
                        fact(L("proxies.ipChange.fact"), L(entry.changesIPOnLaunch ? "proxies.ipChange.fact.onLaunch" : "proxies.ipChange.fact.byHand"))
                    }
                }
                section(L("inspector.proxy.profiles")) {
                    if profiles.isEmpty {
                        Text(L("inspector.proxy.noProfiles"))
                            .font(.lumenSecondary)
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(profiles) { profile in
                            HStack(spacing: 10) {
                                ProfileAvatar(name: profile.name, id: profile.id, size: 22, style: profile.avatar)
                                Text(profile.name)
                                    .font(.lumenBody)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    Button(L("proxies.menu.assign"), action: assign)
                        .buttonStyle(.lumenGhost)
                        .padding(.top, 6)
                        .padding(.leading, -11)
                    if let replace {
                        // A proxy that does not answer, with profiles on it: the way out is here.
                        Button(L("proxies.menu.replace"), action: replace)
                            .buttonStyle(LumenButtonStyle(kind: entry.lastCheck?.isAlive == false ? .secondary : .ghost))
                            .padding(.top, entry.lastCheck?.isAlive == false ? 6 : 0)
                            .padding(.leading, entry.lastCheck?.isAlive == false ? 0 : -11)
                            .help(L("proxies.menu.replace.help"))
                    }
                }
            }
        }
        .scrollIndicators(.automatic)
    }

    /// "Changing IP…", or how the last change went: the new IP, or what the provider said.
    @ViewBuilder private var ipChangeLine: some View {
        if changingIP {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(L("proxies.ipChange.changing"))
            }
            .font(.lumenSecondary)
            .foregroundStyle(Theme.textSecondary)
        } else if let change = lastIPChange {
            Group {
                if change.accepted {
                    if let after = change.after {
                        if let before = change.before, before != after {
                            Text(String(format: L("proxies.ipChange.changed"), before, after, change.at.shownRelative))
                        } else if change.before == after {
                            Text(String(format: L("proxies.ipChange.same"), after, change.at.shownRelative))
                                .foregroundStyle(Theme.warning)
                        } else {
                            Text(String(format: L("proxies.ipChange.changedTo"), after, change.at.shownRelative))
                        }
                    } else {
                        Text(String(format: L("proxies.ipChange.noAnswerYet"), change.at.shownRelative))
                            .foregroundStyle(Theme.warning)
                    }
                } else {
                    Text(String(format: L("proxies.ipChange.refused"), change.reason.isEmpty ? L("proxies.ipChange.noReason") : change.reason))
                        .foregroundStyle(Theme.danger)
                }
            }
            .font(.lumenSecondary)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    private func head(_ report: ProxyReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(entry.displayName)
                .lumenHeadingTitle()
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if !entry.label.isEmpty {
                Text(entry.address)
                    .font(.lumenMono)
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .padding(.top, 6)
            }
            HStack(spacing: 6) {
                if checking {
                    ProgressView().controlSize(.mini)
                }
                Text(report.state.shortText)
                    .foregroundStyle(report.state.isWorking ? Theme.textPrimary : report.state.color)
                if let checked = entry.lastCheck?.checkedAt, !checking {
                    Text(verbatim: "·").foregroundStyle(Theme.textTertiary)
                    Text(String(format: L("proxies.report.checkedAt"), checked.shownRelative))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .font(.lumenSecondary)
            .lineLimit(1)
            .padding(.top, 10)
            HStack(spacing: 8) {
                Button(L("proxies.menu.check"), action: check)
                    .buttonStyle(.lumenSecondary)
                    .disabled(checking || changingIP)
                if let changeIP {
                    Button(L("proxies.ipChange.action"), action: changeIP)
                        .buttonStyle(.lumenSecondary)
                        .disabled(changingIP || checking)
                }
                if let edit {
                    Button(L("proxies.edit"), action: edit)
                        .buttonStyle(.lumenGhost)
                }
            }
            .padding(.top, 14)
            if changeIP != nil {
                ipChangeLine
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 20)
    }

    /// Where it exits, as its last check found: the country and the city.
    private var exitText: String {
        guard let check = entry.lastCheck, check.isAlive, let code = check.countryCode else { return "—" } // l10n: not text
        guard let city = check.city, !city.isEmpty else { return CountryNames.name(for: code) }
        return CountryNames.name(for: code) + " · " + city // l10n: not text
    }

    /// What happened and what to do, in the state's colour (the design's advice box).
    private func advice(_ report: ProxyReport) -> some View {
        let danger = report.state.color == Theme.danger
        return VStack(alignment: .leading, spacing: 6) {
            if let explanation = report.explanation {
                Text(explanation)
                    .font(.lumenBody)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let advice = report.advice {
                Text(L("proxies.report.advice"))
                    .font(.lumenLabel)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.top, 6)
                Text(advice)
                    .font(.lumenSecondary)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(danger ? Theme.dangerTint : Theme.warningTint))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(danger ? Theme.dangerLine : Theme.warningLine, lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.bottom, 18)
        .accessibilityElement(children: .combine)
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Text(title).lumenCaps().accessibilityAddTraits(.isHeader).padding(.bottom, 8)
            }
            content()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private func fact(_ key: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key)
                .font(.lumenBody)
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 104, alignment: .leading)
            Text(value)
                .font(mono ? Font.lumenMono : Font.lumenBody)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// One step of a check on a line that joins the steps (the design's `step`): a ring with a check,
/// a cross or a dash — never told apart by the colour alone — its name, and what was found.
private struct ProxyStepTimelineRow: View {
    let step: ProxyReport.Step
    let isLast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                ZStack {
                    Circle().strokeBorder(ringColor, lineWidth: 1)
                    Image(systemName: symbol)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(symbolColor)
                }
                .frame(width: 16, height: 16)
                if !isLast {
                    Rectangle().fill(Theme.divider).frame(width: 1).frame(maxHeight: .infinity)
                }
            }
            .frame(width: 16)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.lumenLabel)
                    .foregroundStyle(step.outcome == .notReached ? Theme.textTertiary : Theme.textPrimary)
                Text(step.outcome == .notReached ? L("proxies.step.notReached") : step.detail)
                    .font(.lumenSecondary)
                    .foregroundStyle(step.outcome == .failed ? Theme.danger : Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.bottom, isLast ? 0 : 12)
        }
        // The line runs the row's whole height, to the next step's ring.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch step.outcome {
        case .passed: return "checkmark"
        case .failed: return "xmark"
        case .skipped: return "arrow.turn.down.right"
        case .notReached: return "minus"
        }
    }

    private var ringColor: Color {
        switch step.outcome {
        case .passed: return Theme.textSecondary
        case .failed: return Theme.danger
        case .skipped, .notReached: return Theme.divider
        }
    }

    private var symbolColor: Color {
        switch step.outcome {
        case .passed: return Theme.textPrimary
        case .failed: return Theme.danger
        case .skipped, .notReached: return Theme.textTertiary
        }
    }
}

/// Several proxies selected: how many, and what can be done with them all.
struct ProxySelectionInspectorView: View {
    let count: Int
    var checking = false
    let check: () -> Void
    let assign: () -> Void
    let delete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(format: L("inspector.selected"), count))
                .lumenHeadingTitle()
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 8) {
                Button(L("proxies.check.selected"), action: check)
                    .buttonStyle(LumenButtonStyle(kind: .secondary, fullWidth: true))
                    .disabled(checking)
                Button(L("proxies.menu.assign"), action: assign)
                    .buttonStyle(LumenButtonStyle(kind: .ghost, fullWidth: true))
                Button(L("proxies.menu.delete"), role: .destructive, action: delete)
                    .buttonStyle(LumenButtonStyle(kind: .destructive, fullWidth: true))
                    #if DEBUG
                    .background(SettingsFlowCheck.mark(.removeSelectedProxies, action: delete))
                    #endif
            }
            .padding(.top, 18)
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
