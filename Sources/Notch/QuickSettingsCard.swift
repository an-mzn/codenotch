import SwiftUI

/// A small, staged editor for the preferences that are useful at the edge.
/// The full settings window remains the route to every advanced control.
struct QuickSettingsCard: View {
    static let size = CGSize(width: 310, height: 350)

    @ObservedObject var preferences: Preferences
    let snapshots: [ProviderSnapshot]
    let onClose: () -> Void
    let onSave: ((Draft) -> Void)?
    let onAdvanced: () -> Void
    @State private var tab: Tab = .sidebar
    @State private var hoveredTab: Tab?
    @State private var draft: Draft
    @State private var costsRevision = 0
    @ObservedObject private var prices = PriceTable.shared

    enum Tab: String, CaseIterable {
        case sidebar = "Sidebar"
        case costs = "Token costs"
    }

    enum Reading: String, CaseIterable {
        case used = "Used %"
        case left = "Left %"
        case hidden = "Hidden"
    }

    @MainActor
    struct Draft {
        var visibility: NotchVisibility
        var reading: Reading
        var size: NotchSize
        var customSize: Bool
        var compactHover: Bool
        var launchAtLogin: Bool

        init(_ preferences: Preferences) {
            visibility = preferences.notchVisibility
            reading = preferences.showsNotchReadings
                ? (preferences.showsRemainingInNotch ? .left : .used) : .hidden
            size = preferences.notchSize
            customSize = preferences.usesCustomNotchScale
            compactHover = preferences.compactAIHover
            launchAtLogin = preferences.launchAtLogin
        }

        func apply(to preferences: Preferences) {
            if preferences.notchVisibility != visibility { preferences.notchVisibility = visibility }
            if preferences.showsNotchReadings != (reading != .hidden) {
                preferences.showsNotchReadings = reading != .hidden
            }
            if reading != .hidden, preferences.showsRemainingInNotch != (reading == .left) {
                preferences.showsRemainingInNotch = reading == .left
            }
            if !customSize {
                if preferences.notchSize != size { preferences.notchSize = size }
                if preferences.usesCustomNotchScale { preferences.usesCustomNotchScale = false }
            }
            if preferences.compactAIHover != compactHover { preferences.compactAIHover = compactHover }
            if preferences.launchAtLogin != launchAtLogin { preferences.launchAtLogin = launchAtLogin }
        }
    }

