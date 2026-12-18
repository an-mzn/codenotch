import XCTest
@testable import Codenotch

/// The cost layer's seams into the app: the hover card reserves room for
/// the project rows, a credit-based Codex seat gets a Credits window, and the
/// money math anchors on the allowance rather than on token prices.
final class CostTests: XCTestCase {
    /// A Business seat reports no rolling windows; the spend control is its ring.
    func testCreditSeatGetsACreditsWindow() throws {
        let json = """
        {"plan_type":"business","rate_limit":null,"additional_rate_limits":null,"code_review_rate_limit":null,
         "spend_control":{"reached":false,"individual_limit":{"unit":"credit","limit":"2500","used":"310.13",
         "used_percent":12,"reset_at":1789430400}}}
        """
        let windows = try CodexUsage.windows(from: Data(json.utf8), now: Date(timeIntervalSince1970: 1_789_000_000))
        let credits = try XCTUnwrap(windows.first { $0.id == "credits" })
        XCTAssertEqual(credits.usedFraction ?? 0, 0.12, accuracy: 0.0001)
        XCTAssertEqual(credits.used, 310)
        XCTAssertEqual(credits.remaining, 2190)
        XCTAssertEqual(credits.resetsAt, Date(timeIntervalSince1970: 1_789_430_400))
    }

    /// Cost rows on the card add exactly what the section draws.
    func testCardHeightGrowsWithCostRows() {
        let base = NotchLayout.cardHeight(windowCount: 2)
        let withRows = NotchLayout.cardHeight(windowCount: 2, costRows: 3)
        let expected = NotchLayout.blockSpacing + NotchLayout.cardBodyLineHeight
            + 3 * (NotchLayout.cardBodyLineHeight + NotchLayout.sessionRowGap)
        XCTAssertEqual(withRows - base, expected, accuracy: 0.01)
        XCTAssertEqual(NotchLayout.cardHeight(windowCount: 2, costRows: 0), base)
    }

    /// Money for subscription work is the weekly share of the plan; a credit
    /// seat prices credits; an API account prices tokens.
    func testCostEstimatorModes() {
        let pricer = Pricer(prices: [ModelPrice(model: "claude-opus-5", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)], rate: 5)
        let period = (start: 0, end: 7 * 86_400, usedPct: 40.0, weight: 100.0)
        let plan = CostEstimator(billing: .subscription, monthlyPrice: 435, periods: [period], pricer: pricer)
        // Week = 435 ÷ 4.35 = 100; 40 % used = 40; this session was half the week's weight → 20.
        XCTAssertEqual(plan.cost(at: 10, weight: 50, model: "claude-opus-5", input: 0, output: 0, cacheRead: 0, cacheWrite: 0) ?? 0, 20, accuracy: 0.01)
        let credits = CostEstimator(billing: .subscription, monthlyPrice: 0, creditPointValue: 25, periods: [period], pricer: pricer)
        // 40 % of the cycle's credits × 25 per point = 1000; half the weight → 500.
        XCTAssertEqual(credits.cost(at: 10, weight: 50, model: "x", input: 0, output: 0, cacheRead: 0, cacheWrite: 0) ?? 0, 500, accuracy: 0.01)
        let api = CostEstimator(billing: .api, monthlyPrice: 0, periods: [], pricer: pricer)
        // 1M input at $5 + 1M output at $25 = $30 × rate 5 = 150.
        XCTAssertEqual(api.cost(at: 10, weight: 1, model: "claude-opus-5", input: 1_000_000, output: 1_000_000, cacheRead: 0, cacheWrite: 0) ?? 0, 150, accuracy: 0.01)
    }

