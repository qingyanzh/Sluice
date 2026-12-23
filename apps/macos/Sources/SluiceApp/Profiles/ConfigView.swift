import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct ConfigView: View {
    @Environment(Core.self) var core
    @ObservedObject var draft: ConfigDraft
    @State private var confirmRestore = false
    @State private var pendingSwitch: String?
    @State private var pendingDelete: String?
    @State private var scoping: String?
    @State private var pendingDetach: String?
    private var pendingDetachIsSmart: Bool {
        guard let name = pendingDetach, case .smart = core.profileKinds[name] ?? .custom else { return false }
        return true
    }
    @State private var profileEdit: ProfileEdit?
    @State private var showingHistory = false
    @State private var creatingProfile = false
    @State private var managingProfiles = false
    /// 概况 (what the profile does, and where each part is changed) or the text itself.
    @AppStorage("config.showText") private var showText = false
    /// Bumped when people click the error in the status line: its line comes into view again.
    @State private var errorJump = 0
    /// Whether the last message came from 保存 (or only from 检查).
    @State private var lastRunSaved = true
    /// Unsaved edits always show the text, so nothing changed is out of sight.
    private var textShown: Bool { showText || draft.text != draft.saved || draft.changedOnDisk }

    /// 概况 / 配置文本, the profile list on a narrow window, 新建配置 and the occasional actions,
    /// as Finder's toolbar items.
    @ViewBuilder private func toolbarItems(narrow: Bool) -> some View {
        PageChoice(id: "profile.view", title: "显示", options: [(false, "概况"), (true, "配置文本")],
                   selection: Binding(get: { textShown }, set: { showText = $0 }), expanded: true,
                   help: draft.text != draft.saved || draft.changedOnDisk ? "有未保存的修改时仅显示配置文本" : "配置的概况，或配置文本",
                   symbol: "doc.text", enabled: draft.text == draft.saved && !draft.changedOnDisk)
        // The overview lists the other profiles itself; the text keeps the list beside it (or here,
        // on a narrow window).
        if narrow && textShown {
            PageItem("profile.list") {
                Button { managingProfiles = true } label: { Label("全部配置", systemImage: "list.bullet") }
                    .actionHelp("全部配置", detail: "切换、编辑或删除配置")
                    .solidPopover(isPresented: $managingProfiles) {
                        ConfigPageProfileList(busy: draft.busy, unsaved: draft.hasChanges, switchProfile: { managingProfiles = false; requestSwitch($0) },
                                              edit: { managingProfiles = false; profileEdit = $0 }, delete: { pendingDelete = $0 },
                                              detach: { managingProfiles = false; pendingDetach = $0 })
                            .frame(width: 280, height: 420).padding(12)
                    }
            }
        }
        // The text's own commands, only while it shows: 还原, 检查,
        // 保存并应用 (⌘S), as a document window's toolbar.
        if textShown {
            PageItem("profile.revert") {
                Button { confirmRestore = true } label: { Label("还原", systemImage: "arrow.uturn.backward") }
                    .disabled(draft.busy || (!draft.hasChanges && !draft.changedOnDisk))
                    .actionHelp("还原", detail: draft.text == draft.saved ? "无可还原的修改" : "放弃修改，恢复到磁盘上的版本")
            }
            PageItem("profile.check", gap: false) {
                Button { run(save: false) } label: { Label("检查", systemImage: "checkmark.circle") }
                    .disabled(draft.busy)
                    .actionHelp("检查", detail: "用内核检查配置文本，不保存")
            }
            PageItem("profile.save", gap: false) {
                Button { run(save: true) } label: {
                    Label(core.state == .running ? "保存并应用" : "保存", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s")
                .disabled(draft.busy || !core.canChangeProfile || draft.text == draft.saved || draft.changedOnDisk)
                .actionHelp(core.state == .running ? "保存并应用" : "保存",
                            detail: draft.text == draft.saved ? "无需保存的修改" : "检查通过后保存，并让运行中的内核重新加载 (⌘S)")
            }
        }
        PageItem("profile.new") {
            Button { creatingProfile = true } label: { CommandLabel(.newProfile) }
                .disabled(draft.busy)
                .actionHelp(AppCommand.newProfile.shortTitle, detail: "新建智能配置或自定义配置")
        }
        PageItem("profile.more") {
            Menu {
                Button("在访达中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }
                Button("历史版本…", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                Divider()
                Button { Task { if let error = await ProfileBundle.exportInteractively(core: core) { draft.message = (error, false) } } } label: { CommandLabel(.exportBundle, inMenu: true) }
                Button { Task { if let error = await ProfileBundle.restoreInteractively(core: core) { draft.message = (error, false) } else { load() } } } label: { CommandLabel(.restoreBundle, inMenu: true) }
                Divider()
                Button("刷新配置列表", systemImage: "arrow.clockwise") { core.refreshProfiles() }
            } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false).disabled(draft.busy)
            .actionHelp("更多", detail: "在访达中显示、历史版本、配置包与刷新配置列表")
        }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // The title alone; the view switch and the actions are toolbar items, as
                // Finder's. Unsaved edits always show the text and its own status line.
                PaneHeader(title: "配置", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems(narrow: geometry.size.width < 940)))
                if draft.changedOnDisk {
                    Notice(tone: Verdict.attention.color, icon: "doc.badge.ellipsis", title: "磁盘上的配置已更新", detail: "当前草稿已保留，载入磁盘版本前可复制草稿以保留修改") {
                        Button("拷贝草稿") { copyText(draft.text) }.glassButton()
                        Button("载入磁盘版本") { confirmRestore = true }.glassButton(prominent: true)
                    }.padding(.horizontal, DS.gutter).padding(.bottom, 12)
                }
                HStack(alignment: .top, spacing: 0) {
                    if geometry.size.width >= 940 && textShown {
                        ResizablePane(key: "config.profiles", defaultWidth: 260, range: 220...400, edge: .trailing) {
                            ConfigPageProfileList(busy: draft.busy, unsaved: draft.hasChanges, switchProfile: requestSwitch,
                                              edit: { profileEdit = $0 }, delete: { pendingDelete = $0 }, detach: { pendingDetach = $0 })
                        }
                        Divider()
                    }
                    if textShown {
                        // The text fills the content area as a document does: no card, no corner.
                        ConfigEditor(text: $draft.text, errorLine: errorLine, jump: errorJump)
                    } else {
                        // The profile's overview as a grouped form; it does not list the other
                        // pages: they are in the sidebar.
                        // One column across the page: the overview reads top to bottom (
                        // its one group sat in the left column of two).
                        // One column: the profile in use, then the
                        // others to switch to. It was a pane of identical badges, each with its own
                        // “…”, beside one small card in a field of grey.
                        WideForm {
                            ProfileOverviewCard(text: draft.saved, scope: { scoping = core.activeProfileName },
                                                detach: { pendingDetach = core.activeProfileName })
                            OtherProfilesSection(busy: draft.busy, switchProfile: requestSwitch,
                                                 edit: { profileEdit = $0 }, delete: { pendingDelete = $0 },
                                                 detach: { pendingDetach = $0 }, scope: { scoping = $0 })
                        }
                    }
                }
                if textShown {
                    Divider()
                    statusLine
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { core.refreshProfilesInBackground(); load() }
        // Another profile in use (one just created, a switch from the menu bar), one reloaded or
        // undone: the overview's figures are of the text on disk.
        .onChange(of: "\(core.configPath)|\(core.reloading)|\(core.configRevision)") { if !core.reloading, !draft.busy { load() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            core.refreshProfilesInBackground()
            if !draft.busy { load() }
        }
        // Validation feedback belongs to the submitted version of the text.
        .onChange(of: draft.text) { if !draft.busy { draft.message = nil } }
        .alert("放弃未保存的修改", isPresented: $confirmRestore) {
            // The toolbar's word when it is the toolbar's 还原; the notice's when the disk changed.
            Button(draft.changedOnDisk ? L("载入磁盘版本") : L("还原"), role: .destructive) {
                do { draft.restore(try String(contentsOfFile: core.configPath, encoding: .utf8)) }
                catch { draft.message = ("无法读取配置：\(error.localizedDescription)", false) }
            }
            Button("取消", role: .cancel) {}
        }
        .alert(String(format: L("切换到「%@」"), pendingSwitch ?? ""), isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换", role: .destructive) { draft.restore(draft.saved); switchProfile(name) }
                Button("复制草稿并切换") { switchProfile(name, copyingDraft: true) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("当前配置有未保存的修改。复制草稿会用它覆盖目标配置，当前配置文件保持不变")
        }
        .alert(pendingDetachIsSmart ? String(format: L("取消「%@」的托管"), pendingDetach ?? "") : "「\(pendingDetach ?? "")」停止跟随来源", isPresented: Binding(
            get: { pendingDetach != nil }, set: { if !$0 { pendingDetach = nil } })) {
            if let name = pendingDetach {
                Button(pendingDetachIsSmart ? L("取消托管") : L("停止跟随")) {
                    pendingDetach = nil
                    Task { do { try await core.detachProfile(name); if !draft.busy { load() } } catch { core.fail(L("取消托管"), error) } }
                }
            }
            Button("取消", role: .cancel) { pendingDetach = nil }
        } message: {
            Text(pendingDetachIsSmart
                 ? L("策略组和规则将写入此配置，转为自定义配置后可自由编辑，但不再随模板更新。节点和节点选择保持不变。此操作无法撤销")
                 : L("策略组和规则将转为本地条目，可自由编辑，但不再随来源更新。节点仍随订阅更新，节点选择保持不变。此操作无法撤销"))
        }
        .alert("删除「\(pendingDelete ?? "")」", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            if let name = pendingDelete {
                Button("删除配置", role: .destructive) {
                    do { try core.deleteProfile(name) }
                    catch { core.fail(L("修改配置"), error) }
                    pendingDelete = nil
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("配置文件将从本地永久删除")
        }
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } }), onDismiss: load) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
        .sheet(isPresented: $creatingProfile) { NewProfileSheet() }
        .sheet(isPresented: $showingHistory, onDismiss: load) { ProfileHistorySheet() }
        .sheet(item: $profileEdit) { action in
            ProfileNameSheet(action: action) { name in
                switch action {
                case .duplicate(let source):
                    try core.duplicateProfile(source, as: name)
                case .rename(let source):
                    let active = core.activeProfileName == source
                    // The page must not read the new path as another profile meanwhile.
                    if active { draft.busy = true }
                    defer { if active { draft.busy = false } }
                    try await core.renameProfile(source, to: name)
                    // Renaming the active file preserves its unsaved editor contents.
                    if active { draft.path = core.configPath }
                }
            }
        }
    }

    /// The line `sluice check` rejected, if the last message says one.
    private var errorLine: Int? { draft.message.flatMap { $0.1 ? nil : Core.errorLine(in: $0.0) } }

    /// The text's status line (a table page's): the check's result on the left (an error
    /// names its line; clicking it brings the line into view), the save state on the right.
    private var statusLine: some View {
        HStack(spacing: 8) {
            if let (message, ok) = draft.message {
                let summary = Self.statusSummary(message, saved: lastRunSaved)
                if ok {
                    Label(message, systemImage: Verdict.ok.mark).foregroundStyle(Verdict.ok.color).lineLimit(1)
                } else if errorLine != nil {
                    Button { errorJump += 1 } label: {
                        Label(summary, systemImage: Verdict.problem.mark).foregroundStyle(Verdict.problem.color).lineLimit(1)
                    }
                    .buttonStyle(.plain).appHelp(message)
                } else {
                    Label(summary, systemImage: Verdict.problem.mark).foregroundStyle(Verdict.problem.color).lineLimit(1)
                        .appHelp(message)
                }
            }
            Spacer()
            if draft.busy { ProgressView().controlSize(.mini) }
            Text(draft.text != draft.saved ? L("有未保存的修改") : L("已保存"))
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
    }

    /// The check's answer in one line: its first line, then the core's own reason (the first line
    /// alone said only “配置检查未通过”); a check that did not save says nothing of saving.
    static func statusSummary(_ message: String, saved: Bool) -> String {
        let lines = message.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard var first = lines.first else { return message }
        if !saved { first = first.replacingOccurrences(of: "，配置未保存", with: "").replacingOccurrences(of: "，未保存", with: "") }
        let reason = CoreProblem.said(in: message).map(NoticeCatalog.why) ?? (lines.count > 1 ? CoreReason.text(lines.dropFirst().joined(separator: "\n")) : nil)
        return reason.map { first + L("：") + $0 } ?? first
    }

    private func load() {
        do {
            draft.refresh(path: core.configPath, disk: try String(contentsOfFile: core.configPath, encoding: .utf8))
        } catch {
            draft.message = ("无法读取配置：\(error.localizedDescription)", false)
        }
    }

    private func run(save: Bool) {
        guard !draft.busy else { return }
        lastRunSaved = save
        let submitted = draft.text
        let expected = draft.saved, path = draft.path
        draft.busy = true
        draft.message = nil
        Task {
            defer { draft.busy = false }
            if save {
                let error = await core.saveConfig(submitted, expected: expected, path: path, undo: .none)
                let disk = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                if disk == submitted { draft.saved = submitted }
                draft.changedOnDisk = disk != draft.saved
                draft.message = error.map { ($0, false) } ?? (draft.text == submitted
                    ? (core.state == .running ? "已保存并应用" : "已保存") : "已保存提交时的版本，之后的修改尚未保存", true)
            } else {
                let error = await core.validate(submitted)
                if draft.text == submitted { draft.message = error.map { ($0, false) } ?? ("配置有效", true) }
            }
            // Switched while this one was busy.
            if draft.path != core.configPath { load() }
        }
    }

    private func requestSwitch(_ name: String) {
        guard name != core.activeProfileName else { return }
        if draft.hasChanges { pendingSwitch = name } else { switchProfile(name) }
    }

    private func switchProfile(_ name: String, copyingDraft: Bool = false) {
        guard !draft.busy else { return }
        let submitted = draft.text
        if copyingDraft { draft.restore(draft.saved) }
        pendingSwitch = nil
        draft.busy = true
        Task {
            defer { draft.busy = false }
            do {
                // The draft goes with the copy; the profile left behind keeps its saved text.
                if copyingDraft { try await core.copyDraftAndSwitch(to: name, text: submitted); }
                else { try await core.switchProfile(to: name) }
                draft.message = nil
                load()
            } catch {
                draft.message = (error.localizedDescription, false)
                core.fail(L("切换配置"), error)
            }
        }
    }
}

/// Line numbers in the editor's gutter.
final class LineNumberRuler: NSRulerView {
    var errorLine: Int?
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    init(textView: NSTextView) {
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
        changeObserver = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: textView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }
    private var changeObserver: NSObjectProtocol?
    isolated deinit { if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) } }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// TextKit lays out visual fragments, while numbers belong to logical lines.
    /// Start at each logical line's UTF-16 offset and use only its first fragment.
    /// With `visible`, only the lines that reach it: a long script draws its gutter as it scrolls.
    static func markers(in tv: NSTextView, visible: NSRect? = nil) -> [(number: Int, rect: NSRect)] {
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return [] }
        let text = tv.string as NSString
        var markers: [(number: Int, rect: NSRect)] = []
        var index = 0, end = text.length, number = 0
        if let visible {
            let area = visible.offsetBy(dx: -tv.textContainerOrigin.x, dy: -tv.textContainerOrigin.y)
            let shown = lm.characterRange(forGlyphRange: lm.glyphRange(forBoundingRect: area, in: tc), actualGlyphRange: nil)
            index = text.lineRange(for: NSRange(location: min(shown.location, text.length), length: 0)).location
            end = min(end, NSMaxRange(shown) + 1)
            text.enumerateSubstrings(in: NSRange(location: 0, length: index), options: [.byLines, .substringNotRequired]) { _, _, _, _ in number += 1 }
        } else {
            lm.ensureLayout(for: tc)
        }
        while index < end {
            let glyph = lm.glyphIndexForCharacter(at: index)
            let fragment = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            number += 1
            markers.append((number, fragment.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
            index = NSMaxRange(text.lineRange(for: NSRange(location: index, length: 0)))
        }
        if index >= text.length, text.length == 0 || text.hasSuffix("\n") || text.hasSuffix("\r") {
            markers.append((number + 1, lm.extraLineFragmentRect.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
        }
        return markers
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(DS.ink2)]
        for marker in Self.markers(in: tv, visible: tv.visibleRect) where marker.rect.intersects(tv.visibleRect) {
            // Convert the whole fragment, including the text inset and scroll offset.
            let fragment = convert(marker.rect, from: tv)
            let label = "\(marker.number)" as NSString
            var a = attrs
            if marker.number == errorLine {
                a[.foregroundColor] = NSColor(Verdict.problem.color)
                a[.font] = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
            }
            let size = label.size(withAttributes: a)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8,
                                   y: fragment.minY + (fragment.height - size.height) / 2), withAttributes: a)
        }
    }
}

/// Config text editor with quiet syntax emphasis: section headers in primary ink,
/// keys and rule types in emphasis, values in secondary ink, comments faded.
struct ConfigEditor: NSViewRepresentable {
    @Binding var text: String
    /// A line `sluice check` rejected: tinted red, numbered red in the gutter, and scrolled into view.
    var errorLine: Int?
    /// Changes when the error should come into view again (the status line was clicked).
    var jump = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        // The ruler draws its edge past its own bounds, over the page's title and status lines.
        scroll.clipsToBounds = true
        scroll.drawsBackground = false
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 6, height: 12)
        tv.string = text
        Coordinator.highlight(tv)
        let ruler = LineNumberRuler(textView: tv)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let tv = scroll.documentView as! NSTextView
        if tv.string != text {
            tv.string = text
            Coordinator.highlight(tv)
            scroll.verticalRulerView?.needsDisplay = true
        }
        if context.coordinator.shownError != errorLine || context.coordinator.shownJump != jump {
            context.coordinator.shownError = errorLine
            context.coordinator.shownJump = jump
            Coordinator.markError(errorLine, in: tv)
            (scroll.verticalRulerView as? LineNumberRuler)?.errorLine = errorLine
            scroll.verticalRulerView?.needsDisplay = true
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ConfigEditor
        var shownError: Int?
        var shownJump = 0
        init(_ parent: ConfigEditor) { self.parent = parent }

        /// The characters of a line, counted from 1.
        static func range(ofLine line: Int, in s: NSString) -> NSRange? {
            guard line >= 1 else { return nil }
            var n = 1, location = 0
            while n < line && location < s.length {
                location = NSMaxRange(s.lineRange(for: NSRange(location: location, length: 0)))
                n += 1
            }
            return n == line ? s.lineRange(for: NSRange(location: location, length: 0)) : nil
        }

        static func markError(_ line: Int?, in tv: NSTextView) {
            guard let lm = tv.layoutManager else { return }
            let s = tv.string as NSString
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: s.length))
            guard let line, let range = range(ofLine: line, in: s) else { return }
            lm.addTemporaryAttribute(.backgroundColor, value: NSColor(Verdict.problem.color).withAlphaComponent(0.16), forCharacterRange: range)
            tv.setSelectedRange(NSRange(location: range.location, length: 0))
            tv.scrollRangeToVisible(range)
        }

        func textDidChange(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            parent.text = tv.string
            Coordinator.highlight(tv)
        }

        static let body = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        static let strong = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        static let header = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)

        static func highlight(_ tv: NSTextView) {
            guard let storage = tv.textStorage else { return }
            let s = storage.string as NSString
            let all = NSRange(location: 0, length: s.length)
            // Dynamic system colours, so the editor stays legible in both appearances.
            let ink = NSColor.labelColor, soft = NSColor(DS.ink2)
            storage.beginEditing()
            storage.setAttributes([.font: body, .foregroundColor: ink], range: all)
            s.enumerateSubstrings(in: all, options: .byLines) { line, range, _, _ in
                guard let line else { return }
                let t = line.trimmingCharacters(in: .whitespaces)
                let l = line as NSString
                if t.hasPrefix("#") || t.hasPrefix(";") || t.hasPrefix("//") {
                    storage.addAttribute(.foregroundColor, value: NSColor(DS.ink2), range: range)
                } else if t.hasPrefix("["), t.hasSuffix("]") {
                    storage.addAttributes([.font: header, .foregroundColor: NSColor(DS.ink)], range: range)
                } else if case let eq = l.range(of: "=").location, eq != NSNotFound {
                    storage.addAttributes([.font: strong], range: NSRange(location: range.location, length: eq))
                    storage.addAttribute(.foregroundColor, value: soft, range: NSRange(location: range.location + eq, length: range.length - eq))
                } else if case let comma = l.range(of: ",").location, comma != NSNotFound {
                    // Rule lines: TYPE,value,POLICY. The type leads, the rest is detail.
                    storage.addAttributes([.font: strong], range: NSRange(location: range.location, length: comma))
                    storage.addAttribute(.foregroundColor, value: soft, range: NSRange(location: range.location + comma, length: range.length - comma))
                }
            }
            storage.endEditing()
            tv.typingAttributes = [.font: body, .foregroundColor: ink]
        }
    }
}

