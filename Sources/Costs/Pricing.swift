import Foundation
import Combine

/// USD per million tokens for a model family (matched by prefix, longest wins).
struct ModelPrice: Codable, Identifiable, Equatable {
    var id: String { model }
    var model: String
    var input: Double
    var output: Double
    var cacheRead: Double
    var cacheWrite: Double
}

/// Editable price list and exchange rate. Costs are estimates: the CLIs bill
/// through a subscription, this is what the same tokens would cost on the API.
@MainActor
final class PriceTable: ObservableObject {
    static let shared = PriceTable()

    @Published var prices: [ModelPrice] { didSet { save() } }
    @Published var rate: Double { didSet { save() } }          // 1 USD = `rate` in the Mac's currency; 0 = not known yet
    var rateKnown: Bool { rate > 0 }
    @Published private(set) var usdRates: [String: Double] = ["USD": 1] {
        didSet { save() }
    }

    func dollars(_ amount: Double, currency: String) -> Double? {
        let code = currency.uppercased()
        if code == "USD" { return amount }
        let exchangeRate = usdRates[code] ?? (code == self.currency ? rate : 0)
        return exchangeRate > 0 ? amount / exchangeRate : nil
    }
    @Published var pricesUpdatedAt: Date? { didSet { save() } }
    @Published var rateUpdatedAt: Date? { didSet { save() } }
    @Published var lastError: String?

