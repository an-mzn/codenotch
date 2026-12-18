import Foundation
import SQLite3

/// OpenAI's December 9, 2026 study reports mean direct water consumption of
/// 0.97 mL and mean total inference energy of 2.9 Wh per ChatGPT/Codex user query
/// (Table 1). Root-turn identifiers are a
/// local proxy for user interactions, not individual model calls.
/// https://cdn.openai.com/pdf/inference-energy-and-water-use.pdf#page=11
struct WaterQueryCalibration: Equatable, Sendable {
    static let meanOnsiteMillilitresPerQuery = 0.97
    static let meanWattHoursPerQuery = 2.9

    let tokens: Int
    let rootTurns: Int

    func lifetimeLitres(for lifetimeTokens: Int?) -> Double? {
        // Enough local interactions are needed before extrapolating the
        // observed tokens-per-query ratio to server-reported lifetime tokens.
        guard let lifetimeTokens, lifetimeTokens >= 0, tokens > 0, rootTurns >= 10 else { return nil }
        let estimatedQueries = Double(lifetimeTokens) * Double(rootTurns) / Double(tokens)
        let litres = estimatedQueries * Self.meanOnsiteMillilitresPerQuery / 1000
        return litres.isFinite ? litres : nil
    }

    /// Both estimates use the same query count and the study's mean rates.
    static func formatWaterAndEnergy(_ litres: Double?, locale: Locale = L10n.locale) -> String {
        guard let litres, litres.isFinite, litres >= 0 else { return "—" }
        let kilowattHours = litres * meanWattHoursPerQuery / meanOnsiteMillilitresPerQuery
        guard kilowattHours.isFinite else { return "—" }
        let wattHours = kilowattHours < 1
        let value = wattHours ? kilowattHours * 1000 : kilowattHours
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = value < 10 ? 1 : 0
        let text = formatter.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
        return "\(format(litres, locale: locale)) / \(text) \(wattHours ? "Wh" : "kWh")"
    }

    static func format(_ litres: Double?, locale: Locale = L10n.locale) -> String {
        guard let litres, litres.isFinite, litres >= 0 else { return "—" }
        let millilitres = litres < 1
        let value = millilitres ? litres * 1000 : litres
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = value < 10 ? 1 : 0
        let text = formatter.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
        return "\(text) \(millilitres ? "mL" : "L")"
    }
}

extension CostStore {
    /// Derive a sample from all locally indexed usage with known user-root
    /// metadata. Internal inference requests sharing a root count once.
    func waterQueryCalibration() -> WaterQueryCalibration? {
        queue.sync {
            let sql = """
            SELECT SUM(input + output + cache_read + cache_write), COUNT(DISTINCT root_turn_id)
            FROM usage_event WHERE root_turn_id IS NOT NULL AND root_turn_id <> ''
            """
            guard let statement = prepare(sql) else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let tokens = Int(sqlite3_column_int64(statement, 0))
            let roots = Int(sqlite3_column_int64(statement, 1))
            guard tokens > 0, roots > 0 else { return nil }
            return WaterQueryCalibration(tokens: tokens, rootTurns: roots)
        }
    }

    /// The per-day token chart and summary for a Claude login, from the
    /// indexed turns: the same shape the Codex server publishes, so the card
    /// draws both alike. Nil until anything has been indexed.
    func tokenUsage(now: Date = Date(), calendar: Calendar = .current) -> CodexTokenUsage? {
        var days: [(key: String, tokens: Int)] = []
        var lifetime = 0
        queue.sync {
            let sql = "SELECT date(ts, 'unixepoch', 'localtime') AS d, SUM(input + output + cache_read + cache_write)"
                    + " FROM usage_event GROUP BY d ORDER BY d"
            guard let st = prepare(sql) else { return }
            defer { sqlite3_finalize(st) }
            while sqlite3_step(st) == SQLITE_ROW {
                let key = text(st, 0) ?? ""
                let tokens = Int(sqlite3_column_int64(st, 1))
                days.append((key, tokens))
                lifetime += tokens
            }
        }
        guard !days.isEmpty else { return nil }

        // Streaks over calendar days with any usage. SQLite wrote the keys as
        // Gregorian dates, so read them back in Gregorian: on a Buddhist or
        // Japanese system calendar "2026" would otherwise parse as another
        // century and today would never match the newest day.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let formatter = DateFormatter()
        formatter.calendar = gregorian
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dates = days.compactMap { formatter.date(from: $0.key) }.map { calendar.startOfDay(for: $0) }
        var longest = 0, run = 0
        var previous: Date?
        for d in dates {
            if let p = previous, let next = calendar.date(byAdding: .day, value: 1, to: p), calendar.isDate(next, inSameDayAs: d) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previous = d
        }
        var current = 0
        if let last = dates.last {
            let today = calendar.startOfDay(for: now)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
            if calendar.isDate(last, inSameDayAs: today) || calendar.isDate(last, inSameDayAs: yesterday) { current = run }
        }

        let summary = CodexTokenUsage.Summary(lifetimeTokens: lifetime,
                                              peakDailyTokens: days.map(\.tokens).max(),
                                              longestRunningTurnSeconds: nil,
                                              currentStreakDays: current,
                                              longestStreakDays: longest)
        let buckets = days.map { CodexTokenUsage.DailyBucket(startDate: $0.key, tokens: $0.tokens) }
        return CodexTokenUsage(summary: summary, dailyUsageBuckets: buckets)
    }
}
