import Foundation

/// How much of itself the notch shows when you are not using it.
///
enum NotchVisibility: String, CaseIterable, Identifiable {
    /// Pinned open. The readings are always on screen.
    case alwaysShow
    /// A pill at the edge that unfolds when the pointer reaches it. The default.
    case onHover
    /// An invisible activation strip at the edge.
    case edgeHover
    /// Nothing on screen at all.
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alwaysShow: return L10n.t("Always show")
        case .onHover:    return L10n.t("Show on hover")
        case .edgeHover:  return L10n.t("Reveal at edge")
        case .hidden:     return L10n.t("Hide")
        }
    }

    var explanation: String {
        switch self {
        case .alwaysShow:
            return L10n.t("The notch stays open with every reading visible.")
        case .onHover:
            return L10n.t("A small pill at the screen edge that opens when you reach it.")
        case .edgeHover:
            return L10n.t("Hidden until the pointer reaches the notch’s screen edge.")
        case .hidden:
            // Names the menu bar route: with the notch off screen the readings
            // live in the menu bar menu instead, so Hide plus App icon "Menu
            // bar" is a working setup rather than a one-way door.
            return L10n.t("Nothing on screen. The readings stay in the menu bar menu when App icon is Menu bar. Otherwise, open Codenotch again from Applications to bring these settings back.")
        }
    }
}