    /// The Mac's own currency (System Settings → Language & Region).
    var currency: String { Locale.current.currency?.identifier ?? "USD" }

    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Codenotch/costs/prices.json")
    }()

    /// Fallback prices from the bundle (Resources/prices-default.json); replaced
    /// by OpenRouter's list on the first daily refresh.
    static let defaults: [ModelPrice] = {
        guard let url = Bundle.main.url(forResource: "prices-default", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["prices"] as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard let m = d["model"] as? String else { return nil }
            return ModelPrice(model: m, input: d["input"] as? Double ?? 0, output: d["output"] as? Double ?? 0,
                              cacheRead: d["cacheRead"] as? Double ?? 0, cacheWrite: d["cacheWrite"] as? Double ?? 0)
        }
    }()

    private var loading = true
    private init() {
        prices = Self.defaults
        rate = 0                                   // unknown until fetched (USD needs none)
        if Locale.current.currency?.identifier == "USD" { rate = 1 }
        if let data = try? Data(contentsOf: Self.fileURL),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let list = root["prices"] as? [[String: Any]] {
                let decoded = list.compactMap { d -> ModelPrice? in
                    guard let m = d["model"] as? String else { return nil }
                    return ModelPrice(model: m, input: d["input"] as? Double ?? 0, output: d["output"] as? Double ?? 0,
                                      cacheRead: d["cacheRead"] as? Double ?? 0, cacheWrite: d["cacheWrite"] as? Double ?? 0)
                }
                if !decoded.isEmpty { prices = decoded }
            }
            if let r = root["rate"] as? Double { rate = r }
            if let rates = root["usdRates"] as? [String: Double] {
                usdRates = rates.filter { $0.value.isFinite && $0.value > 0 }
                usdRates["USD"] = 1
            }
            if let t = root["pricesUpdatedAt"] as? Double { pricesUpdatedAt = Date(timeIntervalSince1970: t) }
            if let t = root["rateUpdatedAt"] as? Double { rateUpdatedAt = Date(timeIntervalSince1970: t) }
        }
        loading = false
        refreshIfDue()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshIfDue() }
        }
    }

    // MARK: Daily refresh from public sources (no keys)

    static let modelsURL = URL(string: "https://openrouter.ai/api/v1/models")!
    static let fxURL = URL(string: "https://open.er-api.com/v6/latest/USD")!

    func refreshIfDue(force: Bool = false) {
        let day: TimeInterval = 24 * 3600
        let needPrices = force || (pricesUpdatedAt.map { Date().timeIntervalSince($0) > day } ?? true)
        let compactNeedsRates = UserDefaults.standard.bool(forKey: "compactAIHover") && usdRates.count <= 1
        let needRate = force || compactNeedsRates || (rateUpdatedAt.map { Date().timeIntervalSince($0) > day } ?? true)
        guard needPrices || needRate else { return }
        let currency = self.currency
        let needsForeignRates = UserDefaults.standard.bool(forKey: "compactAIHover")
        Task.detached(priority: .utility) {
            var newPrices: [ModelPrice]?
            var newRate: Double?
            var newRates: [String: Double]?
            var failure: String?
            if needPrices {
                do {
                    let (data, _) = try await URLSession.shared.data(from: Self.modelsURL)
                    newPrices = Self.parseOpenRouter(data)
                } catch { failure = "OpenRouter: \(error.localizedDescription)" }
            }
            if needRate {
                if currency == "USD" && !needsForeignRates { newRate = 1 } else {
                    do {
                        let (data, _) = try await URLSession.shared.data(from: Self.fxURL)
                        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                           let rates = root["rates"] as? [String: Double] {
                            newRates = rates.filter { $0.value.isFinite && $0.value > 0 }
                            newRate = currency == "USD" ? 1 : rates[currency]
                        }
                    } catch { failure = "FX: \(error.localizedDescription)" }
                }
            }
            let p = newPrices, r = newRate, rates = newRates, e = failure
            await MainActor.run {
                if let p, !p.isEmpty { self.merge(p); self.pricesUpdatedAt = Date() }
                if let rates, !rates.isEmpty {
                    self.usdRates = rates
                    self.usdRates["USD"] = 1
                }
                if let r { self.rate = r; self.rateUpdatedAt = Date() }
                self.lastError = e
            }
        }
    }

    /// OpenRouter lists prices per token; keep the vendor models we care about
    /// as USD per million, keyed the way the CLIs name them.
    nonisolated static func parseOpenRouter(_ data: Data) -> [ModelPrice] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return [] }
        var out: [ModelPrice] = []
        for m in list {
            guard let id = m["id"] as? String, !id.contains(":"),
                  id.hasPrefix("anthropic/") || id.hasPrefix("openai/"),
                  let pr = m["pricing"] as? [String: Any] else { continue }
            func num(_ k: String) -> Double { Double((pr[k] as? String) ?? "") ?? 0 }
            // "anthropic/claude-fable-5.1" → "claude-fable-5-1" (Claude Code's spelling)
            let name = id.split(separator: "/").last.map(String.init)!.replacingOccurrences(of: ".", with: "-")
            out.append(ModelPrice(model: name, input: num("prompt") * 1e6, output: num("completion") * 1e6,
                                  cacheRead: num("input_cache_read") * 1e6, cacheWrite: num("input_cache_write") * 1e6))
        }
        return out
    }

    private func merge(_ fetched: [ModelPrice]) {
        var byModel = Dictionary(uniqueKeysWithValues: prices.map { ($0.model, $0) })
        for p in fetched where p.input > 0 || p.output > 0 { byModel[p.model] = p }
        prices = byModel.values.sorted { $0.model < $1.model }
    }

    private func save() {
        guard !loading else { return }
        var root: [String: Any] = [
            "rate": rate,
            "usdRates": usdRates,
            "prices": prices.map { ["model": $0.model, "input": $0.input, "output": $0.output,
                                    "cacheRead": $0.cacheRead, "cacheWrite": $0.cacheWrite] },
        ]
        if let t = pricesUpdatedAt { root["pricesUpdatedAt"] = t.timeIntervalSince1970 }
        if let t = rateUpdatedAt { root["rateUpdatedAt"] = t.timeIntervalSince1970 }
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    func price(for model: String) -> ModelPrice? {
        prices.filter { model.hasPrefix($0.model) }.max { $0.model.count < $1.model.count }
    }

    /// Cost in USD for one turn's tokens; nil when the model has no price.
    func usd(model: String, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double? {
        guard let p = price(for: model) else { return nil }
        return (Double(input) * p.input + Double(output) * p.output
                + Double(cacheRead) * p.cacheRead + Double(cacheWrite) * p.cacheWrite) / 1_000_000
    }

    /// A snapshot usable off the main thread.
    var pricer: Pricer { Pricer(prices: prices, rate: rate) }
}

struct Pricer: Sendable {
    let prices: [ModelPrice]
    let rate: Double
    func local(model: String, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double? {
        guard let p = prices.filter({ model.hasPrefix($0.model) }).max(by: { $0.model.count < $1.model.count }) else { return nil }
        guard rate > 0 else { return nil }
        let usd = (Double(input) * p.input + Double(output) * p.output
                   + Double(cacheRead) * p.cacheRead + Double(cacheWrite) * p.cacheWrite) / 1_000_000
        return usd * rate
    }
}

enum MoneyFormat {
    static func string(_ amount: Double, currency: String) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = currency
        f.maximumFractionDigits = amount < 10 ? 2 : 0
        f.locale = L10n.locale
        return f.string(from: NSNumber(value: amount)) ?? String(format: "%.2f %@", amount, currency)
    }
    /// Monthly subscription prices retain the pennies on a provider invoice.
    static func monthly(_ amount: Double, currency: String, locale: Locale = .current) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        formatter.minimumFractionDigits = amount == amount.rounded() ? 0 : 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: amount)) ?? "\(amount) \(currency)"
    }

    /// Accept a plain number or a price bearing the current currency symbol
    /// or ISO code. Clearing the field returns to the catalog price.
    static func parseMonthly(_ text: String, currency: String, locale: Locale = .current) -> Double? {
        let whitespace = CharacterSet.whitespacesAndNewlines
        var input = text.trimmingCharacters(in: whitespace)
        if input.isEmpty { return 0 }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        let affixes = [formatter.currencySymbol ?? "", currency].filter { !$0.isEmpty }
        for affix in affixes {
            if input.lowercased().hasPrefix(affix.lowercased()) {
                input = String(input.dropFirst(affix.count)).trimmingCharacters(in: whitespace)
                break
            }
            if input.lowercased().hasSuffix(affix.lowercased()) {
                input = String(input.dropLast(affix.count)).trimmingCharacters(in: whitespace)
                break
            }
        }
        let decimal = formatter.currencyDecimalSeparator ?? formatter.decimalSeparator ?? "."
        let group = formatter.currencyGroupingSeparator ?? formatter.groupingSeparator ?? ","
        let parts = input.components(separatedBy: decimal)
        guard parts.count <= 2 else { return nil }
        let whole = parts[0]
        if !group.isEmpty && whole.contains(group) {
            let groups = whole.components(separatedBy: group)
            guard let first = groups.first, (1...3).contains(first.count),
                  groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let digits = whole.replacingOccurrences(of: group, with: "")
        let fraction = parts.count == 2 ? parts[1] : ""
        guard !digits.isEmpty || !fraction.isEmpty,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              fraction.count <= 2,
              fraction.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Double((digits.isEmpty ? "0" : digits) + (parts.count == 2 ? "." + fraction : "")),
              value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Compact figures always use the US dollar symbol.
    static func usd(_ amount: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = amount < 10 ? 2 : 0
        formatter.maximumFractionDigits = amount < 10 ? 2 : 0
        return formatter.string(from: NSNumber(value: amount)) ?? "—"
    }

    static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0fk", Double(n) / 1_000) }
        return "\(n)"
    }
}


