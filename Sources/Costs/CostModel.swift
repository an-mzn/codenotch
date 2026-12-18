import Foundation
import SwiftUI
import Combine

/// The precise active allowance interval used by the compact card. A stale
/// reset date or a missing period length must not silently become "today".
struct CompactSpendPeriod: Hashable {
    let windowID: String
    let startsAt: Int
    let resetsAt: Int

    init?(window: LimitWindow?, now: Date = Date()) {
        guard let window, let reset = window.resetsAt, reset > now else { return nil }
        let duration = window.duration ?? {
            switch window.id {
            case "session": return CostWindow.session.duration
            case "weekly_all", "weekly", "secondary": return CostWindow.weekly.duration
            default: return nil
            }
        }()
        guard let duration, duration > 0, reset.addingTimeInterval(-duration) <= now else { return nil }
        self.windowID = window.id
        startsAt = Int(reset.addingTimeInterval(-duration).timeIntervalSince1970.rounded(.up))
        resetsAt = Int(reset.timeIntervalSince1970.rounded(.up))
    }

    var durationSeconds: Int { resetsAt - startsAt }

    func end(at now: Date = Date()) -> Int {
        min(resetsAt - 1, Int(now.timeIntervalSince1970))
    }
}

/// An observed dollar equivalent and a forecast of the remainder. The
/// historical median is weighted by recency and how much of a cycle was
/// actually consumed. The current cycle takes over as its sample grows.
struct CompactAllowanceEstimate: Equatable {
    let spentUSD: Double?
    let remainingUSD: Double?
    let historicalCycles: Int
    let priceCoverage: Double

    static func calculate(spend: CompactSpendBreakdown, fraction: Double?,
                          history: [HistoricalAllowanceCapacity], now: Int) -> CompactAllowanceEstimate {
        let spent = spend.reliableSpend ?? (spend.totalTokens == 0 && fraction == 0 ? 0 : nil)
        let comparable = history.filter { $0.usd.isFinite && $0.usd > 0 && $0.fraction >= 0.20 }
        let weighted = comparable.map { sample in
            (usd: sample.usd, weight: sample.fraction * pow(0.5, Double(max(0, now - sample.observedAt)) / (14 * 86_400)))
        }.sorted { $0.usd < $1.usd }
        let midpoint = weighted.reduce(0) { $0 + $1.weight } / 2
        var cumulative = 0.0
        let historical = weighted.first { sample in
            cumulative += sample.weight
            return cumulative >= midpoint
        }?.usd
        var remaining: Double?
        if let fraction, fraction.isFinite, (0...1).contains(fraction) {
            if fraction >= 1 {
                remaining = 0
            } else {
                let liveCapacity = fraction >= 0.03 && (spent ?? 0) > 0 ? spent.map { $0 / fraction } : nil
                let capacity: Double?
                if let historical, let liveCapacity {
                    let liveWeight = min(1, max(0, (fraction - 0.03) / 0.62))
                    capacity = historical * (1 - liveWeight) + liveCapacity * liveWeight
                } else {
                    capacity = liveCapacity ?? historical
                }
                remaining = capacity.map { max(0, $0 * (1 - fraction)) }
            }
        }
        return CompactAllowanceEstimate(spentUSD: spent, remainingUSD: remaining,
                                        historicalCycles: comparable.count, priceCoverage: spend.coverage)
    }
}

/// Drives the "what used it" section of the Claude card.
///
/// The limit itself only tells you how much is gone. This pairs each observed
/// increase with the local turns that happened in the same interval, so the card
/// can say *which project* spent it. Everything is computed locally from files
/// Claude Code already wrote; no extra requests, no accounts.
@MainActor
final class CostModel: ObservableObject {

    @Published private(set) var account: CostAccount

    enum State {
        case unavailable      // no transcripts on this machine — hide the section
        case waiting          // indexed, but no measurable consumption yet
        case ready
    }

    @Published private(set) var compactEstimate: CompactAllowanceEstimate?
    private var compactUsedFraction: Double?
    private var compactPlan = "unknown"
    @Published private(set) var compactSpendPeriod: CompactSpendPeriod?
    private var compactSpendGeneration = 0
    private var reloadGeneration = 0
    @Published private(set) var rows: [ProjectCost] = []
    /// What span `rows` covers, named the way the card's tab does. Set with
    /// `rows`, because `range` can change while a reload is still running.
    private(set) var rowsPeriod: String?
    /// Tokens per day and the summary the card's chart reads, from the
    /// transcripts; Codex brings its own from the server.
    @Published private(set) var tokenUsage: CodexTokenUsage?
    @Published private(set) var waterCalibration: WaterQueryCalibration?
    @Published private(set) var state: State = .unavailable
    /// False for plans with no rolling limits (credit-based seats): the session
    /// and week views need limit samples, so only month and all-time apply.
    @Published private(set) var quotaBacked = true
    /// The allowance the "week" tab measures: the weekly limit, or the credit
    /// cycle for credit-based seats.
    @Published private(set) var allowance: CostWindow = .weekly
    var creditBacked: Bool { allowance == .credits }

