/// One symbol for one thing, wherever it is drawn; a judgement's is `Verdict.mark`. These were
/// written out page by page, and a node, a policy group, a filter and an update each had two or
/// three (`DesignTokenLintTests.testOneSymbolForOneThing`).
enum Symbols {
    // Things
    static let node = "server.rack"
    /// Before the name of a node whose region the name does not say, where others have a flag.
    static let unknownRegion = "globe"
    /// Several nodes shown as one.
    static let nodes = "point.3.connected.trianglepath.dotted"
    static let group = "square.stack.3d.up"
    static let rule = "list.number"
    static let ruleSet = "list.bullet.rectangle"
    static let direct = "arrow.left.and.right"

    // Actions
    /// Fetches again what the profile reads from elsewhere: subscriptions, rule sets, modules.
    static let refresh = "arrow.clockwise"
    /// Downloads something new: a newer Sluice, a remote script.
    static let update = "arrow.down.circle"
    /// Has the core read the profile again.
    static let reload = "arrow.triangle.2.circlepath"
    static let filter = "line.3.horizontal.decrease.circle"
    /// Takes a row out of its list; a chip's own mark is a bare `xmark`.
    static let removeRow = "minus.circle"

    static let inspector = "sidebar.right"

    // Empty states: a list with nothing in it yet shows the symbol of what it lists.
    static let noMatch = "magnifyingglass"
    static let notRunning = "power"
    static let noSelection = inspector
    static let unreadable = "exclamationmark.triangle"
}
