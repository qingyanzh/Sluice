import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// The config's structure as the path traffic takes: subscriptions supply nodes,
/// groups choose among them, rules hand traffic to groups, FINAL catches the rest.
/// Each step opens its editor below; 文本 is the whole file.
struct ConfigFlow: View {
    let document: StructuredConfig
    @Binding var selection: String

    var body: some View {
        let rules = document.rules.filter { !$0.value.isFinal }.count
        let fallback = document.rules.first { $0.value.isFinal }?.value.policy
        // Always one row that fits the pane: steps share the width, and when it runs short the
        // icon tiles drop away and labels truncate, instead of the row scrolling sideways.
        ViewThatFits(in: .horizontal) {
            row(rules: rules, fallback: fallback, compact: false)
            row(rules: rules, fallback: fallback, compact: true)
        }
        .frame(height: 48)
    }

    private func row(rules: Int, fallback: String?, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            step("订阅", icon: "link", value: "\(document.subscriptionNames.count) 个", note: "提供节点", tab: "订阅", compact: compact)
            arrow
            step("策略组", icon: "square.stack.3d.up", value: "\(document.strategyGroups.count) 个", note: "挑选节点", tab: "策略组", compact: compact)
            arrow
            step("规则", icon: "list.bullet", value: "\(rules) 条", note: "分配流量", tab: "规则", compact: compact)
            arrow
            step("默认出口", icon: "flag.checkered", value: fallback.map(subscriptionShortLabel) ?? "未设置", note: "未命中规则时", tab: "规则", compact: compact)
            Spacer(minLength: compact ? 6 : 12)
            Button { withAnimation(DS.spring) { selection = "文本" } } label: {
                Label("文本", systemImage: "doc.plaintext")
            }
            .glassButton(prominent: false)
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(selection == "文本" ? DS.accent : .clear, lineWidth: 1.5))
            .help("直接编辑整个配置文件")
            .fixedSize()
        }
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(DS.ink3)
    }

    private func step(_ title: String, icon: String, value: String, note: String, tab: String, compact: Bool) -> some View {
        let on = selection == tab && (title != "默认出口")
        return Button { withAnimation(DS.spring) { selection = tab } } label: {
            HStack(spacing: 10) {
                if !compact {
                    Image(systemName: icon).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(on ? .white : DS.accent)
                        .frame(width: 28, height: 28)
                        .background(on ? DS.accent : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .glassTile(in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(DS.caption).foregroundStyle(DS.ink2)
                    Text(value).font(DS.labelStrong.monospacedDigit()).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10).frame(height: 44)
            .frame(minWidth: compact ? 72 : 118, maxWidth: compact ? .infinity : nil, alignment: .leading)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .rowHighlight(selected: on, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(title)：\(note)")
    }
}

struct ConfigView: View {
    @EnvironmentObject var core: Core
    @ObservedObject var draft: ConfigDraft
    @State private var confirmRestore = false
    @State private var pendingSwitch: String?
    @State private var pendingDelete: String?
    @State private var profileEdit: ProfileEdit?
    @State private var importingProfile = false
    @State private var managingProfiles = false

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                let name = URL(fileURLWithPath: core.configPath).lastPathComponent
                PaneHeader(title: "配置", subtitle: draft.text == draft.saved ? "\(name) · 已保存" : "\(name) · 有未保存的修改") {
                    // Which profile, on the left, when the window is too narrow for the profile list.
                    if geometry.size.width < 940 {
                        // A glass menu like its neighbours, not the accent-filled system pop-up.
                        let profileSelection = Binding(get: { core.activeProfileName ?? core.profileNames.first ?? "" }, set: requestSwitch)
                        Menu {
                            Picker("当前配置", selection: profileSelection) {
                                ForEach(core.profileNames, id: \.self) { Text($0).tag($0) }
                            }.pickerStyle(.inline).labelsHidden()
                        } label: { Text(profileSelection.wrappedValue) }
                        .glassMenu()
                        .accessibilityLabel("当前配置")
                        Button("管理配置…") { managingProfiles = true }.glassButton()
                            .popover(isPresented: $managingProfiles) {
                                ConfigProfileList(busy: draft.busy, switchProfile: { managingProfiles = false; requestSwitch($0) },
                                                  edit: { managingProfiles = false; profileEdit = $0 }, delete: { pendingDelete = $0 })
                                    .frame(width: 280, height: 420).padding(12)
                            }
                    }
                } trailing: {
                    Button("导入配置…") { importingProfile = true }.glassButton().disabled(draft.busy)
                        .help("导入配置文件或地址，创建一份新的本地配置")
                    Button("新建配置…") { profileEdit = .create }.glassButton().disabled(draft.busy)
                        .help("复制当前配置为一份新配置，便于分场景切换")
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }.glassButton()
                }
                if draft.changedOnDisk {
                    Notice(tone: DS.warn, icon: "doc.badge.ellipsis", title: "磁盘上的配置已更新", detail: "当前草稿已保留，载入磁盘版本前，可以复制草稿保留修改") {
                        Button("复制草稿") { copyText(draft.text) }.glassButton()
                        Button("载入磁盘版本") { confirmRestore = true }.glassButton(prominent: true)
                    }.padding(.horizontal, DS.gutter).padding(.bottom, 12)
                }
                ConfigFlow(document: draft.document, selection: $draft.editorMode)
                    .padding(.horizontal, DS.gutter).padding(.bottom, 14)
                HStack(alignment: .top, spacing: DS.gap) {
                    if geometry.size.width >= 940 {
                        ResizablePane(key: "config.profiles", defaultWidth: 260, range: 220...400, edge: .trailing) {
                            ConfigProfileList(busy: draft.busy, switchProfile: requestSwitch,
                                              edit: { profileEdit = $0 }, delete: { pendingDelete = $0 })
                        }
                    }
                    Group {
                        if draft.editorMode == "文本" {
                            ConfigEditor(text: $draft.text, errorLine: draft.message.flatMap { $0.1 ? nil : Core.errorLine(in: $0.0) })
                                .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                                .glass()
                        } else if draft.editorMode == "订阅" {
                            SubscriptionsEditor(text: $draft.text).disabled(draft.busy)
                        } else {
                            StructuredConfigEditors(text: $draft.text, section: draft.editorMode == "规则" ? "Rule" : "Proxy Group", parsedDocument: draft.document)
                                .disabled(draft.busy)
                        }
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, 16)
                HStack {
                    if let (msg, ok) = draft.message {
                        if ok {
                            Label(msg, systemImage: "checkmark.circle.fill").font(DS.smallStrong).foregroundStyle(DS.ok)
                        } else {
                            ErrorText(raw: msg)
                        }
                    }
                    if draft.message == nil && draft.text != draft.saved {
                        Label("有未保存的修改", systemImage: "circle.fill").font(DS.smallStrong).foregroundStyle(DS.warn)
                            .labelStyle(DotLabelStyle())
                    }
                    Spacer()
                    Button("还原") { confirmRestore = true }.disabled(draft.busy || (!draft.hasChanges && !draft.changedOnDisk)).help(draft.text == draft.saved ? "没有修改可还原" : "放弃修改，恢复到磁盘上的版本")
                    Button(draft.busy ? "检查中…" : "检查") { run(save: false) }.disabled(draft.busy)
                    Button(draft.busy ? "处理中…" : core.state == .running ? "保存并应用" : "保存") { run(save: true) }.keyboardShortcut("s").disabled(draft.busy || !core.canChangeProfile || draft.text == draft.saved || draft.changedOnDisk)
                        .help(draft.text == draft.saved ? "没有修改需要保存" : "检查通过后保存，并让运行中的内核重新加载 (⌘S)")
                        .glassButton(prominent: true)
                }
                .glassButton()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { core.refreshProfiles(); load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            core.refreshProfiles()
            if !draft.busy { load() }
        }
        // Validation feedback belongs to the submitted version of the text.
        .onChange(of: draft.text) { if !draft.busy { draft.message = nil } }
        .confirmationDialog("放弃当前未保存的修改？", isPresented: $confirmRestore) {
            Button("载入磁盘版本", role: .destructive) {
                do { draft.restore(try String(contentsOfFile: core.configPath, encoding: .utf8)) }
                catch { draft.message = ("无法读取配置：\(error.localizedDescription)", false) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("切换配置会放弃当前未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换到「\(name)」", role: .destructive) { switchProfile(name) }
                Button("复制草稿并切换到「\(name)」") { switchProfile(name, copyingDraft: true) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("复制草稿会覆盖目标配置，原配置文件保持不变")
        }
        .confirmationDialog("删除「\(pendingDelete ?? "")」？", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            if let name = pendingDelete {
                Button("删除配置", role: .destructive) {
                    do { try core.deleteProfile(name) }
                    catch { core.lastActionError = error.localizedDescription }
                    pendingDelete = nil
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("配置文件将从本地永久删除")
        }
        .sheet(isPresented: $importingProfile) { IndependentProfileImportSheet() }
        .sheet(item: $profileEdit) { action in
            ProfileNameSheet(action: action) { name in
                switch action {
                case .create:
                    try core.createProfile(name: name, contents: draft.text)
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
        pendingSwitch = nil
        draft.busy = true
        Task {
            defer { draft.busy = false }
            do {
                if copyingDraft { try await core.copyDraftAndSwitch(to: name, text: submitted) }
                else { try await core.switchProfile(to: name) }
                draft.message = nil
                load()
            } catch {
                draft.message = (error.localizedDescription, false)
                core.lastActionError = error.localizedDescription
            }
        }
    }
}

/// A small coloured dot before a label, for states such as "unsaved".
struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.system(size: 6)); configuration.title }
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