    init(preferences: Preferences, snapshots: [ProviderSnapshot],
         onClose: @escaping () -> Void, onSave: ((Draft) -> Void)? = nil,
         onAdvanced: @escaping () -> Void, initialTab: Tab = .sidebar) {
        self.preferences = preferences
        self.snapshots = snapshots
        self.onClose = onClose
        self.onSave = onSave
        self.onAdvanced = onAdvanced
        _draft = State(initialValue: Draft(preferences))
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        let _ = costsRevision
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                ForEach(Tab.allCases, id: \.self) { option in
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { tab = option }
                    } label: {
                        Text(L10n.t("\(option.rawValue)"))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity((hoveredTab ?? tab) == option ? 1 : 0.48))
                            .animation(.easeInOut(duration: 0.16), value: hoveredTab)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == option ? .isSelected : [])
                    .onHover { hovering in
                        if hovering { hoveredTab = option }
                        else if hoveredTab == option { hoveredTab = nil }
                    }
                }
                Spacer()
                QuickSettingsHover { hovering in
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(hovering ? 1 : 0.75))
                            .frame(width: 24, height: 24)
                            .background(.white.opacity(hovering ? 0.21 : 0.1), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("Close"))
                }
            }

            if tab == .sidebar {
                sidebar
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ViewThatFits(in: .vertical) {
                    tokenCosts.fixedSize(horizontal: false, vertical: true)
                    ScrollView { tokenCosts }.scrollIndicators(.hidden)
                }
            }
            Spacer(minLength: 0)

            HStack {
                QuickSettingsHover { hovering in
                    Button(action: onAdvanced) {
                        HStack(spacing: 5) {
                            Text(L10n.t("Advanced"))
                            Image(systemName: "arrow.up.right").font(.system(size: 9))
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(hovering ? 1 : 0.75))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            QuickSettingsHover { hovering in
                Button {
                    if let onSave {
                        onSave(draft)
                    } else {
                        onClose()
                        draft.apply(to: preferences)
                    }
                } label: {
                    Text(L10n.t("Save changes"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(.white.opacity(hovering ? 0.86 : 1), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onExitCommand(perform: onClose)
        .onReceive(CostModels.anyChange.receive(on: RunLoop.main)) { costsRevision += 1 }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 9) {
            segment(L10n.t("Show on the rings"), options: Reading.allCases, selected: draft.reading,
                    title: { L10n.t("\($0.rawValue)") }, choose: { draft.reading = $0 })
            segment(L10n.t("Visibility"), options: [NotchVisibility.alwaysShow, .onHover, .edgeHover],
                    selected: draft.visibility, title: {
                        switch $0 {
                        case .alwaysShow: return L10n.t("Always")
                        case .onHover: return L10n.t("Hover")
                        default: return L10n.t("Edge")
                        }
                    }, choose: { draft.visibility = $0 })
            segment(L10n.t("Notch size"), options: NotchSize.allCases,
                    selected: draft.customSize ? nil : draft.size, title: { $0.title },
                    choose: { draft.size = $0; draft.customSize = false })
            toggle(L10n.t("Compact hover"), value: $draft.compactHover)
            toggle(L10n.t("Launch at login"), value: $draft.launchAtLogin)
        }
    }

    private func segment<Option: Hashable>(_ label: String, options: [Option], selected: Option?,
                                             title: @escaping (Option) -> String, choose: @escaping (Option) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.66))
            HStack(spacing: 2) {
                ForEach(options, id: \.self) { option in
                    QuickSettingsHover { hovering in
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) { choose(option) }
                        } label: {
                            Text(title(option))
                                .font(.system(size: 11, weight: selected == option ? .medium : .regular))
                                .foregroundStyle(.white.opacity(selected == option || hovering ? 1 : 0.66))
                                .frame(maxWidth: .infinity)
                                .frame(height: 24)
                                .background(.white.opacity(selected == option ? (hovering ? 0.25 : 0.19) : (hovering ? 0.09 : 0)),
                                            in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected == option ? .isSelected : [])
                    }
                }
            }
            .padding(3)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func toggle(_ title: String, value: Binding<Bool>) -> some View {
        QuickSettingsHover { hovering in
            Button {
                withAnimation(.easeInOut(duration: 0.14)) { value.wrappedValue.toggle() }
            } label: {
                HStack {
                    Text(title).font(.system(size: 11))
                        .foregroundStyle(.white.opacity(hovering ? 1 : 0.83))
                    Spacer()
                    Capsule()
                        .fill(.white.opacity(value.wrappedValue ? (hovering ? 0.42 : 0.33) : (hovering ? 0.21 : 0.12)))
                        .frame(width: 30, height: 17)
                        .overlay(alignment: value.wrappedValue ? .trailing : .leading) {
                            Circle()
                                .fill(.white.opacity(value.wrappedValue || hovering ? 1 : 0.65))
                                .frame(width: 13, height: 13)
                                .padding(2)
                        }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(value.wrappedValue ? L10n.t("On") : L10n.t("Off"))
        }
    }

    private var tokenCosts: some View {
        let accounts = snapshots.filter { $0.kind == .usage && $0.id != TasksProvider.providerID }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(L10n.t("Account")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("Used")).frame(width: 36, alignment: .trailing)
                Text(L10n.t("Spent")).frame(width: 64, alignment: .trailing)
                Text(L10n.t("Left")).frame(width: 64, alignment: .trailing)
            }
            .font(.system(size: 10))
            .foregroundStyle(.white.opacity(0.6))
            ForEach(accounts, id: \.id) { account in
                let values = CompactAIHoverCard.dollarValues(for: account)
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        ProviderGlyphView(glyph: account.glyph, customIconFilename: account.customIconFilename, size: 13)
                            .frame(width: 13, height: 13)
                        Text(account.displayName)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(account.headline?.usedFraction.map { "\(Percent.text(for: $0))%" } ?? "—")
                        .frame(width: 36, alignment: .trailing)
                    Text(values.spent).frame(width: 64, alignment: .trailing)
                    Text(values.left).frame(width: 64, alignment: .trailing)
                }
                .font(.system(size: 11))
                .monospacedDigit()
            }
            if accounts.isEmpty {
                Text(L10n.t("No usage data available")).font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
            }
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            if !accounts.isEmpty {
                let amounts = accounts.map(CompactAIHoverCard.dollarAmounts(for:))
                let spent = amounts.compactMap(\.spent)
                let left = amounts.compactMap(\.left)
                let totalSpent = spent.reduce(0, +)
                let totalLeft = left.reduce(0, +)
                let allKnown = spent.count == accounts.count && left.count == accounts.count
                let funded = totalSpent + totalLeft
                HStack(spacing: 6) {
                    Text(L10n.t("Total")).frame(maxWidth: .infinity, alignment: .leading)
                    Text(allKnown && funded > 0 ? "\(Percent.text(for: totalSpent / funded))%" : "—")
                        .frame(width: 36, alignment: .trailing)
                    Text(spent.count == accounts.count ? MoneyFormat.usd(spent.reduce(0, +)) : "—")
                        .frame(width: 64, alignment: .trailing)
                    Text(left.count == accounts.count ? MoneyFormat.usd(left.reduce(0, +)) : "—")
                        .frame(width: 64, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
            }
            Text(L10n.t("API-equivalent USD estimates at Standard rates. Left adapts to recent allowance cycles."))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.55))
        }
        .task(id: accounts.map(\.id)) {
            for account in accounts {
                CostModels.model(for: account.id)?.requestCompactSpend(for: account.headline, plan: account.plan)
            }
        }
    }
}


/// Hover feedback changes the control's existing paint and lettering so the
/// settings surface never grows outlines or detached selection indicators.
private struct QuickSettingsHover<Content: View>: View {
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: (Bool) -> Content

    var body: some View {
        content(hovering)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: hovering)
            .onHover { hovering = $0 }
    }
}
