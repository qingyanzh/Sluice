import Combine
import AppKit
import Foundation
import SluiceMenuKit
import NetworkExtension
import ServiceManagement
import SwiftUI

// Which live figures a view follows, and only while its page is on screen.

/// Redraws its content when the live feed changes, as well as when `Core` does.
struct LiveScope<Content: View>: View {
    private let live: LiveFeed
    private let content: () -> Content
    @StateObject private var gate = LiveGate()
    init(_ live: LiveFeed, @ViewBuilder content: @escaping () -> Content) { self.live = live; self.content = content }
    var body: some View {
        let _ = gate.attach(live)
        // Visibility is read by a small view beside the page, never by this body: hiding or
        // showing a kept page must not rebuild the whole page.
        content().background(PageActiveReader(gate: gate))
    }
}

struct PageActiveReader: View {
    let gate: LiveGate
    @Environment(\.pageActive) private var active
    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .onAppear { gate.setActive(active) }
            .onChange(of: active) { _, now in gate.setActive(now) }
    }
}

/// Forwards `LiveFeed` changes to a page only while the page is shown (`pageActive`); a page
/// kept alive behind another one stays still, and catches up once when it is shown again.
@MainActor final class LiveGate: ObservableObject {
    private var subscription: AnyCancellable?
    private var active = true
    private var missed = false
    /// At most one redraw per `interval`: the feed changes on every connection that opens or
    /// closes, dozens of times a second under traffic, and each change made the requests table
    /// and the activity page diff and lay out again — a window kept busy laying out (56% CPU for
    /// minutes on 3.0.3-test1, user's Mac). The first change shows at once; changes within
    /// the interval are folded into one redraw at its end, so the last state is never lost.
    static let interval: TimeInterval = 0.5
    private var lastSent = Date.distantPast
    private var pending = false
    func attach(_ live: LiveFeed) {
        guard subscription == nil else { return }
        subscription = live.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            if self.active { self.request() } else { self.missed = true }
        }
    }
    private func request() {
        guard !pending else { return }
        let wait = Self.interval - Date().timeIntervalSince(lastSent)
        if wait <= 0 { send(); return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pending = false
            if self.active { self.send() } else { self.missed = true }
        }
    }
    private func send() {
        lastSent = Date()
        objectWillChange.send()
    }
    func setActive(_ now: Bool) {
        guard now != active else { return }
        active = now
        if now && missed { missed = false; send() }
    }
}

struct PageActiveKey: EnvironmentKey { static let defaultValue = true }

struct OverlayShownKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// False for a page kept alive while another page is shown.
    var pageActive: Bool {
        get { self[PageActiveKey.self] }
        set { self[PageActiveKey.self] = newValue }
    }
    /// An overlay over the page (the command palette) is open: Esc and the like are its.
    var overlayShown: Bool {
        get { self[OverlayShownKey.self] }
        set { self[OverlayShownKey.self] = newValue }
    }
}

/// Calls `change(true)` when a page is shown and `change(false)` when it is hidden, whether it
/// is shown by appearing or by becoming the active page of those kept alive.
struct PageVisibility: ViewModifier {
    @Environment(\.pageActive) private var active
    @State private var appeared = false
    let change: (Bool) -> Void
    func body(content: Content) -> some View {
        content
            .onAppear { appeared = true; if active { change(true) } }
            .onDisappear { appeared = false; if active { change(false) } }
            .onChange(of: active) { _, now in if appeared { change(now) } }
    }
}

extension View {
    func onPageVisibility(_ change: @escaping (Bool) -> Void) -> some View { modifier(PageVisibility(change: change)) }
}
