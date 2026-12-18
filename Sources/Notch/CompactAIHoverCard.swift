import SwiftUI
import AppKit

struct CompactAIHoverCard: View {
    let snapshot: ProviderSnapshot
    let edge: NotchEdge
    let drawsBackground: Bool

    static let size = CGSize(width: 164, height: 98)
    private static let spacing: CGFloat = 22
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 21.5, weight: .light)

    private var cost: CostModel? { CostModels.model(for: snapshot.id) }
    @ObservedObject private var prices = PriceTable.shared

    static func size(for snapshot: ProviderSnapshot, edge: NotchEdge) -> CGSize {
        let readings = readings(for: snapshot)
        let padding: CGFloat = edge.isVertical ? 48 : 36
        let title = (snapshot.displayName as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .light)]).width
        let columns = readings.map(columnWidth).reduce(0, +) + spacing
        return CGSize(width: max(size.width, ceil(max(title, columns) + padding)), height: size.height)
    }

    var body: some View {
        let readings = Self.readings(for: snapshot)
        VStack(alignment: .leading, spacing: 8) {
            Text(snapshot.displayName)
                .font(.system(size: 13, weight: .light))
                .lineLimit(1)
            HStack(alignment: .top, spacing: Self.spacing) {
                ForEach(readings.indices, id: \.self) { index in
                    let reading = readings[index]
                    VStack(alignment: .leading, spacing: 1) {
                        Text(reading.value)
                            .font(.system(size: 21.5, weight: .light))
                            .monospacedDigit()
                            .fixedSize()
                        Text(reading.label)
                            .font(.system(size: 12, weight: .light))
                            .foregroundStyle(.white.opacity(0.70))
                            .accessibilityLabel(reading.spokenLabel ?? reading.label)
                            .fixedSize()
                    }
                    .frame(width: Self.columnWidth(reading), alignment: .leading)
                }
            }
        }
        .padding(.horizontal, edge.isVertical ? 24 : 18)
        .frame(width: Self.size(for: snapshot, edge: edge).width, height: Self.size.height, alignment: .leading)
        .foregroundStyle(.white)
        .modifier(CompactHoverBackground(edge: edge, enabled: drawsBackground))
        .task(id: CompactSpendPeriod(window: snapshot.headline)) {
            cost?.requestCompactSpend(for: snapshot.headline)
            if snapshot.headline?.money != nil { prices.refreshIfDue() }
        }
    }

    private struct Reading {
        let value: String
        let label: String
        var spokenLabel: String?
    }

    private static func columnWidth(_ reading: Reading) -> CGFloat {
        ceil(max((reading.value as NSString).size(withAttributes: [.font: valueFont]).width,
                 (reading.label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .light)]).width)) + 2
    }

    static func remainingUSD(spent: Double?, usedFraction: Double?) -> Double? {
        guard let fraction = usedFraction, fraction.isFinite else { return nil }
        if fraction >= 1 { return 0 }
        guard fraction > 0, let spent, spent.isFinite, spent > 0 else { return nil }
        let remaining = spent * (1 - fraction) / fraction
        return remaining.isFinite ? remaining : nil
    }

    static func dollarValues(for snapshot: ProviderSnapshot) -> (spent: String, left: String) {
        let amounts = dollarAmounts(for: snapshot)
        return (amounts.spent.map(MoneyFormat.usd) ?? "—", amounts.left.map(MoneyFormat.usd) ?? "—")
    }

    static func dollarAmounts(for snapshot: ProviderSnapshot) -> (spent: Double?, left: Double?) {
        if let money = snapshot.headline?.money {
            let prices = PriceTable.shared
            return (prices.dollars(money.spent, currency: money.currency),
                    prices.dollars(money.remaining, currency: money.currency))
        }
        let period = CompactSpendPeriod(window: snapshot.headline)
        let cost = CostModels.model(for: snapshot.id)
        let priced = period != nil && cost?.compactSpendPeriod == period ? cost?.compactSpendUSD : nil
        let fraction = snapshot.headline?.usedFraction
        let amount = priced ?? (period != nil && fraction == 0 ? 0 : nil)
        return (amount, remainingUSD(spent: amount, usedFraction: fraction))
    }

    private static func readings(for snapshot: ProviderSnapshot) -> [Reading] {
        let values = dollarValues(for: snapshot)
        let reported = snapshot.headline?.money != nil
        return [
            Reading(value: values.spent, label: L10n.t("Spent"),
                    spokenLabel: reported ? nil : L10n.t("API-equivalent spend since reset")),
            Reading(value: values.left, label: L10n.t("Left"),
                    spokenLabel: reported ? nil : L10n.t("Estimated API-equivalent allowance left"))
        ]
    }

}

private struct CompactHoverBackground: ViewModifier {
    let edge: NotchEdge
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.background(Palette.notch)
                .clipShape(CompactHoverOutline(edge: edge, progress: 1))
        } else {
            content
        }
    }
}

/// The leading corners round off toward the desktop. The opposite curves
/// flare into the notch, so the card and the edge read as one shape.
private struct CompactHoverOutline: Shape {
    let edge: NotchEdge
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let placement = NotchPlacement(edge: edge, panelSize: rect.size)
        let length = placement.panelLength
        let depth = placement.panelDepth * min(1, max(0, progress))
        guard depth > 0 else { return Path() }
        let middle = length / 2
        let shoulder = length * 0.09
        let flare = min(length * 0.32, depth * 0.28)
        let nose = min(length * 0.58, depth * 0.62)
        func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
            placement.point(along: along, across: across)
        }

        var path = Path()
        path.move(to: point(0, 0))
        path.addCurve(to: point(shoulder, flare),
                      control1: point(0, flare * 0.62),
                      control2: point(shoulder, flare * 0.50))
        path.addCurve(to: point(middle, depth),
                      control1: point(shoulder, depth - nose * 0.30),
                      control2: point(middle * 0.28, depth))
        path.addCurve(to: point(length - shoulder, flare),
                      control1: point(length - middle * 0.28, depth),
                      control2: point(length - shoulder, depth - nose * 0.30))
        path.addCurve(to: point(length, 0),
                      control1: point(length - shoulder, flare * 0.50),
                      control2: point(length, flare * 0.62))
        path.closeSubpath()
        return path
    }
}