/// Turns token weights into money for one account, off the main thread.
///   subscription: monthly price × (weight of the work / weight of the whole
///                 month for that account)
///   api:          the price table, converted at the USD rate
struct CostEstimator: Sendable {
    static let weeksPerMonth = 365.25 / 12 / 7   // 4.35

    let billing: CostAccount.Billing
    let monthlyPrice: Double
    /// Credit-based seat: money per 1 % of the allowance (limit × price ÷ 100); nil otherwise.
    var creditPointValue: Double? = nil
    /// Weekly limit periods with, for each, how much of the allowance was used
    /// and the total token weight of the account's turns inside it.
    let periods: [(start: Int, end: Int, usedPct: Double, weight: Double)]
    var monthWeight: Double = 0
    let pricer: Pricer

    /// Money for one session: the week's spend (weekly price × share of the
    /// allowance used) split across that week's turns by token weight.
    func cost(at ts: Int, weight: Double, model: String, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double? {
        switch billing {
        case .subscription:
            if let pointValue = creditPointValue {
                guard let p = periods.first(where: { ts >= $0.start && ts < $0.end }) ?? periods.last, p.weight > 0 else { return nil }
                return pointValue * p.usedPct * weight / p.weight
            }
            guard monthlyPrice > 0 else { return nil }
            if let p = periods.first(where: { ts >= $0.start && ts < $0.end }) ?? periods.last, p.weight > 0 {
                let weekSpend = monthlyPrice / Self.weeksPerMonth * p.usedPct / 100
                return weekSpend * weight / p.weight
            }
            // No limit periods (credit-based plan): spread the month's price over the month's tokens.
            guard monthWeight > 0 else { return nil }
            return monthlyPrice * weight / monthWeight
        case .api:
            return pricer.local(model: model, input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        }
    }

    static func weight(input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double {
        Double(input) + Double(output) * CostStore.kOutput
            + Double(cacheRead) * CostStore.kCacheRead + Double(cacheWrite) * CostStore.kCacheWrite
    }

    static func monthStart() -> Int {
        let cal = Calendar.current
        return Int(cal.date(from: cal.dateComponents([.year, .month], from: Date()))!.timeIntervalSince1970)
    }
}


/// Subscription plans and their list prices, from a JSON catalog the user can
/// edit (Application Support/Codenotch/costs/plans.json, seeded from the bundle) or point
/// at a URL that is re-read once a day. Nothing about plans lives in code.
@MainActor
final class PlanCatalog: ObservableObject {
    static let shared = PlanCatalog()

    struct Plan: Equatable { var name: String; var prices: [String: Double]; var creditUSD: Double? }

    struct Quote: Equatable {
        let amount: Double
        let convertedFromUSD: Bool
    }

    private static let bundledPlans: [String: Plan] = {
        guard let url = Bundle.main.url(forResource: "plans", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return decode(data) ?? [:]
    }()
    @Published private(set) var plans: [String: Plan] = [:]
    @Published private(set) var updatedAt: Date?

    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Codenotch/costs/plans.json")
    }()
    static let remoteKey = "plansURL"
    var remoteURL: String {
        get { UserDefaults.standard.string(forKey: Self.remoteKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.remoteKey); objectWillChange.send(); refreshIfDue(force: true) }
    }

    private init() {
        if !FileManager.default.fileExists(atPath: Self.fileURL.path),
           let bundled = Bundle.main.url(forResource: "plans", withExtension: "json") {
            try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: bundled, to: Self.fileURL)
        }
        load()
        refreshIfDue()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshIfDue() }
        }
    }

