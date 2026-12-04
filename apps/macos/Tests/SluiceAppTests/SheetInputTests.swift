import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class SheetInputTests: XCTestCase {
    /// Exercise the real AppKit editors: styling must preserve typing, Tab and disabled state.
    @MainActor func testStyledInputsKeepEditingAndKeyboardTraversal() throws {
        for dark in [false, true] {
            let draft = InputDraft()
            let host = NSHostingView(rootView: InputForm(draft: draft).foregroundStyle(DS.ink))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 560, height: 620),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.contentView = nil }
            settle(host)

            func fields(in view: NSView) -> [NSTextField] {
                (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { fields(in: $0) }
            }
            let inputs = fields(in: host)
            let first = try XCTUnwrap(inputs.first { $0.stringValue == "Proxy" })
            let second = try XCTUnwrap(inputs.first { $0.stringValue == "香港出口" })
            let disabled = try XCTUnwrap(inputs.first { $0.stringValue == "由配置管理" })
            XCTAssertFalse(disabled.isEnabled)
            XCTAssertTrue(window.makeFirstResponder(first))
            let editor = try XCTUnwrap(first.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText("Work", replacementRange: editor.selectedRange())
            settle(host)
            XCTAssertEqual(draft.name, "Work")

            editor.insertTab(nil)
            settle(host)
            XCTAssertNotNil(second.currentEditor(), "Tab should advance from the styled field to the labelled field; responder: \(String(describing: window.firstResponder)), next: \(String(describing: first.nextValidKeyView))")

            if let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("sheet-input-states\(dark ? "-dark" : "").png"))
            }
        }
    }

    @MainActor private func settle(_ view: NSView) {
        for _ in 0..<6 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        }
    }
}

private final class InputDraft: ObservableObject {
    @Published var name = "Proxy"
    @Published var note = "香港出口"
    @Published var address = "example"
    @Published var managed = "由配置管理"
    @Published var policy = "DIRECT"
}

private struct InputForm: View {
    @ObservedObject var draft: InputDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "slider.horizontal.3", title: "编辑出口", detail: "设置名称、备注与默认策略")
            VStack(alignment: .leading, spacing: 6) {
                SheetLabel("名称")
                TextField("例如 Proxy", text: $draft.name).textFieldStyle(.sheet)
            }
            SheetField(label: "备注", prompt: "例如 香港出口", text: $draft.note)
            SheetPicker(label: "默认策略", selection: $draft.policy,
                        choices: [SheetChoice(value: "DIRECT", title: "直接连接", icon: "arrow.right")])
            VStack(alignment: .leading, spacing: 6) {
                SheetLabel("检测地址")
                TextField("https://…", text: $draft.address).textFieldStyle(.sheetCode).sheetInvalid(true)
                Label("请输入完整的 HTTPS 地址", systemImage: "exclamationmark.circle")
                    .font(DS.footnote).foregroundStyle(DS.fail)
            }
            SheetField(label: "托管设置", prompt: "", text: $draft.managed).disabled(true)
        }
        .padding(28).fittedSheet(width: 560)
    }
}