    @Published var isExpanded: Bool {
        didSet { UserDefaults.standard.set(isExpanded, forKey: Self.expandedKey) }
    }

    /// Which range the list is showing. Persisted, like the expanded state.
    @Published var range: CostRange {
        didSet {
            UserDefaults.standard.set(range.rawValue, forKey: Self.rangeKey)
            reload()
        }
    }

    private static let expandedKey = "costExpanded"
    private static let rangeKey = "costRange"
    private let store: CostStore?
    private let indexer: CostIndexer?

    init(account: CostAccount) {
        self.account = account
        isExpanded = UserDefaults.standard.bool(forKey: Self.expandedKey)
        let saved = CostRange(rawValue: UserDefaults.standard.string(forKey: Self.rangeKey) ?? "") ?? .session
        range = saved == .allTime ? .month : saved

        // One database and one transcript watcher per account; the default
        // account keeps the original file name so history carries over.
        // A test run is a running Codenotch (see `Runtime`), and left alone it
        // opened the real cost database and indexed the real transcripts: the
        // developer's own projects then turned up as cost rows in fixture
        // cards, so layout tests passed or failed by whose Mac ran them, and
        // the run wrote to that history (#553). Under test the database is a
        // throwaway one and nothing is indexed.
        let dir = Runtime.isUnderTest
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("codenotch-test-costs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Codenotch/costs", isDirectory: true)
        // The original single-account database keeps its name for the default
        // Claude login; every other account (Codex included) gets its own file.
        let dbName = "agentcost-\(account.id).sqlite"
        store = CostStore(url: dir.appendingPathComponent(dbName))
        indexer = Runtime.isUnderTest ? nil : store.flatMap {
            CostIndexer(store: $0, root: account.transcriptsRoot, format: account.provider == "codex" ? .codex : .claude)
        }

        guard let indexer else { return }
        state = .waiting
        indexer.onChange = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        indexer.start()
        reload()
    }

    /// Called when a usage reading changes, and at the pace of a usage poll
    /// while none does (see `CostReadingGate`). Samples the limit and attributes
    /// any increase.
    /// Codenotch's windows carry ids: "session"/"primary" are the rolling
    /// session, "weekly_all"/"secondary" the week, anything named credits the
    /// credit cap of a Business seat.
    func observe(_ snapshots: [ProviderSnapshot]) {
        guard let store, let snap = snapshots.first(where: { $0.id == account.id }) else { return }
        let plan = snap.plan ?? account.planTier ?? "unknown"
        let planKey = account.provider == "codex" ? CodexPlan.catalogKey(plan) : plan
        if let current = compactSpendPeriod {
            requestCompactSpend(for: snap.windows.first(where: { $0.id == current.windowID }), plan: planKey)
        } else if UserDefaults.standard.bool(forKey: "compactAIHover") {
            requestCompactSpend(for: snap.headline, plan: planKey)
        }
        let now = Date()
        let compactReadings: [(CompactSpendPeriod, Double)] = snap.status == .ok ? snap.windows.compactMap { window in
            guard let period = CompactSpendPeriod(window: window, now: now),
                  let fraction = window.usedFraction else { return nil }
            return (period, fraction)
        } : []
        let timestamp = Int(now.timeIntervalSince1970)
        if !compactReadings.isEmpty {
            Task.detached(priority: .utility) {
                for (period, fraction) in compactReadings {
                    store.recordCompactAllowance(period, plan: planKey, fraction: fraction, at: timestamp)
                }
                await MainActor.run { self.refreshCompactSpend() }
            }
        }
        let samples: [(window: CostWindow, pct: Double, resetsAt: Date?)] = snap.windows.compactMap { w in
            guard let f = w.usedFraction else { return nil }
            let window: CostWindow
            switch w.id {
            case "session", "primary": window = .session
            case "weekly_all", "weekly", "secondary": window = .weekly
            default:
                if w.id.lowercased().contains("credit") || w.label.lowercased().contains("credit") { window = .credits } else { return nil }
            }
            if window == .credits, let used = w.used, let remaining = w.remaining {
                CostAccountStore.shared.setCreditLimit(account.id, Double(used + remaining))
            }
            return (window, f * 100, w.resetsAt)
        }
        if samples.isEmpty {
            if quotaBacked { quotaBacked = false; if range.window != nil { range = .month } }
            return
        }
        if !quotaBacked { quotaBacked = true }
        let win: CostWindow = samples.contains { $0.window == .credits } ? .credits : .weekly
        if allowance != win { allowance = win; if range == .session && win == .credits { range = .weekly } }
        if account.provider == "codex", snap.status == .ok, let livePlan = snap.plan?.nonEmptyPlan {
            // The usage endpoint can reflect a plan change sooner than a
            // previously issued login token. Preserve the catalog identifier.
            CostAccountStore.shared.setPlan(account.id, tier: CodexPlan.catalogKey(livePlan))
        } else {
            CostAccountStore.shared.detectPlanIfDue(account.id)
        }

        Task.detached(priority: .utility) {
            for s in samples {
                store.recordSample(window: s.window, pct: s.pct, resetsAt: s.resetsAt)
            }
            await MainActor.run { self.reload() }
        }
    }

