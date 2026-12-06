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
    /// Unsaved edits always show the text, so nothing changed is out of sight.
    private var textShown: Bool { showText || draft.text != draft.saved || draft.changedOnDisk }

    /// 概况 / 配置文本, the profile list on a narrow window, 新建配置 and the occasional actions,
    /// as Finder's toolbar items (docs/design-system.md 9.3).
    @available(macOS 26.1, *)
    @ToolbarContentBuilder private func toolbarItems(narrow: Bool) -> some CustomizableToolbarContent {
        PageChoice(id: "profile.view", title: "显示", options: [(false, "概况"), (true, "配置文本")],
                   selection: Binding(get: { textShown }, set: { showText = $0 }), expanded: true,
                   help: draft.text != draft.saved || draft.changedOnDisk ? "有未保存的修改时只显示配置文本" : "配置的概况，或配置文本",
                   symbol: "doc.text", enabled: draft.text == draft.saved && !draft.changedOnDisk)
        if narrow {
            PageItem("profile.list") {
                Button { managingProfiles = true } label: { Label("全部配置", systemImage: "list.bullet") }
                    .actionHelp("全部配置", detail: "切换、编辑或删除配置")
                    .solidPopover(isPresented: $managingProfiles) {
                        ConfigPageProfileList(busy: draft.busy, switchProfile: { managingProfiles = false; requestSwitch($0) },
                                              edit: { managingProfiles = false; profileEdit = $0 }, delete: { pendingDelete = $0 },
                                              detach: { managingProfiles = false; pendingDetach = $0 })
                            .frame(width: 280, height: 420).padding(12)
                    }
            }
        }
        PageItem("profile.new") {
            Button { creatingProfile = true } label: { CommandLabel(.newProfile) }
                .disabled(draft.busy)
                .actionHelp(AppCommand.newProfile.shortTitle, detail: "新建智能配置或自定义配置")
        }
        PageItem("profile.more") {
            Menu {
                Button("在 Finder 中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }
                Button("历史版本…", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                Divider()
                Button { Task { if let error = await ProfileBundle.exportInteractively(core: core) { draft.message = (error, false) } } } label: { CommandLabel(.exportBundle, inMenu: true) }
                Button { Task { if let error = await ProfileBundle.restoreInteractively(core: core) { draft.message = (error, false) } else { load() } } } label: { CommandLabel(.restoreBundle, inMenu: true) }
                Divider()
                Button("刷新配置列表", systemImage: "arrow.clockwise") { core.refreshProfiles() }
            } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false).disabled(draft.busy)
            .actionHelp("更多", detail: "在 Finder 中显示、历史版本、配置包与刷新配置列表")
        }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                let name = URL(fileURLWithPath: core.configPath).lastPathComponent
                if #available(macOS 26.1, *) {
                    // The title alone; the view switch and the actions are toolbar items, as
                    // Finder's. Unsaved edits always show the text and its own status line.
                    PaneHeader(title: "配置", inToolbar: true) {} trailing: {}
                        .modifier(PageToolbar(items: toolbarItems(narrow: geometry.size.width < 940)))
                } else {
                PaneHeader(title: "配置", subtitle: draft.text == draft.saved ? "\(name) · 已保存" : "\(name) · 有未保存的修改") {
                    GlassSegmented(options: [(false, "概况", nil), (true, "配置文本", nil)],
                                   selection: Binding(get: { textShown }, set: { showText = $0 }))
                        .frame(width: 200)
                        .disabled(draft.text != draft.saved || draft.changedOnDisk)
                    // The profile list, in a popover, when the window is too narrow for its column.
                    if geometry.size.width < 940 {
                        Button { managingProfiles = true } label: { Label("全部配置", systemImage: "list.bullet") }.glassButton()
                            .solidPopover(isPresented: $managingProfiles) {
                                ConfigPageProfileList(busy: draft.busy, switchProfile: { managingProfiles = false; requestSwitch($0) },
                                                  edit: { managingProfiles = false; profileEdit = $0 }, delete: { pendingDelete = $0 },
                                                  detach: { managingProfiles = false; pendingDetach = $0 })
                                    .frame(width: 280, height: 420).padding(12)
                            }
                    }
                } trailing: {
                    // One main action; the occasional ones (files, versions, bundles) share one menu.
                    Menu {
                        Button("在 Finder 中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }
                        Button("历史版本…", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                        Divider()
                        Button("导出配置包…", systemImage: "square.and.arrow.up") { Task { if let error = await ProfileBundle.exportInteractively(core: core) { draft.message = (error, false) } } }
                        Button("从配置包恢复…", systemImage: "square.and.arrow.down") { Task { if let error = await ProfileBundle.restoreInteractively(core: core) { draft.message = (error, false) } else { load() } } }
                        Divider()
                        Button("刷新配置列表", systemImage: "arrow.clockwise") { core.refreshProfiles() }
                    } label: { Image(systemName: "ellipsis") }
                        .roundMenu().disabled(draft.busy)
                        .actionHelp("更多", detail: "在 Finder 中显示、历史版本、配置包与刷新配置列表")
                    Button { creatingProfile = true } label: { Label("新建配置", systemImage: "plus") }
                        .glassButton(prominent: true).disabled(draft.busy)
                        .appHelp("新建智能配置或自定义配置")
                }
                }
                if draft.changedOnDisk {
                    Notice(tone: DS.warn, icon: "doc.badge.ellipsis", title: "磁盘上的配置已更新", detail: "当前草稿已保留，载入磁盘版本前，可以复制草稿保留修改") {
                        Button("拷贝草稿") { copyText(draft.text) }.glassButton()
                        Button("载入磁盘版本") { confirmRestore = true }.glassButton(prominent: true)
                    }.padding(.horizontal, DS.gutter).padding(.bottom, 12)
                }
                HStack(alignment: .top, spacing: DS.gap) {
                    if geometry.size.width >= 940 {
                        ResizablePane(key: "config.profiles", defaultWidth: 260, range: 220...400, edge: .trailing) {
                            ConfigPageProfileList(busy: draft.busy, switchProfile: requestSwitch,
                                              edit: { profileEdit = $0 }, delete: { pendingDelete = $0 }, detach: { pendingDetach = $0 })
                        }
                    }
                    if textShown {
                        ConfigEditor(text: $draft.text, errorLine: draft.message.flatMap { $0.1 ? nil : Core.errorLine(in: $0.0) })
                            .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                            .glass()
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: DS.sectionGap) {
                                ProfileOverviewCard(text: draft.saved, scope: { scoping = core.activeProfileName },
                                                    detach: { pendingDetach = core.activeProfileName })
                                ProfilePartsList()
                            }
                            .padding(.bottom, DS.gutter)
                        }
                        .scrollIndicators(.automatic)
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, textShown ? 16 : 0)
                if textShown { HStack {
                    if let (msg, ok) = draft.message {
                        if ok {
                            Label(msg, systemImage: "checkmark.circle.fill").font(DS.bodyStrong).foregroundStyle(DS.ok)
                        } else {
                            ErrorText(raw: msg)
                        }
                    }
                    if draft.message == nil && draft.text != draft.saved {
                        Label("有未保存的修改", systemImage: "circle.fill").font(DS.bodyStrong).foregroundStyle(DS.warn)
                            .labelStyle(DotLabelStyle())
                    }
                    Spacer()
                    Button("还原") { confirmRestore = true }.disabled(draft.busy || (!draft.hasChanges && !draft.changedOnDisk)).appHelp(draft.text == draft.saved ? "没有修改可还原" : "放弃修改，恢复到磁盘上的版本")
                    Button(draft.busy ? "正在检查…" : "检查") { run(save: false) }.disabled(draft.busy)
                    Button(draft.busy ? "正在处理…" : core.state == .running ? "保存并应用" : "保存") { run(save: true) }.keyboardShortcut("s").disabled(draft.busy || !core.canChangeProfile || draft.text == draft.saved || draft.changedOnDisk)
                        .appHelp(draft.text == draft.saved ? "没有修改需要保存" : "检查通过后保存，并让运行中的内核重新加载 (⌘S)")
                        .glassButton(prominent: true)
                }
                .glassButton()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { core.refreshProfiles(); load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            core.refreshProfiles()
            if !draft.busy { load() }
        }
        // Validation feedback belongs to the submitted version of the text.
        .onChange(of: draft.text) { if !draft.busy { draft.message = nil } }
        .confirmationDialog("放弃未保存的修改", isPresented: $confirmRestore) {
            Button("载入磁盘版本", role: .destructive) {
                do { draft.restore(try String(contentsOfFile: core.configPath, encoding: .utf8)) }
                catch { draft.message = ("无法读取配置：\(error.localizedDescription)", false) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("切换配置会放弃当前未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换到「\(name)」", role: .destructive) { draft.restore(draft.saved); switchProfile(name) }
                Button("复制草稿并切换到「\(name)」") { switchProfile(name, copyingDraft: true) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("复制草稿会覆盖目标配置，原配置文件保持不变")
        }
        .confirmationDialog(pendingDetachIsSmart ? String(format: L("取消「%@」的托管"), pendingDetach ?? "") : "「\(pendingDetach ?? "")」停止跟随来源", isPresented: Binding(
            get: { pendingDetach != nil }, set: { if !$0 { pendingDetach = nil } })) {
            if let name = pendingDetach {
                Button(pendingDetachIsSmart ? L("取消托管") : L("停止跟随")) {
                    pendingDetach = nil
                    Task { do { try await core.detachProfile(name) } catch { core.fail(L("取消托管"), error) } }
                }
            }
            Button("取消", role: .cancel) { pendingDetach = nil }
        } message: {
            Text(pendingDetachIsSmart
                 ? L("策略组和规则将写入这份配置，转为自定义配置后可自由修改，但不再随模板更新。节点和节点选择保持不变。此操作无法撤销")
                 : L("策略组和规则将转为本地条目，可自由编辑，但不再随来源更新。节点仍随订阅更新，节点选择保持不变。此操作无法撤销"))
        }
        .confirmationDialog("删除「\(pendingDelete ?? "")」", isPresented: Binding(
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
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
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
                    try await core.renameProfile(source, to: name)
                    // Renaming the active file preserves its unsaved editor contents.
                    if active { draft.path = core.configPath }
                }
            }
        }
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
        let submitted = draft.text
        let expected = draft.saved
        draft.busy = true
        draft.message = nil
        Task {
            defer { draft.busy = false }
            if save {
                let error = await core.saveConfig(submitted, expected: expected)
                let disk = core.readConfig()
                if disk == submitted { draft.saved = submitted }
                draft.changedOnDisk = disk != draft.saved
                draft.message = error.map { ($0, false) } ?? (draft.text == submitted
                    ? (core.state == .running ? "已保存并应用" : "已保存") : "已保存提交的版本，仍有新的修改", true)
            } else {
                let error = await core.validate(submitted)
                if draft.text == submitted { draft.message = error.map { ($0, false) } ?? ("配置有效", true) }
            }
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

/// A small coloured dot before a label, for states such as "unsaved".
struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) { configuration.icon.font(DS.footnote); configuration.title }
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
            self?.needsDisplay = true
        }
    }
    private var changeObserver: NSObjectProtocol?
    deinit { if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) } }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// TextKit lays out visual fragments, while numbers belong to logical lines.
    /// Start at each logical line's UTF-16 offset and use only its first fragment.
    static func markers(in tv: NSTextView) -> [(number: Int, rect: NSRect)] {
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return [] }
        lm.ensureLayout(for: tc)
        let text = tv.string as NSString
        var markers: [(number: Int, rect: NSRect)] = []
        var index = 0
        while index < text.length {
            let glyph = lm.glyphIndexForCharacter(at: index)
            let fragment = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            markers.append((markers.count + 1, fragment.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
            index = NSMaxRange(text.lineRange(for: NSRange(location: index, length: 0)))
        }
        if text.length == 0 || text.hasSuffix("\n") || text.hasSuffix("\r") {
            markers.append((markers.count + 1, lm.extraLineFragmentRect.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
        }
        return markers
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(DS.ink3)]
        for marker in Self.markers(in: tv) where marker.rect.intersects(tv.visibleRect) {
            // Convert the whole fragment, including the text inset and scroll offset.
            let fragment = convert(marker.rect, from: tv)
            let label = "\(marker.number)" as NSString
            var a = attrs
            if marker.number == errorLine {
                a[.foregroundColor] = NSColor(DS.fail)
                a[.font] = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
            }
            let size = label.size(withAttributes: a)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8,
                                   y: fragment.minY + (fragment.height - size.height) / 2), withAttributes: a)
        }
    }
}