// This page owns its profile-row presentation; the shared list remains available to other flows.
private struct ConfigPageProfileList: View {
    @Environment(Core.self) var core
    let busy: Bool
    /// The profile in use has unsaved edits: its row carries the system's unsaved dot.
    var unsaved = false
    let switchProfile: (String) -> Void
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    var detach: (String) -> Void = { _ in }
    @State private var scoping: String?

    /// Every profile in a system list, the one in use selected: choosing another switches to it.
    var body: some View {
        List(selection: Binding(get: { core.activeProfileName }, set: { name in
            if let name, name != core.activeProfileName, !busy, core.canChangeProfile { switchProfile(name) }
        })) {
            Section {
                if core.profileNames.isEmpty {
                    Text("暂无可用的本地配置，检查配置文件夹后刷新列表")
                        .font(DS.body).foregroundStyle(DS.ink2).selectionDisabled()
                }
                ForEach(core.profileNames, id: \.self) { name in
                        let active = name == core.activeProfileName
                        HStack(spacing: 8) {
                            HStack(spacing: 12) {
                                let kind = core.profileKinds[name] ?? .custom
                                ProfileBadge(kind: kind, size: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name).font(active ? DS.bodyStrong : DS.body).lineLimit(1)
                                    Text(kind.caption).font(DS.footnote).foregroundStyle(DS.ink2)
                                }
                                Spacer(minLength: 0)
                            }
                            .accessibilityLabel("\(name)\(active ? "，当前使用" : "，切换配置")")
                            .appHelp(L("选择配置以切换"))
                            if active && unsaved {
                                // Through the selection-aware ink: white on the selected row.
                                Circle().frame(width: 7, height: 7).foregroundStyle(DS.ink2).accessibilityLabel(L("有未保存的修改"))
                                    .appHelp(L("有未保存的修改"))
                            }
                            Menu { actions(name, active: active) } label: {
                                // The selection-aware ink: white on the selected row.
                                Label(L("配置操作"), systemImage: "ellipsis").labelStyle(.iconOnly).foregroundStyle(DS.ink2)
                            }
                            .roundMenu()
                            .actionHelp("配置操作", detail: "复制、重命名或删除本地配置")
                            .disabled(busy)
                            .accessibilityLabel("\(name) 的操作")
                        }
                        .padding(.vertical, 4)
                        .contextMenu { actions(name, active: active) }
                        .tag(name)
                }
            } header: {
                Text("全部配置")
                    .appHelp(L("文件夹中的 .conf 配置将自动加入列表。切换时恢复该配置的节点选择，监听地址或增强模式变化时将重启内核"))
            }
        }
        .listStyle(.inset)
        .disabled(busy)
        .frame(maxWidth: .infinity)
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
    }

    /// A profile's commands: the row's “…” menu and its right-click alike.
    @ViewBuilder private func actions(_ name: String, active: Bool) -> some View {
        Button("复制…") { edit(.duplicate(name)) }
        Button("重命名…") { edit(.rename(name)) }
            .disabled(active && !core.canChangeProfile)
        Button("使用的节点…") { scoping = name }.disabled(active && !core.canChangeProfile)
        switch core.profileKinds[name] ?? .custom {
        case .custom: EmptyView()
        case .smart:
            Button("取消托管…") { detach(name) }.disabled(active && !core.canChangeProfile)
        }
        Divider()
        Button("在访达中显示") {
            if let url = core.profileStore?.url(for: name) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        // The reason in the title, as every disabled menu item says it (a menu shows no help).
        Button(active ? "删除（正在使用）" : "删除", role: .destructive) { delete(name) }.disabled(active)
            .appHelp(active ? L("正在使用的配置不能删除") : "")
    }
}

