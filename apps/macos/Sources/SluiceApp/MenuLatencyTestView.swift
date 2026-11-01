import AppKit

/// A real control in a menu item handles the click without dismissing native
/// menu tracking. Only latency labels change; choices and selection stay put.
@MainActor final class MenuLatencyTestView: NSView {
    let button = NSButton(title: "测试延迟", target: nil, action: nil)
    private let isTesting: () -> Bool
    private let failure: () -> Bool
    private let action: () -> Void
    var refreshResults: (() -> Void)?
    private var timer: Timer?
    private var sawTesting = false
    private var resultRefreshed = false

    init(isTesting: @escaping () -> Bool, failure: @escaping () -> Bool, action: @escaping () -> Void) {
        self.isTesting = isTesting; self.failure = failure; self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 32))
        autoresizingMask = [.width]
        button.target = self; button.action = #selector(runTest)
        button.isBordered = false
        button.alignment = .left
        button.font = .menuFont(ofSize: 13)
        button.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            button.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        guard window != nil else { return }
        refresh()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }
    @objc func runTest() {
        guard !isTesting() else { return }
        sawTesting = false; resultRefreshed = false
        action()
        refresh()
    }
    func refresh() {
        let testing = isTesting()
        if testing { sawTesting = true }
        button.isEnabled = !testing
        button.title = testing ? "测试中… 请稍候" : sawTesting ? (failure() ? "测试失败 · 点击重试" : "测试完成 · 重新测试") : "测试延迟"
        button.setAccessibilityLabel(button.title)
        if sawTesting && !testing && !resultRefreshed { resultRefreshed = true; refreshResults?() }
    }
}