/// Config text editor with quiet syntax colouring: section headers in the accent,
/// keys and rule types in emphasis, values in secondary ink, comments faded.
struct ConfigEditor: NSViewRepresentable {
    @Binding var text: String
    /// A line `sluice check` rejected: tinted red, numbered red in the gutter, and scrolled into view.
    var errorLine: Int?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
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
        if context.coordinator.shownError != errorLine {
            context.coordinator.shownError = errorLine
            Coordinator.markError(errorLine, in: tv)
            (scroll.verticalRulerView as? LineNumberRuler)?.errorLine = errorLine
            scroll.verticalRulerView?.needsDisplay = true
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ConfigEditor
        var shownError: Int?
        init(_ parent: ConfigEditor) { self.parent = parent }

        static func markError(_ line: Int?, in tv: NSTextView) {
            guard let lm = tv.layoutManager else { return }
            let s = tv.string as NSString
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: s.length))
            guard let line, line >= 1 else { return }
            var n = 1, location = 0
            while n < line && location < s.length {
                location = NSMaxRange(s.lineRange(for: NSRange(location: location, length: 0)))
                n += 1
            }
            guard n == line, location <= s.length else { return }
            let range = s.lineRange(for: NSRange(location: location, length: 0))
            lm.addTemporaryAttribute(.backgroundColor, value: NSColor(DS.fail).withAlphaComponent(0.16), forCharacterRange: range)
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
                    storage.addAttribute(.foregroundColor, value: NSColor(DS.ink3), range: range)
                } else if t.hasPrefix("["), t.hasSuffix("]") {
                    storage.addAttributes([.font: header, .foregroundColor: NSColor(DS.accent)], range: range)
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
    let switchProfile: (String) -> Void
    let edit: (ProfileEdit) -> Void
    let delete: (String) -> Void
    var detach: (String) -> Void = { _ in }
    @State private var scoping: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("全部配置").font(DS.heading)
                .appHelp(L("文件夹中的 .conf 配置会自动加入列表。切换时恢复该配置的节点选择，监听地址或增强模式变化时会重启内核"))
            ScrollView {
                VStack(spacing: 4) {
                    if core.profileNames.isEmpty {
                        Text("没有可用的本地配置，请检查配置文件夹后刷新列表")
                            .font(DS.body).foregroundStyle(DS.ink2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(core.profileNames, id: \.self) { name in
                        let active = name == core.activeProfileName
                        HStack(spacing: 8) {
                            Button { switchProfile(name) } label: {
                                HStack(spacing: 12) {
                                    let kind = core.profileKinds[name] ?? .custom
                                    ProfileBadge(kind: kind, size: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 8) {
                                            Text(name).font((active ? DS.bodyStrong : DS.body)).lineLimit(1)
                                            if active { Image(systemName: "checkmark").font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.accent) }
                                        }
                                        Text(kind.caption)
                                            .font(DS.footnote).foregroundStyle(DS.ink3)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(busy || !core.canChangeProfile)
                            .accessibilityLabel("\(name)\(active ? "，当前使用" : "，切换配置")")
                            .appHelp(L("单击配置名称即可切换"))
                            Menu {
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
                                Button("删除…", role: .destructive) { delete(name) }.disabled(active)
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .roundMenu()
                            .actionHelp("配置操作", detail: "复制、重命名或删除本地配置")
                            .disabled(busy)
                            .accessibilityLabel("\(name) 的操作")
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .rowHighlight(selected: active, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    }
                }
            }.scrollBarRoom()
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .card()
        .frame(maxWidth: .infinity)
        .sheet(isPresented: Binding(get: { scoping != nil }, set: { if !$0 { scoping = nil } })) {
            if let scoping { NodeScopeSheet(profile: scoping) }
        }
    }
}


/// Where each part of the profile is changed: one grouped list, every row opens its page.
struct ProfilePartsList: View {
    private let parts: [(Pane, String)] = [
        (.policy, "出站模式、策略组与节点选择"), (.rule, "自上而下匹配，命中即停止"), (.nodes, "订阅、手动节点与链路"),
        (.dns, "DNS 服务器、静态域名与 DNS 规则"), (.ruleSets, "规则引用的规则集"), (.modules, "叠加在这份配置前面的模块"),
        (.scripts, "请求、响应与定时脚本"), (.rewrite, "URL 重写、改写请求与 HTTPS 解密"), (.service, "监听端口、局域网共享与网关模式"),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("配置内容").font(DS.heading)
            VStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    if index > 0 { Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 32) }
                    PartRow(pane: part.0, detail: part.1)
                }
            }
            .glass()
        }
    }

    private struct PartRow: View {
        let pane: Pane
        let detail: String
        @State private var hovering = false
        var body: some View {
            Button { AppWindows.showPane?(pane) } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: pane.icon, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L(pane.title)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                        Text(L(detail)).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if Pane.advanced.contains(pane) {
                        Text("高级").font(DS.footnote).foregroundStyle(DS.ink3)
                    }
                    Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink3)
                }
                .padding(.horizontal, 12).padding(.vertical, 12)
                .contentShape(Rectangle())
                .rowHighlight(selected: false, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}
