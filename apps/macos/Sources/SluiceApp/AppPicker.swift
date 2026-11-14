import AppKit
import SwiftUI

extension GuardableApp {
    nonisolated(unsafe) private static var installedCache: [GuardableApp]?
    private static let installedLock = NSLock()

    /// Apps in the usual application folders (and one folder deep, for suites), by name.
    /// Read once per launch, off the main thread.
    static func installed() async -> [GuardableApp] {
        installedLock.lock()
        if let cached = installedCache { installedLock.unlock(); return cached }
        installedLock.unlock()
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
        installedLock.lock(); installedCache = found; installedLock.unlock()
        return found
    }

    /// Whether the app matches a search by name or bundle identifier.
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || name.localizedCaseInsensitiveContains(query) || bundleID.localizedCaseInsensitiveContains(query)
    }
}

/// Choosing apps: a searchable grid of running apps, then installed ones, in a popover that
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
            VStack(alignment: .leading, spacing: 10) {
                Text(L(title)).font(DS.heading)
                SearchField(prompt: L("搜索应用名称"), text: $query, width: nil)
                    .onSubmit {
                        // Return picks the first match when picking one app.
                        if !multiple, let first = (runningShown + installedShown).first(where: { !taken.contains($0.bundleID) }) { done([first]) }
                    }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !runningShown.isEmpty { section("正在运行", runningShown) }
                    if !installedShown.isEmpty { section("已安装", installedShown) }
                    if loading && installedShown.isEmpty {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在读取已安装的应用…").font(DS.small).foregroundStyle(DS.ink3) }
                    } else if runningShown.isEmpty && installedShown.isEmpty {
                        Text(L("没有名称包含“\(query)”的应用")).font(DS.small).foregroundStyle(DS.ink3)
                            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 30)
                    }
                }
                .padding(16)
            }
            Divider()
            HStack(spacing: 10) {
                Button {
                    if let app = EgressGuardView.pickApp() { multiple ? toggle(app) : done([app]) }
                } label: { Label("其他位置的应用…", systemImage: "folder") }
                    .buttonStyle(.plain).font(DS.small).foregroundStyle(DS.accent)
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                if multiple {
                    Button(selected.isEmpty ? L("添加") : L("添加 \(selected.count) 个应用")) { done(selected) }
                        .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 480, height: 540)
        .task {
            running = GuardableApp.running()
            installed = await GuardableApp.installed()
            loading = false
        }
    }

    private func section(_ title: String, _ apps: [GuardableApp]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(title)).font(DS.smallStrong).foregroundStyle(DS.ink3)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 120), spacing: 6)], spacing: 6) {
                ForEach(apps) { app in tile(app) }
            }
        }
    }

    private func tile(_ app: GuardableApp) -> some View {
        let isTaken = taken.contains(app.bundleID)
        let isSelected = selected.contains(app)
        return Button {
            if multiple { toggle(app) } else { done([app]) }
        } label: {
            VStack(spacing: 6) {
                Image(nsImage: AppLookup.icon(app.path)).resizable().frame(width: 36, height: 36)
                Text(verbatim: app.name).font(DS.caption).foregroundStyle(DS.ink).lineLimit(2).multilineTextAlignment(.center)
                    .frame(height: 30, alignment: .top)
            }
            .frame(maxWidth: .infinity).padding(.top, 10).padding(.horizontal, 4).padding(.bottom, 4)
            .background(isSelected ? DS.accentWash : Color.clear, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                .strokeBorder(isSelected ? DS.accent.opacity(0.45) : Color.clear, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if isSelected || isTaken {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(isTaken ? DS.ink3 : DS.accent)
                        .padding(5)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        }
        .buttonStyle(AppTileStyle())
        .disabled(isTaken)
        .opacity(isTaken ? 0.45 : 1)
        .help(isTaken ? L("已在守护中") : app.bundleID)
        .animation(DS.spring, value: isSelected)
    }

    private func toggle(_ app: GuardableApp) {
        if let index = selected.firstIndex(of: app) { selected.remove(at: index) } else { selected.append(app) }
    }
}

/// A quiet hover wash for picker tiles.
private struct AppTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Tile(configuration: configuration) }
    private struct Tile: View {
        let configuration: Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .background(DS.well.opacity(hovering ? 1 : 0), in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.15), value: hovering)
                .animation(DS.spring, value: configuration.isPressed)
        }
    }
}