    func updateAccount(_ updated: CostAccount) {
        guard account != updated else { return }
        account = updated
        reload()
    }

    func reload() {
        guard let store else { return }
        reloadGeneration += 1
        let generation = reloadGeneration
        refreshCompactSpend()
        let range = (quotaBacked || self.range.window == nil) ? self.range : .month
        let pricer = PriceTable.shared.pricer
        let account = self.account
        let monthlyLocal = account.monthlyLocal(rate: pricer.rate)
        let quotaBacked = self.quotaBacked
        let allowance = self.allowance
        let period = range == .weekly && allowance == .credits ? L10n.t("This cycle") : range.title
        let creditPoint: Double? = (allowance == .credits && account.creditLimit != nil)
            ? account.creditLocal(rate: pricer.rate).map { $0 * account.creditLimit! / 100 } : nil
        Task.detached(priority: .utility) {
            // The "week" tab reads the account's allowance window (weekly limit or credit cycle).
            var fresh: [ProjectCost]
            if range == .weekly { fresh = store.currentPeriod(window: allowance) } else { fresh = store.rows(for: range) }
            // Money for the same interval, from the tokens of each project.
            let now = Int(Date().timeIntervalSince1970)
            let from: Int
            if range == .weekly { from = store.currentPeriodStart(window: allowance) }
            else if let w = range.window { from = store.currentPeriodStart(window: w) }
            else if let d = range.start { from = Int(d.timeIntervalSince1970) }
            else { from = 0 }
            let costs: [String: Double]
            switch account.billing {
            case .api:
                costs = store.projectCosts(from: from, to: now, pricer: pricer)
            case .subscription where quotaBacked && creditPoint != nil:
                // Credit-based seat: 1 % of the cycle's allowance = limit ÷ 100 credits.
                let pct = store.attributedPct(window: .credits, from: from, to: now)
                costs = pct.mapValues { creditPoint! * $0 }
            case .subscription where quotaBacked:
                // A week of the plan costs price ÷ 4.35; a project that consumed
                // 4 % of the weekly allowance spent 4 % of that.
                let weekly = monthlyLocal / CostEstimator.weeksPerMonth
                let pct = store.attributedWeeklyPct(from: from, to: now)
                costs = weekly > 0 ? pct.mapValues { weekly * $0 / 100 } : [:]
            case .subscription:
                // No rolling limit to anchor on: the plan is spread over the
                // month's tokens.
                let month = store.totalWeight(from: CostEstimator.monthStart(), to: now)
                let (byProject, _) = store.weightsPublic(from: from - 1, to: now)
                costs = (monthlyLocal > 0 && month > 0) ? byProject.mapValues { monthlyLocal * $0 / month } : [:]
            }
            // Inside the allowance window every row's share is already the
            // share of that window, so its money is that share of the plan:
            // the same number for every row, whether its share came from a
            // recorded jump or from the gap spread over the tokens.
            let perPoint: Double?
            switch account.billing {
            case .subscription where quotaBacked && creditPoint != nil && range == .weekly:
                perPoint = creditPoint
            case .subscription where quotaBacked && range == .weekly:
                let weekly = monthlyLocal / CostEstimator.weeksPerMonth
                perPoint = weekly > 0 ? weekly / 100 : nil
            default:
                perPoint = nil
            }
            for i in fresh.indices where !fresh[i].isUnexplained {
                fresh[i].cost = perPoint.map { $0 * fresh[i].pct } ?? costs[fresh[i].project]
            }
            let done = fresh.presentable()
            let usage = store.tokenUsage()
            let water = account.provider == "codex" && account.billing == .subscription ? store.waterQueryCalibration() : nil
            await MainActor.run {
                guard self.reloadGeneration == generation else { return }
                self.rowsPeriod = period
                self.rows = done
                self.state = done.isEmpty ? .waiting : .ready
                if self.tokenUsage != usage { self.tokenUsage = usage }
                if self.waterCalibration != water { self.waterCalibration = water }
            }
        }
    }

