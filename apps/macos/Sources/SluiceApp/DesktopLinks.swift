import AppKit
import SwiftUI

// Sluice's own floating desktop cards were replaced on 12-15 by the system's WidgetKit widgets
// (`WidgetFeed`, `SluiceWidget`; design-system.md 9.4). What other places still use stays here.

/// Opens Sluice's windows from places outside its SwiftUI scenes (widgets, notifications).
@MainActor enum AppWindows {
    /// The panel window (⌥⌘R), brought to the front if it is open.
    static var showPanel: (() -> Void)?
    static var showPane: ((Pane?) -> Void)?
    /// The settings window on one subject (设置 → 扩展 manages the accounts).
    static var showSettings: ((SettingsWindowPane) -> Void)?
    /// The getting-started guide window (`GuideWindow`).
    static var showGuide: (() -> Void)?
}

/// The guard's line where the newest refusal would be, when there is none (the widget's).
@MainActor enum GuardDesktopLines {
    /// While layers 1–3 fail it names the network's state in the verdict's own short words
    /// (`NetworkVerdictPresentation.waitingTitle`) and what the guard does meanwhile. A failed
    /// exit is not a network outage: the held part of the refusals is said instead
    /// (`GuardStatus.heldDetail`, the same words as the guard page).
    static func quietLine(_ verdict: NetworkVerdictPresentation, held: Int, total: Int? = nil) -> String {
        if verdict.networkDown, let waiting = verdict.waitingTitle {
            return EgressGuardPresentation.pausedLine(waiting)
        }
        // Every refusal was a hold: the count beside it already gives the number, the line only
        // says why (“436 次拦截 … 其中 436 次…” said it twice, user 12-17).
        if held > 0, let total, held >= total { return L("均因出口未验证而暂停") }
        // Nothing held and nothing refused: no line. The count beside it already says 0
        // (the widget said it three times, user 12-17).
        return GuardStatus.heldDetail(UInt64(max(0, held))) ?? ""
    }
}

/// A quota's name as the cards write it, short: "5 小时", "本周".
enum QuotaLine {
    static func shortTitle(_ quota: SavedAccountQuota) -> String {
        switch quota.windowMinutes {
        case 300: L("5 小时")
        case 10_080: L("本周")
        default: quota.title.replacingOccurrences(of: L("额度"), with: "").trimmingCharacters(in: .whitespaces)
        }
    }
}