    func testLifetimeWaterEstimateUsesMeanOnsiteWaterPerRootInteraction() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try XCTUnwrap(CostStore(url: folder.appendingPathComponent("water.sqlite")))
        let events = (0..<20).map { index in
            UsageEvent(ts: index + 1, sessionId: "fixture-session", dedupeKey: "fixture-\(index)",
                       project: "/fixture", cwd: "/fixture", branch: nil, model: "gpt-6.2-sol",
                       input: 4_000, output: 500, cacheRead: 500, cacheWrite: 0, ccVersion: nil,
                       rootTurnID: "root-\(index / 2)")
        }
        store.commit(events: events, path: "/fixture/rollout.jsonl", inode: 1, size: 1, offset: 1, mtime: 0)
        let calibration = try XCTUnwrap(store.waterQueryCalibration())
        XCTAssertEqual(calibration.tokens, 100_000)
        XCTAssertEqual(calibration.rootTurns, 10)
        let litres = try XCTUnwrap(calibration.lifetimeLitres(for: 1_000_000))
        XCTAssertEqual(litres, 0.097, accuracy: 0.00001)
        XCTAssertEqual(WaterQueryCalibration.format(litres, locale: Locale(identifier: "en_GB")), "97 mL")
        XCTAssertNil(WaterQueryCalibration(tokens: 1000, rootTurns: 2).lifetimeLitres(for: 1_000_000))
        XCTAssertEqual(WaterQueryCalibration.format(nil), "—")
        XCTAssertEqual(WaterQueryCalibration.formatWaterAndEnergy(litres, locale: Locale(identifier: "en_GB")), "97 mL / 290 Wh")
        XCTAssertEqual(WaterQueryCalibration.formatWaterAndEnergy(7.5, locale: Locale(identifier: "en_GB")), "7.5 L / 22 kWh")
        XCTAssertEqual(WaterQueryCalibration.formatWaterAndEnergy(nil), "—")
        let base = NotchLayout.cardHeight(windowCount: 2, hasTokenUsage: true)
        let water = NotchLayout.cardHeight(windowCount: 2, hasTokenUsage: true, hasLifetimeWater: true)
        XCTAssertEqual(water - base, NotchLayout.codexWaterMetricHeight, accuracy: 0.001)
    }

    func testOfficialModelPricingTakesPriorityAndMatchesDottedNames() throws {
        let document = """
        ### Standard pricing data
        | Model | Short input | Short output | Cached | Write | Write 12h | Long input | Long output | Long cached | Long write | Long write 12h |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
        | gpt-6.2-sol | $2 | $10 | $0.10 | $2.50 | $5 | $4 | $15 | $0.20 | $5 | $10 |
        | gpt-6.1-terra | $1 | $5 | $0.05 | $1.25 | $2.50 | $2 | $7.50 | $0.10 | $2.50 | $5 |
        | gpt-6-luna | $0.10 | $0.50 | $0.01 | $0.125 | $0.25 | $0.20 | $0.75 | $0.02 | $0.25 | $0.50 |
        ### Fast pricing data
        | gpt-6.2-sol | $4 | $20 | $0.20 | $5 | $10 | $8 | $30 | $0.40 | $10 | $20 |
        """
        let official = PriceTable.parseOpenAIStandard(Data(document.utf8))
        XCTAssertEqual(official.count, 3)
        let router = ModelPrice(model: "gpt-6-2-sol", input: 10, output: 50, cacheRead: 1, cacheWrite: 12.5, source: "openrouter")
        let generic = ModelPrice(model: "gpt-6", input: 10, output: 50, cacheRead: 1, cacheWrite: 12.5)
        let prices = PriceTable.merged(official, with: [router, generic])
        let price = try XCTUnwrap(ModelPrice.matching("gpt-6.2-sol", in: prices))
        XCTAssertEqual(price.input, 2)
        XCTAssertEqual(price.cacheRead, 0.1)
        XCTAssertEqual(price.longContext?.output, 15)
        XCTAssertEqual(ModelPrice.matching("gpt-6.2-sol-2026-12-01", in: prices), price)
        XCTAssertNil(ModelPrice.matching("gpt-6.9-unknown", in: prices))
    }

    func testCompactSpendPricesEachRequestContextAndReportsCoverage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try XCTUnwrap(CostStore(url: folder.appendingPathComponent("events.sqlite")))
        let price = ModelPrice(model: "gpt-6.2-sol", input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5,
                               longContext: .init(input: 4, output: 15, cacheRead: 0.2, cacheWrite: 5))
        let pricer = Pricer(prices: [price], rate: 1)
        let events = [150_000, 150_000, 300_000].enumerated().map { index, input in
            UsageEvent(ts: index + 1, sessionId: "s", dedupeKey: "r:\(index)", project: "/fixture", cwd: "/fixture",
                       branch: nil, model: "gpt-6.2-sol", input: input, output: 1_000,
                       cacheRead: 10_000, cacheWrite: 0, ccVersion: nil)
        }
        store.commit(events: events, path: "/fixture/session.jsonl", inode: 1, size: 1, offset: 1, mtime: 0)
        let result = store.compactSpendBreakdown(from: 0, to: 5, pricer: pricer)
        XCTAssertEqual(result.coverage, 1)
        XCTAssertEqual(try XCTUnwrap(result.reliableSpend), 1.839, accuracy: 0.001)
        var unpriced = events[0]
        unpriced.dedupeKey = "unpriced"
        unpriced.model = "gpt-6.9-unknown"
        store.commit(events: [unpriced], path: "/fixture/other.jsonl", inode: 2, size: 1, offset: 1, mtime: 0)
        XCTAssertNil(store.compactSpendBreakdown(from: 0, to: 5, pricer: pricer).reliableSpend)
    }

    func testRollingAllowanceLearnsComparableCompletedCycles() throws {
        let now = 5_000_000
        let week = 7 * 86_400
        let currentStart = now - 2 * 86_400
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try XCTUnwrap(CostStore(url: folder.appendingPathComponent("history.sqlite")))
        func period(start: Int) throws -> CompactSpendPeriod {
            try XCTUnwrap(CompactSpendPeriod(
                window: LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.6,
                    resetsAt: Date(timeIntervalSince1970: Double(start + week)), duration: Double(week)),
                now: Date(timeIntervalSince1970: Double(start + 10))))
        }
        let p = try period(start: currentStart - week)
        let earlier = try period(start: currentStart - 2 * week)
        for historical in [p, earlier] {
            store.recordCompactAllowance(historical, plan: "prolite", fraction: 0.02, at: historical.startsAt + 60)
            store.recordCompactAllowance(historical, plan: "prolite", fraction: 0.60, at: historical.resetsAt - 60)
        }
        store.recordCompactAllowance(p, plan: "pro", fraction: 0.70, at: p.resetsAt - 60)
        let events = [p, earlier].enumerated().map { index, historical in
            UsageEvent(ts: historical.startsAt + 120, sessionId: "s", dedupeKey: "history-\(index)",
                       project: "/fixture", cwd: "/fixture", branch: nil, model: "test-model",
                       input: 600_000_000, output: 0, cacheRead: 0, cacheWrite: 0, ccVersion: nil)
        }
        store.commit(events: events, path: "/fixture/history.jsonl", inode: 1, size: 1, offset: 1, mtime: 0)
        let pricer = Pricer(prices: [.init(model: "test-model", input: 1, output: 0, cacheRead: 0, cacheWrite: 0)], rate: 1)
        let active = try period(start: currentStart)
        let history = store.compactHistoricalCapacities(for: active, plan: "prolite", now: now, pricer: pricer)
        XCTAssertEqual(history.count, 2)
        XCTAssertTrue(history.allSatisfy { abs($0.usd - 1000) < 0.01 })
        let fresh = CompactAllowanceEstimate.calculate(spend: .init(), fraction: 0, history: history, now: now)
        XCTAssertEqual(fresh.spentUSD, 0)
        XCTAssertEqual(fresh.remainingUSD, 1000)
        let early = CompactAllowanceEstimate.calculate(spend: .init(usd: 150, pricedTokens: 100, totalTokens: 100),
                                                      fraction: 0.1, history: history, now: now)
        XCTAssertEqual(early.spentUSD, 150)
        XCTAssertGreaterThan(try XCTUnwrap(early.remainingUSD), 900)
        XCTAssertLessThan(try XCTUnwrap(early.remainingUSD), 1350)
        let late = CompactAllowanceEstimate.calculate(spend: .init(usd: 480, pricedTokens: 100, totalTokens: 100),
                                                     fraction: 0.8, history: history, now: now)
        XCTAssertEqual(try XCTUnwrap(late.remainingUSD), 120, accuracy: 0.001)
        XCTAssertEqual(CompactAllowanceEstimate.calculate(spend: .init(), fraction: 1, history: history, now: now).remainingUSD, 0)
    }

    func testMonthlyPriceAcceptsCurrencySymbolsAndPreservesPence() {
        let uk = Locale(identifier: "en_GB")
        XCTAssertEqual(MoneyFormat.parseMonthly("£89", currency: "GBP", locale: uk), 89)
        XCTAssertEqual(MoneyFormat.parseMonthly("89.50", currency: "GBP", locale: uk), 89.5)
        XCTAssertEqual(MoneyFormat.parseMonthly("GBP 1,234.56", currency: "GBP", locale: uk), 1234.56)
        XCTAssertEqual(MoneyFormat.parseMonthly("19.99 £", currency: "GBP", locale: uk), 19.99)
        XCTAssertEqual(MoneyFormat.parseMonthly("", currency: "GBP", locale: uk), 0)
        XCTAssertNil(MoneyFormat.parseMonthly("$89", currency: "GBP", locale: uk))
        XCTAssertNil(MoneyFormat.parseMonthly("£89oops", currency: "GBP", locale: uk))
        XCTAssertNil(MoneyFormat.parseMonthly("£-89", currency: "GBP", locale: uk))
        XCTAssertNil(MoneyFormat.parseMonthly("£1,2", currency: "GBP", locale: uk))
        XCTAssertEqual(MoneyFormat.monthly(19.99, currency: "GBP", locale: uk), "£19.99")
        XCTAssertEqual(MoneyFormat.monthly(89, currency: "GBP", locale: uk), "£89")
    }

    @MainActor
    func testPlanCatalogAddsCurrentUKPricesToAnExistingCatalog() throws {
        let bundleURL = try XCTUnwrap(Bundle.main.url(forResource: "plans", withExtension: "json"))
        let bundled = try XCTUnwrap(PlanCatalog.decode(Data(contentsOf: bundleURL)))
        let old = try XCTUnwrap(PlanCatalog.decode(Data("""
        {"plans":{"plus":{"name":"Plus","prices":{"USD":20}},
                  "pro":{"name":"Pro","prices":{"USD":200}},
                  "custom":{"name":"Custom","prices":{"GBP":42}}}}
        """.utf8)))
        let plans = PlanCatalog.merged(bundled: bundled, local: old)
        XCTAssertEqual(CodexPlan.displayName("prolite"), "Pro 100")
        XCTAssertEqual(CodexPlan.displayName("pro"), "Pro 200")
        XCTAssertEqual(CodexPlan.displayName("pro_500"), "Pro 500")
        XCTAssertEqual(plans["pro"]?.name, "Pro 200")
        XCTAssertEqual(PlanCatalog.quote(for: "Pro 100", currency: "GBP", rate: 0.78, plans: plans),
                       .init(amount: 89, convertedFromUSD: false))
        XCTAssertEqual(PlanCatalog.quote(for: "plus", currency: "GBP", rate: 0.78, plans: plans),
                       .init(amount: 20, convertedFromUSD: false))
        XCTAssertEqual(PlanCatalog.quote(for: "pro200", currency: "GBP", rate: 0.78, plans: plans),
                       .init(amount: 200, convertedFromUSD: false))
        XCTAssertEqual(PlanCatalog.quote(for: "pro500", currency: "EUR", rate: 0.9, plans: plans),
                       .init(amount: 450, convertedFromUSD: true))
        XCTAssertEqual(plans["custom"]?.prices["GBP"], 42)

        let custom = try XCTUnwrap(PlanCatalog.decode(Data("""
        {"plans":{"pro100":{"name":"Pro 100","prices":{"GBP":88.90}}}}
        """.utf8)))
        let overridden = PlanCatalog.merged(bundled: plans, local: custom)
        XCTAssertEqual(PlanCatalog.quote(for: "prolite", currency: "GBP", rate: 0.78, plans: overridden)?.amount, 88.90)
    }

    @MainActor
    func testCostModelUsesUpdatedBillingAccount() {
        let account = CostAccount(id: "fixture-cost", provider: "codex", name: "Fixture",
                                  configDirectory: FileManager.default.temporaryDirectory)
        let model = CostModel(account: account)
        var updated = account
        updated.monthlyPrice = 89.50
        updated.planTier = "prolite"
        model.updateAccount(updated)
        XCTAssertEqual(model.account.monthlyPrice, 89.50)
        XCTAssertEqual(model.account.planName, "Pro 100")
        XCTAssertEqual(model.account.monthlyLocal(rate: 0.78), 89.50)
    }

    func testCompactSpendUsesTheReportedResetWindowInDollars() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let reset = now.addingTimeInterval(3 * 86400)
        let weekly = LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.5,
                                 resetsAt: reset, duration: 7 * 86400)
        let monthly = LimitWindow(id: "primary", label: "Monthly", usedFraction: 0.5,
                                  resetsAt: reset, duration: 30 * 86400)
        let week = try XCTUnwrap(CompactSpendPeriod(window: weekly, now: now))
        let month = try XCTUnwrap(CompactSpendPeriod(window: monthly, now: now))
        XCTAssertEqual(week.startsAt, Int(reset.timeIntervalSince1970) - 7 * 86400)
        XCTAssertEqual(month.startsAt, Int(reset.timeIntervalSince1970) - 30 * 86400)
        XCTAssertNil(CompactSpendPeriod(window: weekly, now: reset))
        XCTAssertNil(CompactSpendPeriod(window: LimitWindow(id: "unknown", label: "Unknown", usedFraction: 0.5, resetsAt: reset), now: now))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try XCTUnwrap(CostStore(url: folder.appendingPathComponent("spend.sqlite")))
        let start = week.startsAt
        let events = [start - 1, start, start + 100, Int(now.timeIntervalSince1970) + 1].enumerated().map { index, ts in
            UsageEvent(ts: ts, sessionId: "s", dedupeKey: "r:\(index)", project: "/p", cwd: "/p",
                       branch: nil, model: "test-model", input: 1_000_000, output: 0,
                       cacheRead: 0, cacheWrite: 0, ccVersion: nil)
        }
        store.commit(events: events, path: "/p/session.jsonl", inode: 1, size: 1, offset: 1, mtime: 0)
        let usd = Pricer(prices: [ModelPrice(model: "test-model", input: 2, output: 0,
                                             cacheRead: 0, cacheWrite: 0)], rate: 1)
        XCTAssertEqual(try XCTUnwrap(store.compactSpend(from: week.startsAt, to: week.end(at: now), pricer: usd)), 4, accuracy: 0.001)
        XCTAssertEqual(MoneyFormat.usd(4.25), "$4.25")
    }

    /// The card's range follows the account's allowance, never "all time".
    @MainActor func testCostRangeNeverStartsOnAllTime() {
        UserDefaults.standard.set("allTime", forKey: "costRange")
        let account = CostAccount(id: "test-x", provider: "claude", name: "Test", configDirectory: URL(fileURLWithPath: "/nonexistent"))
        let model = CostModel(account: account)
        XCTAssertNotEqual(model.range, .allTime)
        UserDefaults.standard.removeObject(forKey: "costRange")
    }

    // MARK: Reading gate

    private func usage(_ fraction: Double, id: String = "claude") -> ProviderSnapshot {
        ProviderSnapshot(id: id, displayName: id, glyph: .claude, fidelity: .official, status: .ok,
                         windows: [LimitWindow(id: "session", label: "Session", usedFraction: fraction)])
    }

    private func runtime(_ models: Int) -> ProviderSnapshot {
        let names = (0..<models).map {
            LocalRuntimeReading.Model(name: "m\($0)", memoryBytes: 1, contextLength: 1,
                                      quantizationLevel: "Q4", memoryKind: .modelSize)
        }
        return ProviderSnapshot(id: "omlx", displayName: "oMLX", glyph: .third, fidelity: .official, status: .ok,
                                windows: [], kind: .localRuntime, localRuntime: LocalRuntimeReading(models: names))
    }

    /// A local runtime lands once a second, and its reading may well differ.
    /// Neither is a reason to touch the cost databases.
    func testGateIgnoresLocalRuntimes() {
        var gate = CostReadingGate()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.admits([usage(0.1), runtime(0)], at: start))
        for second in 1..<Int(CostReadingGate.heartbeat) {
            XCTAssertFalse(gate.admits([usage(0.1), runtime(second % 3)],
                                       at: start.addingTimeInterval(TimeInterval(second))))
        }
    }

    /// Attribution is timed by when a rise is seen, so a change cannot wait.
    func testGatePassesAChangedReadingAtOnce() {
        var gate = CostReadingGate()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.admits([usage(0.1)], at: start))
        XCTAssertTrue(gate.admits([usage(0.2)], at: start.addingTimeInterval(1)))
        XCTAssertTrue(gate.admits([usage(0.2), usage(0.5, id: "codex")], at: start.addingTimeInterval(2)))
        XCTAssertTrue(gate.admits([usage(0.5, id: "codex")], at: start.addingTimeInterval(3)))
    }

    /// `currentPeriod` reads the latest sample's time, so a quiet reading still
    /// has to be sampled now and then, counted from the last one that passed.
    /// There is no timer behind this: whichever update comes next carries it,
    /// and with a runtime connected that is usually the runtime's.
    func testGateLetsAnUnchangedReadingThroughOnTheHeartbeat() {
        var gate = CostReadingGate()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.admits([usage(0.1)], at: start))
        XCTAssertFalse(gate.admits([usage(0.1)], at: start.addingTimeInterval(CostReadingGate.heartbeat - 1)))
        let beat = start.addingTimeInterval(CostReadingGate.heartbeat)
        XCTAssertTrue(gate.admits([usage(0.1)], at: beat))
        XCTAssertFalse(gate.admits([usage(0.1)], at: beat.addingTimeInterval(1)))
        let next = beat.addingTimeInterval(CostReadingGate.heartbeat)
        XCTAssertTrue(gate.admits([usage(0.1), runtime(1)], at: next))
    }

    // MARK: Activity window on daylight saving days

    private var newYork: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        return cal
    }

    private func local(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    /// The clocks go back on 1 November 2026 in New York, so that day lasts
    /// 25 hours. A fixed 24 hour span ended the day at 11 PM and dropped the
    /// last hour's sessions from both that day and the next.
    func testActivityDayCoversAllTwentyFiveHoursWhenTheClocksGoBack() {
        let cal = newYork
        let day = cal.startOfDay(for: local(cal, 2026, 11, 1, 12))
        let span = TimelinePane.interval(of: .day, containing: day, calendar: cal)
        XCTAssertEqual(span.duration, 25 * 3600)
        XCTAssertTrue(span.contains(local(cal, 2026, 11, 1, 23, 30)))
        XCTAssertEqual(span.end, cal.startOfDay(for: local(cal, 2026, 11, 2, 12)))
    }

    /// The clocks go forward on 8 March 2026, a 23 hour day. A fixed 24 hour
    /// span reached into the first hour of 9 March.
    func testActivityDayStopsAtMidnightWhenTheClocksGoForward() {
        let cal = newYork
        let day = cal.startOfDay(for: local(cal, 2026, 3, 8, 12))
        let span = TimelinePane.interval(of: .day, containing: day, calendar: cal)
        XCTAssertEqual(span.duration, 23 * 3600)
        XCTAssertFalse(span.contains(local(cal, 2026, 3, 9, 0, 30)))
    }

    /// The lane chart's axis is labelled in clock hours, so a session must be
    /// placed by its clock time, not by seconds since midnight, or every bar
    /// after the change sits an hour away from its label.
    func testActivityLanesPlaceSessionsByClockTimeOnChangeDays() {
        let cal = newYork
        let march = cal.startOfDay(for: local(cal, 2026, 3, 8, 12))
        XCTAssertEqual(TimelinePane.clockHours(local(cal, 2026, 3, 8, 10), on: march, calendar: cal), 10, accuracy: 0.0001)
        let november = cal.startOfDay(for: local(cal, 2026, 11, 1, 12))
        XCTAssertEqual(TimelinePane.clockHours(local(cal, 2026, 11, 1, 23, 30), on: november, calendar: cal), 23.5, accuracy: 0.0001)
    }

    /// An ordinary day keeps the old placement, and a session that runs past
    /// midnight still lands beyond the end of the axis so its bar is clamped
    /// to the right edge instead of wrapping back to the left.
    func testActivityLanesKeepOrdinaryDaysAndOverflowPastMidnight() {
        let cal = newYork
        let day = cal.startOfDay(for: local(cal, 2026, 6, 10, 12))
        XCTAssertEqual(TimelinePane.interval(of: .day, containing: day, calendar: cal).duration, 24 * 3600)
        XCTAssertEqual(TimelinePane.clockHours(local(cal, 2026, 6, 10, 14, 15), on: day, calendar: cal), 14.25, accuracy: 0.0001)
        XCTAssertGreaterThan(TimelinePane.clockHours(local(cal, 2026, 6, 11, 0, 30), on: day, calendar: cal), 24)
        XCTAssertLessThan(TimelinePane.clockHours(local(cal, 2026, 6, 9, 23, 30), on: day, calendar: cal), 0)
    }
}
