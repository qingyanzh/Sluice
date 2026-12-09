import AppKit
import SwiftUI

extension GuardableApp {
    nonisolated(unsafe) private static var installedCache: [GuardableApp]?
    private static let installedLock = NSLock()

    /// Apps in the usual application folders (and one folder deep, for suites), by name.
    /// Read once per launch, off the main thread.
    static func installed() async -> [GuardableApp] {
        if let cached = installedLock.withLock({ installedCache }) { return cached }
        let found = await Task.detached(priority: .userInitiated) { () -> [GuardableApp] in
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser.path
            let roots = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", home + "/Applications"]
            var urls: [URL] = []
            for root in roots {
                // Not `.skipsHiddenFiles`: it also drops the links to system apps such as Safari.
                guard let items = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil)
                    .filter({ !$0.lastPathComponent.hasPrefix(".") }) else { continue }
                for link in items {
                    // Safari and other system apps are symbolic links into the system volume.
                    let item = link.resolvingSymlinksInPath()
                    if item.pathExtension == "app" { urls.append(item); continue }
                    // A folder of apps (Adobe, Microsoft…), one level deep.
                    if let inner = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        urls += inner.filter { $0.pathExtension == "app" }
                    }
                }
            }
            var seen = Set<String>()
            let own = Bundle.main.bundleIdentifier?.lowercased()
            return urls.compactMap { url -> GuardableApp? in
                guard let id = Bundle(url: url)?.bundleIdentifier?.lowercased(), id != own, seen.insert(id).inserted else { return nil }
                return GuardableApp(bundleID: id, name: AppNames.appName(at: url), path: url.path)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }.value
        installedLock.withLock { installedCache = found }
        return found
    }

    /// Whether the app matches a search by name or bundle identifier.
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || name.localizedCaseInsensitiveContains(query) || bundleID.localizedCaseInsensitiveContains(query)
    }
}

/// A titled group of picker rows on a card, as settings groups are: rows divided by inset
/// hairlines. Pickers (apps, nodes) are pages in miniature and follow the same layers.
struct PickerSection<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L(title)).font(DS.bodyStrong).foregroundStyle(DS.ink2).lineLimit(1)
                Spacer(minLength: 6)
                if let trailing { trailing }
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
                _VariadicView.Tree(PickerDividedRows()) { content }
            }
            .groupedCard()
        }
    }
}

private struct PickerDividedRows: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        ForEach(children) { child in
            child
            if child.id != last { Divider().padding(.leading, 32).opacity(0.6) }
        }
    }
}

/// One choosable row: a leading image, a title and a detail, and the state at the end.
/// A quiet wash under the pointer, as settings rows have.
struct PickerRow<Leading: View>: View {
    let title: String
    var detail: String? = nil
    /// nil: a plain action row; true/false: a tick that is on or off.
    var ticked: Bool? = nil
    /// Already part of it: shown, fixed, and said so.
    var takenNote: String? = nil
    let action: () -> Void
    @ViewBuilder var leading: Leading
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                leading.frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(DS.body).foregroundStyle(takenNote == nil ? DS.ink : DS.ink3)
                        .lineLimit(1).truncationMode(.middle)
                    if let detail, !detail.isEmpty {
                        Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if let takenNote {
                    Text(L(takenNote)).font(DS.footnote).foregroundStyle(DS.ink3)
                } else if let ticked {
                    // A ticked app is selected: the accent through the system tint (design-system.md 6.4).
                    Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                        .font(DS.body).foregroundStyle(ticked ? AnyShapeStyle(.tint) : AnyShapeStyle(DS.ink3.opacity(0.7)))
                        .contentTransition(.symbolEffect(.replace))
                } else {
                    Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 38)
            .rowHighlight(selected: false, hovering: hovering && takenNote == nil, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(takenNote != nil)
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovering = inside } }
        .animation(DS.spring, value: ticked)
    }
}

/// Choosing apps: a searchable list of running apps, then installed ones, in a popover that
/// stays until you are done (a menu of apps closes as soon as the pointer strays). One
/// click picks an app; with `multiple`, apps are ticked and added together.
struct AppPicker: View {
    let title: String
    var multiple = false
    /// Apps already covered: shown, but not chosen again.
    var taken: Set<String> = []
    let done: ([GuardableApp]) -> Void

    @State private var query = ""
    @State private var running: [GuardableApp] = []
    @State private var installed: [GuardableApp] = []
    @State private var selected: [GuardableApp] = []
    @State private var loading = true

    var body: some View {
        let runningShown = running.filter { $0.matches(query) }
        let runningIDs = Set(running.map(\.bundleID))
        let installedShown = installed.filter { !runningIDs.contains($0.bundleID) && $0.matches(query) }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // The title is the search prompt: one line of chrome, more room for the list.
                SearchField(prompt: L(title), text: $query, width: nil)
                    .onSubmit {
                        // Return picks the first match when picking one app.
                        if !multiple, let first = (runningShown + installedShown).first(where: { !taken.contains($0.bundleID) }) { done([first]) }
                    }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if !runningShown.isEmpty { section("正在运行", runningShown) }
                    if !installedShown.isEmpty { section("已安装", installedShown) }
                    if loading && installedShown.isEmpty {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在读取已安装的应用").font(DS.body).foregroundStyle(DS.ink3) }
                            .padding(.horizontal, 4)
                    } else if runningShown.isEmpty && installedShown.isEmpty {
                        Text(L("没有找到“\(query)”")).font(DS.body).foregroundStyle(DS.ink3)
                            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 32)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            HStack(spacing: 12) {
                Button {
                    if let app = EgressGuardView.pickApp() { multiple ? toggle(app) : done([app]) }
                } label: { Label("其他位置…", systemImage: "folder") }
                    // Opens a file panel in place: a system push button, not accent words (design-system.md 6.1).
                    .glassButton()
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                if multiple {
                    Button(selected.isEmpty ? L("添加") : L("添加 \(selected.count) 个")) { done(selected) }
                        .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
                }
            }
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 12)
        }
        .frame(width: 420, height: 560)
        .background(DS.sheet)
        .task {
            running = GuardableApp.running()
            installed = await GuardableApp.installed()
            loading = false
        }
    }

    private func section(_ title: String, _ apps: [GuardableApp]) -> some View {
        PickerSection(title: title) {
            ForEach(apps) { app in
                PickerRow(title: app.name, detail: app.bundleID,
                          ticked: multiple ? selected.contains(app) : nil,
                          takenNote: taken.contains(app.bundleID) ? "已守护" : nil,
                          action: { multiple ? toggle(app) : done([app]) }) {
                    Image(nsImage: AppLookup.icon(app.path)).resizable()
                }
            }
        }
    }

    private func toggle(_ app: GuardableApp) {
        if let index = selected.firstIndex(of: app) { selected.remove(at: index) } else { selected.append(app) }
    }
}