/// 配置 → 概况: the profiles not in use, to switch to. A quiet row each: the kind's symbol, the
/// name and what kind it is; 切换 and the row's menu show under the pointer, the row's
/// right-click has the same menu, and a double-click switches.
private struct OtherProfilesSection: View {
    @Environment(Core.self) var core
    let busy: Bool
    let switchProfile: (String) -> Void
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    let detach: (String) -> Void
    let scope: (String) -> Void

    var body: some View {
        let others = core.profileNames.filter { $0 != core.activeProfileName }
        Section {
            if others.isEmpty {
                Text("只有这一个配置。新建配置后，可在这里切换").font(DS.footnote).foregroundStyle(DS.ink2)
            }
            ForEach(others, id: \.self) { name in
                OtherProfileRow(name: name, kind: core.profileKinds[name] ?? .custom, busy: busy || !core.canChangeProfile,
                                switchProfile: { switchProfile(name) }) {
                    ProfileCommands(name: name, active: false, edit: edit, delete: delete, detach: detach, scope: scope)
                }
            }
        } header: {
            Text(others.isEmpty ? L("其他配置") : String(format: L("其他配置 · %lld"), others.count))
                .appHelp(L("文件夹中的 .conf 配置将自动加入列表。切换时恢复该配置的节点选择，监听地址或增强模式变化时将重启内核"))
        }
    }
}

