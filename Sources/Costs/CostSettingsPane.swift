import SwiftUI

/// Settings › Costs: how each login is paid, the plan detected for it, and
/// the market data the money is worked out from.
struct CostSettingsPane: View {
    @ObservedObject var accounts: CostAccountStore = .shared
    @ObservedObject var prices: PriceTable = .shared
    @ObservedObject var catalog: PlanCatalog = .shared

    private var currencyName: String { Locale.current.localizedString(forCurrencyCode: prices.currency) ?? prices.currency }

    var body: some View {
        Form {
            ForEach(accounts.accounts) { account in
                Section(account.name) {
                    CostAccountRows(account: account)
                }
            }

            Section(L10n.t("How the money is worked out")) {
                Text(L10n.t("Detected from each login once a day. Monthly price is used to estimate each project’s share of your subscription. A week costs the monthly price ÷ 4.35. Amounts in \(currencyName), your Mac's currency. Enter your actual invoice amount (with or without the currency symbol) to override the list price. Local checkout and app-store prices can differ. Clear the field to restore the catalog price."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.t("Market data")) {
                LabeledContent(L10n.t("Exchange rate")) {
                    Text(prices.rateKnown ? L10n.t("1 USD = \(MoneyFormat.string(prices.rate, currency: prices.currency))") : L10n.t("Not fetched yet"))
                        .foregroundStyle(.secondary)
                }
                LabeledContent(L10n.t("Per-token prices")) {
                    Text(L10n.t("\(prices.prices.count) models")).foregroundStyle(.secondary)
                }
                LabeledContent(L10n.t("OpenAI prices")) {
                    Text(prices.officialPricesUpdatedAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
                         ?? L10n.t("Bundled rates"))
                        .foregroundStyle(.secondary)
                }
                LabeledContent(L10n.t("Plan catalog")) {
                    HStack(spacing: 8) {
                        Text(L10n.t("\(catalog.plans.count) plans")).foregroundStyle(.secondary)
                        Button(L10n.t("Open catalog")) { NSWorkspace.shared.activateFileViewerSelecting([PlanCatalog.fileURL]) }
                    }
                }
                Button(L10n.t("Refresh now")) { prices.refreshIfDue(force: true); catalog.refreshIfDue(force: true) }
                Text(L10n.t("Exchange rates and API prices refresh daily from public sources, including OpenAI’s official pricing. Subscription list prices come from the bundled catalog and editable plans.json. Currency conversions are estimates; billing amounts are set by the provider."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Button(L10n.t("Open Activity…")) { Costs.showActivity() }
                Text(L10n.t("Day, week and month per login: sessions per project with what each cost."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

/// One login's billing: how it is paid, what it costs, and the plan detected.
private struct CostAccountRows: View {
    let account: CostAccount
    @ObservedObject private var accounts = CostAccountStore.shared
    @ObservedObject private var prices = PriceTable.shared
    @ObservedObject private var catalog = PlanCatalog.shared

    var body: some View {
        let auto = account.monthlyLocal(rate: prices.rate)
        Picker(L10n.t("Billing"), selection: Binding(get: { account.billing }, set: { accounts.setBilling(account.id, $0) })) {
            ForEach(CostAccount.Billing.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)

        if account.billing == .subscription {
            LabeledContent(L10n.t("Monthly price")) {
                MonthlyPriceField(amount: account.monthlyPrice,
                                  catalogPrice: auto > 0 ? auto : nil,
                                  currency: prices.currency) { amount in
                    accounts.setMonthlyPrice(account.id, amount)
                }
            }
            LabeledContent(L10n.t("Plan")) {
                Text(planDetail).foregroundStyle(.secondary)
            }
        }
    }

    private var planDetail: String {
        guard let tier = account.planTier else { return L10n.t("Plan not detected yet") }
        let name = catalog.name(for: tier)
        if account.monthlyPrice > 0 {
            return L10n.t("\(name) · \(MoneyFormat.monthly(account.monthlyPrice, currency: prices.currency))/month (entered)")
        }
        if let quote = catalog.quote(for: tier, currency: prices.currency, rate: prices.rate) {
            let amount = MoneyFormat.monthly(quote.amount, currency: prices.currency)
            return quote.convertedFromUSD
                ? L10n.t("\(name) · \(amount)/month (converted from USD)")
                : L10n.t("\(name) · \(amount)/month (catalog)")
        }
        return L10n.t("\(name) · price unknown, set it here")
    }
}


/// A currency entry stays editable as text while focused, so a leading symbol
/// and partially typed decimals work just as they do in an invoice.
private struct MonthlyPriceField: View {
    let amount: Double
    let catalogPrice: Double?
    let currency: String
    let onCommit: (Double) -> Void

    @State private var text: String
    @State private var invalid = false
    @FocusState private var focused: Bool

    init(amount: Double, catalogPrice: Double?, currency: String, onCommit: @escaping (Double) -> Void) {
        self.amount = amount
        self.catalogPrice = catalogPrice
        self.currency = currency
        self.onCommit = onCommit
        _text = State(initialValue: amount > 0 ? MoneyFormat.monthly(amount, currency: currency) : "")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            TextField("", text: $text,
                      prompt: Text(catalogPrice.map { MoneyFormat.monthly($0, currency: currency) } ?? "—"))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .frame(width: 120)
                .accessibilityLabel(L10n.t("Monthly price"))
                .onSubmit { commit() }
                .onChange(of: focused) { wasFocused, isFocused in
                    if wasFocused && !isFocused { commit() }
                }
                .onChange(of: text) { invalid = false }
                .onChange(of: amount) { _, updated in
                    if !focused { text = updated > 0 ? MoneyFormat.monthly(updated, currency: currency) : "" }
                }
            if invalid {
                Text(L10n.t("Enter a valid \(currency) amount"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func commit() {
        guard let price = MoneyFormat.parseMonthly(text, currency: currency) else {
            invalid = true
            return
        }
        text = price > 0 ? MoneyFormat.monthly(price, currency: currency) : ""
        invalid = false
        if price != amount { onCommit(price) }
    }
}