    func requestCompactSpend(for window: LimitWindow?, plan: String? = nil) {
        let period = CompactSpendPeriod(window: window)
        let fraction = window?.usedFraction
        let rawPlan = plan ?? account.planTier ?? "unknown"
        let key = account.provider == "codex" ? CodexPlan.catalogKey(rawPlan) : rawPlan
        guard compactSpendPeriod != period || compactUsedFraction != fraction || compactPlan != key else { return }
        let sameCycle: Bool
        if let old = compactSpendPeriod, let new = period {
            sameCycle = old.windowID == new.windowID && old.durationSeconds == new.durationSeconds
                && abs(old.resetsAt - new.resetsAt) <= CostStore.resetJitter
        } else {
            sameCycle = compactSpendPeriod == period
        }
        if !sameCycle || compactPlan != key { compactEstimate = nil }
        compactSpendPeriod = period
        compactUsedFraction = fraction
        compactPlan = key
        refreshCompactSpend()
    }

    private func refreshCompactSpend() {
        compactSpendGeneration += 1
        let generation = compactSpendGeneration
        guard let store, let period = compactSpendPeriod,
              period.resetsAt > Int(Date().timeIntervalSince1970) else { return }
        let pricer = Pricer(prices: PriceTable.shared.prices, rate: 1)
        let through = period.end()
        let fraction = compactUsedFraction
        let plan = compactPlan
        Task.detached(priority: .utility) {
            let spend = store.compactSpendBreakdown(from: period.startsAt, to: through, pricer: pricer)
            let history = store.compactHistoricalCapacities(for: period, plan: plan, now: through, pricer: pricer)
            let estimate = CompactAllowanceEstimate.calculate(spend: spend, fraction: fraction, history: history, now: through)
            await MainActor.run {
                guard self.compactSpendGeneration == generation, self.compactSpendPeriod == period else { return }
                if self.compactEstimate != estimate { self.compactEstimate = estimate }
            }
        }
    }

    var store_: CostStore? { store }

    /// Diagnostics line for the settings menu.
    func statsLine() -> String? {
        guard let store else { return nil }
        let st = store.stats()
        guard st.events > 0 || st.files > 0 else { return nil }
        if st.errors > 0 { return L10n.t("\(st.events) turns · \(st.files) files · \(st.errors) skipped") }
        return L10n.t("\(st.events) turns · \(st.files) files")
    }
}


/// One CostModel per account (Claude and Codex), created lazily and kept while the account exists.
@MainActor
enum CostModels {
    private static var byAccount: [String: CostModel] = [:]
    /// Fires whenever any model's rows or expansion change (panel re-measures).
    static let anyChange = PassthroughSubject<Void, Never>()
    private static var subs: [String: [AnyCancellable]] = [:]
    private static var priceUpdates: AnyCancellable?

    static var all: [CostModel] {
        CostAccountStore.shared.accounts.compactMap { model(for: $0.id) }
    }

    static func updateAccount(_ account: CostAccount) {
        byAccount[account.id]?.updateAccount(account)
    }

    static func model(for accountID: String) -> CostModel? {
        if let m = byAccount[accountID] { return m }
        guard let a = CostAccountStore.shared.account(accountID) else { return nil }
        let m = CostModel(account: a)
        byAccount[accountID] = m
        if priceUpdates == nil {
            priceUpdates = PriceTable.shared.$prices.dropFirst().receive(on: RunLoop.main).sink { _ in
                byAccount.values.forEach { $0.reload() }
            }
        }
        subs[accountID] = [
            m.$compactEstimate.dropFirst().sink { _ in anyChange.send() },
            m.$waterCalibration.dropFirst().sink { _ in anyChange.send() },
            m.$rows.dropFirst().sink { _ in anyChange.send() },
            m.$isExpanded.dropFirst().sink { _ in anyChange.send() },
        ]
        return m
    }
}