    private func load() {
        plans = Self.bundledPlans
        guard let data = try? Data(contentsOf: Self.fileURL) else { return }
        apply(data)
        updatedAt = (try? FileManager.default.attributesOfItem(atPath: Self.fileURL.path))?[.modificationDate] as? Date
    }

    private func apply(_ data: Data) {
        guard let local = Self.decode(data) else { return }
        plans = Self.merged(bundled: Self.bundledPlans, local: local)
    }

    static func decode(_ data: Data) -> [String: Plan]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["plans"] as? [String: [String: Any]] else { return nil }
        var out: [String: Plan] = [:]
        for (tier, d) in list {
            let prices = (d["prices"] as? [String: Any])?.compactMapValues { ($0 as? Double) ?? ($0 as? Int).map(Double.init) } ?? [:]
            out[CodexPlan.catalogKey(tier)] = Plan(name: d["name"] as? String ?? tier,
                                                  prices: prices.filter { $0.value.isFinite && $0.value >= 0 },
                                                  creditUSD: (d["credit_usd"] as? Double) ?? (d["credit_usd"] as? Int).map(Double.init))
        }
        return out
    }

    /// Existing installations may have an older editable catalog on disk.
    /// Add new plans and currency entries while retaining user overrides.
    static func merged(bundled: [String: Plan], local: [String: Plan]) -> [String: Plan] {
        var result = bundled
        for (tier, plan) in local {
            var combined = result[tier] ?? plan
            combined.name = CodexPlan.marketedName(tier) ?? plan.name
            combined.prices.merge(plan.prices) { _, override in override }
            combined.creditUSD = plan.creditUSD ?? combined.creditUSD
            result[tier] = combined
        }
        return result
    }

    /// Re-read a remote catalog at most once a day, when one is configured.
    func refreshIfDue(force: Bool = false) {
        guard let url = URL(string: remoteURL), !remoteURL.isEmpty else { return }
        if !force, let at = updatedAt, Date().timeIntervalSince(at) < 24 * 3600 { return }
        Task.detached(priority: .utility) {
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            await MainActor.run {
                self.apply(data)
                try? data.write(to: Self.fileURL, options: .atomic)
                self.updatedAt = Date()
            }
        }
    }

    func name(for tier: String) -> String {
        CodexPlan.marketedName(tier) ?? plans[CodexPlan.catalogKey(tier)]?.name
            ?? tier.replacingOccurrences(of: "default_claude_", with: "").replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// Prefer an explicitly listed local price to a currency conversion.
    func quote(for tier: String, currency: String, rate: Double) -> Quote? {
        Self.quote(for: tier, currency: currency, rate: rate, plans: plans)
    }

    static func quote(for tier: String, currency: String, rate: Double, plans: [String: Plan]) -> Quote? {
        guard let plan = plans[CodexPlan.catalogKey(tier)] else { return nil }
        if let local = plan.prices[currency] { return Quote(amount: local, convertedFromUSD: false) }
        if let usd = plan.prices["USD"], rate > 0 { return Quote(amount: usd * rate, convertedFromUSD: true) }
        return nil
    }

    func monthly(for tier: String, currency: String, rate: Double) -> Double? {
        quote(for: tier, currency: currency, rate: rate)?.amount
    }

    func usd(for tier: String) -> Double? { plans[CodexPlan.catalogKey(tier)]?.prices["USD"] }
    func creditUSD(for tier: String) -> Double? { plans[CodexPlan.catalogKey(tier)]?.creditUSD }
}
