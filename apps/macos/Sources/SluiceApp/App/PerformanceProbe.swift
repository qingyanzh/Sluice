import AppKit
import Foundation

/// Timing for the real window, on only when `SLUICE_PERF=1` (test VM, docs/acceptance.md 1.1.2):
/// how long a page switch takes from the click to the first frame with the new page, and every
/// stall of the main thread longer than 50 ms with what was going on. Written to stderr as
/// `perf …` lines, read by scripts/vm/verdict/perf.sh. Off, it costs one Bool read.
@MainActor
enum PerformanceProbe {
    static let enabled = ProcessInfo.processInfo.environment["SLUICE_PERF"] == "1"
    private static var switchStarted: (pane: String, at: CFAbsoluteTime)?
    private static var observer: CFRunLoopObserver?
    private static var turnStarted: CFAbsoluteTime = 0
    /// The page last put in the view tree (the window review's switch timing waits for it).
    static var lastAppeared: String?

    /// A row was chosen in the sidebar (or by a shortcut).
    static func selectionChanged(to pane: String) {
        guard enabled else { return }
        switchStarted = (pane, CFAbsoluteTimeGetCurrent())
    }

    /// The page is in the view tree; the frame that shows it is committed at the end of this run
    /// loop turn, so the time is taken on the next one.
    static func pageAppeared(_ pane: String) {
        lastAppeared = pane
        guard enabled, let started = switchStarted, started.pane == pane else { return }
        switchStarted = nil
        let built = (CFAbsoluteTimeGetCurrent() - started.at) * 1000
        DispatchQueue.main.async {
            let shown = (CFAbsoluteTimeGetCurrent() - started.at) * 1000
            // The main window by its scene's identifier (`"main"`, or `"main-AppWindow-1"`).
            let window = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
            let frame = window?.frame ?? .zero
            let minimum = window?.contentMinSize ?? .zero
            // The bar's height over the content: a change between pages re-insets every table's
            // scroll view, the path of the 3.0.1 crash (a table re-laying its columns mid-update).
            let bar = window.map { $0.frame.height - $0.contentLayoutRect.height } ?? 0
            // A line for perf.sh, not for people: key=value, milliseconds and points.
            log("perf switch \(pane) built=\(Int(built)) shown=\(Int(shown)) window=\(Int(frame.width))x\(Int(frame.height)) min=\(Int(minimum.width)) bar=\(Int(bar))")
        }
    }

    /// Reports each main run loop turn that ran longer than 50 ms.
    static func startStallWatch() {
        guard enabled, observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated {
                let now = CFAbsoluteTimeGetCurrent()
                if activity == .afterWaiting { turnStarted = now; return }
                guard turnStarted > 0 else { return }
                let ms = (now - turnStarted) * 1000
                if ms > 50 { log("perf stall=\(Int(ms))") }
                turnStarted = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func log(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