private struct OtherProfileRow<Commands: View>: View {
    let name: String
    let kind: ProfileKind
    let busy: Bool
    let switchProfile: () -> Void
    @ViewBuilder let commands: () -> Commands
    @State private var hovered = false

    var body: some View {
        HStack(spacing: DS.inline) {
            ProfileBadge(kind: kind, size: 22)
            // One line: the kind said where it differs (a smart profile updates itself); “自定义配置”
            // under every name said the same thing twenty times.
            Text(name).font(DS.body).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: DS.inline)
            if case .smart = kind {
                Text(kind.caption).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    .opacity(hovered ? 0 : 1)
            }
        }
        // Under the pointer only, over the row's end: a 切换 and a “…” on every row made a column
        // of controls, and hidden they still held the caption away from the edge.
        .overlay(alignment: .trailing) {
            if hovered {
                HStack(spacing: DS.inline) {
                    Button("切换", action: switchProfile).disabled(busy)
                    Menu { commands() } label: { Label(L("配置操作"), systemImage: "ellipsis") }
                        .roundMenu().disabled(busy)
                        .actionHelp("配置操作", detail: "复制、重命名或删除本地配置")
                }
            }
        }
        // 40 with the form's own space around it, as the rows with a value; the badge is taller than
        // the line and stands in that space, which answers the pointer too.
        .frame(height: 40 - 2 * DS.formRowInset)
        .contentShape(Rectangle().inset(by: -DS.formRowInset))
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { if !busy { switchProfile() } }
        .contextMenu { commands() }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text(L("切换"))) { if !busy { switchProfile() } }
    }
}

/// A profile's commands, for its row's “…” menu and its right-click alike.
private struct ProfileCommands: View {
    @Environment(Core.self) var core
    let name: String
    let active: Bool
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    let detach: (String) -> Void
    let scope: (String) -> Void
    var body: some View {
        Button("复制…") { edit(.duplicate(name)) }
        Button("重命名…") { edit(.rename(name)) }
            .disabled(active && !core.canChangeProfile)
        Button("使用的节点…") { scope(name) }.disabled(active && !core.canChangeProfile)
        if case .smart = core.profileKinds[name] ?? .custom {
            Button("取消托管…") { detach(name) }.disabled(active && !core.canChangeProfile)
        }
        Divider()
        Button("在访达中显示") {
            if let url = core.profileStore?.url(for: name) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        // The reason in the title, as every disabled menu item says it (a menu shows no help).
        Button(active ? "删除（正在使用）" : "删除", role: .destructive) { delete(name) }.disabled(active)
    }
}
