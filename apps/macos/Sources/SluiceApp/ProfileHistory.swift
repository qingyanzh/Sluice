import Foundation

/// Earlier versions of each profile, kept beside it so an edit that went wrong can be undone.
///
/// Every save made through Sluice (`Core.persistConfig`, `ProfileStore.replace`) first copies
/// the text being replaced to `.history/<profile file>/<time>.conf` in the profile folder. Up
/// to `limit` versions are kept per profile; restoring one is an ordinary checked save, which
/// keeps the version it replaces, so a restore can be undone the same way.
enum ProfileHistory {
    struct Entry: Identifiable, Equatable {
        let url: URL
        let date: Date
        let size: Int
        var id: URL { url }
    }

    static let limit = 50

    static func directory(for profile: URL) -> URL {
        profile.deletingLastPathComponent()
            .appendingPathComponent(".history", isDirectory: true)
            .appendingPathComponent(profile.lastPathComponent, isDirectory: true)
    }

    /// Keeps `previous` as a version of `profile`, unless it is empty or the same as the
    /// latest kept version. Failing to keep it never stops the save.
    @discardableResult
    static func record(previous: String, of profile: URL, now: Date = Date()) -> Entry? {
        guard !previous.isEmpty else { return nil }
        let folder = directory(for: profile)
        if let latest = entries(for: profile).first, (try? String(contentsOf: latest.url, encoding: .utf8)) == previous { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var name = MachineFormat.utcStamp(now)
            while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".conf").path) { name += "-1" }
            let url = folder.appendingPathComponent(name + ".conf")
            // The profile may hold node passwords: the copy is the owner's alone.
            guard FileManager.default.createFile(atPath: url.path, contents: Data(previous.utf8), attributes: [.posixPermissions: 0o600]) else { return nil }
            prune(folder: folder)
            return Entry(url: url, date: now, size: previous.utf8.count)
        } catch { return nil }
    }

    /// Kept versions, newest first.
    static func entries(for profile: URL) -> [Entry] {
        let folder = directory(for: profile)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".conf") }.compactMap { name -> Entry? in
            let base = String(name.dropLast(5))
            guard let date = MachineFormat.utcStamp(parsing: String(base.prefix(20))) else { return nil }
            let url = folder.appendingPathComponent(name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return Entry(url: url, date: date, size: size)
        }.sorted { $0.date != $1.date ? $0.date > $1.date : $0.url.lastPathComponent > $1.url.lastPathComponent }
    }

    private static func prune(folder: URL) {
        let profile = folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent)
        for old in entries(for: profile).dropFirst(limit) { try? FileManager.default.removeItem(at: old.url) }
    }

    // MARK: diff

    enum Change: Equatable { case same, added, removed }
    struct Line: Equatable { let change: Change; let text: String }

    /// What restoring `version` does to `current`: `.added` lines come back, `.removed` lines
    /// go. The window's summary, each row's count and the line marks all read this one
    /// direction, so a line never says "加回" above and "−" beside it.
    static func restoring(_ version: String, over current: String) -> [Line] {
        diff(current, version)
    }

    /// Versions grouped by day, newest day first, in the order given within a day.
    static func days(_ entries: [Entry], calendar: Calendar = .current) -> [(day: Date, entries: [Entry])] {
        var out: [(day: Date, entries: [Entry])] = []
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            if out.last?.day == day { out[out.count - 1].entries.append(entry) } else { out.append((day, [entry])) }
        }
        return out
    }

    /// A day's heading: 今天, 昨天, or the date with its weekday (and the year when it is not this one).
    static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return L("今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return L("昨天") }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        var style: Date.FormatStyle = sameYear ? .dateTime.month().day().weekday() : .dateTime.year().month().day().weekday()
        style.calendar = calendar; style.timeZone = calendar.timeZone
        return style.locale(locale).format(day)
    }

    /// A version's name inside its day: the time alone.
    static func timeTitle(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style: Date.FormatStyle = .dateTime.hour().minute().second()
        style.calendar = calendar; style.timeZone = calendar.timeZone
        return style.locale(locale).format(date)
    }

    /// One line on what a restore does, naming only the parts that happen.
    static func restoreSummary(added: Int, removed: Int) -> String {
        switch (added, removed) {
        case (0, 0): return L("与当前配置相同")
        case (_, 0): return String(format: L("恢复后增加 %lld 行"), added)
        case (0, _): return String(format: L("恢复后删除 %lld 行"), removed)
        default: return String(format: L("恢复后增加 %lld 行，删除 %lld 行"), added, removed)
        }
    }

    /// Lines of `old` and `new` marked as kept, added or removed. Common lines at both ends are
    /// matched directly; the middle uses a longest-common-subsequence table when it is small
    /// enough, and is otherwise shown as removed then added.
    static func diff(_ old: String, _ new: String, budget: Int = 4_000_000) -> [Line] {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let x = Array(a[head..<(a.count - tail)]), y = Array(b[head..<(b.count - tail)])
        var out = a[..<head].map { Line(change: .same, text: $0) }
        if x.count * y.count <= budget, !x.isEmpty, !y.isEmpty {
            var table = [[Int]](repeating: [Int](repeating: 0, count: y.count + 1), count: x.count + 1)
            for i in stride(from: x.count - 1, through: 0, by: -1) {
                for j in stride(from: y.count - 1, through: 0, by: -1) {
                    table[i][j] = x[i] == y[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
            var i = 0, j = 0
            while i < x.count, j < y.count {
                if x[i] == y[j] { out.append(Line(change: .same, text: x[i])); i += 1; j += 1 }
                else if table[i + 1][j] >= table[i][j + 1] { out.append(Line(change: .removed, text: x[i])); i += 1 }
                else { out.append(Line(change: .added, text: y[j])); j += 1 }
            }
            out += x[i...].map { Line(change: .removed, text: $0) } + y[j...].map { Line(change: .added, text: $0) }
        } else {
            out += x.map { Line(change: .removed, text: $0) } + y.map { Line(change: .added, text: $0) }
        }
        out += a[(a.count - tail)...].map { Line(change: .same, text: $0) }
        return out
    }

    /// Lines added and removed, for a one-line summary.
    static func counts(_ lines: [Line]) -> (added: Int, removed: Int) {
        (lines.filter { $0.change == .added }.count, lines.filter { $0.change == .removed }.count)
    }
}

import SwiftUI

/// “历史版本”: the active profile's kept versions on the left, grouped by day, each with what
/// restoring it would change; on the right that change line by line; then a checked restore.
/// Built from the sheet parts (docs/design-system.md 9.3): content on grouped cards,
/// rows selected with `rowHighlight`, never the system list's blue selection.
struct ProfileHistorySheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ProfileHistory.Entry] = []
    @State private var changes: [URL: (added: Int, removed: Int)] = [:]
    @State private var selected: ProfileHistory.Entry?
    @State private var hovered: URL?
    @State private var old = ""
    @State private var current = ""
    @State private var error: String?
    @State private var busy = false

    private var profile: URL { URL(fileURLWithPath: core.configPath) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(icon: "clock.arrow.circlepath", title: "历史版本",
                        detail: "每次保存配置前将保留原版本，最多 50 个。恢复前也将保留当前版本，可再次恢复",
                        trailing: entries.isEmpty ? nil : String(format: L("%lld 个版本"), entries.count))
            if entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath").font(DS.display).foregroundStyle(DS.iconRest)
                    Text("暂无历史版本，保存配置后将显示于此").font(DS.body).foregroundStyle(DS.ink2)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 32)
                .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            } else {
                HStack(alignment: .top, spacing: 12) {
                    versionList.frame(width: 232)
                    diffCard
                }
                .frame(maxHeight: .infinity)
            }
            if entries.isEmpty {
                // Nothing to restore: one button that closes it (as the references sheet).
                HStack {
                    Spacer()
                    Button("完成") { dismiss() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
                }
            } else {
                SheetFooter(error: error, primary: busy ? "正在恢复…" : "恢复此版本", enabled: selected != nil && !busy && old != current,
                            cancel: { dismiss() }, action: restore)
            }
        }
        
        // With nothing kept yet it is a small sheet that says so, not a 600 pt empty box (VM 12-15).
        .resizableSheet(width: entries.isEmpty ? 560 : 860, minWidth: entries.isEmpty ? 480 : 640,
                        minHeight: entries.isEmpty ? 240 : 460, idealHeight: entries.isEmpty ? 260 : 600)
        .onAppear(perform: load)
    }

    // MARK: versions

    private var versionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(ProfileHistory.days(entries), id: \.day) { day in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(ProfileHistory.dayTitle(day.day)).font(DS.bodyStrong).foregroundStyle(DS.ink).padding(.horizontal, 4)
                        VStack(spacing: 0) {
                            ForEach(Array(day.entries.enumerated()), id: \.element.id) { index, entry in
                                // No hairline against a lifted row: the highlight is its own edge.
                                if index > 0 {
                                    Divider().padding(.leading, 12)
                                        .opacity(lifted(day.entries[index - 1]) || lifted(entry) ? 0 : 0.6)
                                }
                                versionRow(entry)
                            }
                        }
                        .groupedCard()
                    }
                }
            }
            .padding(2)
        }
        .scrollIndicators(.automatic)
        .focusable()
        .focusEffectDisabled()
        // ↑/↓ moves through the versions, as in the rules list.
        .onMoveCommand { direction in
            guard let index = entries.firstIndex(where: { $0.id == selected?.id }) else { return }
            let next = direction == .up ? index - 1 : direction == .down ? index + 1 : index
            if entries.indices.contains(next) { select(entries[next]) }
        }
    }

    private func lifted(_ entry: ProfileHistory.Entry) -> Bool { entry.id == selected?.id || entry.id == hovered }

    private func versionRow(_ entry: ProfileHistory.Entry) -> some View {
        let isSelected = entry.id == selected?.id
        return Button { select(entry) } label: {
            HStack(spacing: 8) {
                Text(ProfileHistory.timeTitle(entry.date)).font(isSelected ? DS.bodyStrong : DS.body).monospacedDigit().lineLimit(1)
                Spacer(minLength: 6)
                ChangeCount(change: changes[entry.id])
            }
            .padding(.horizontal, 12).frame(minHeight: 34)
            .rowHighlight(selected: isSelected, hovering: hovered == entry.id, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in hovered = inside ? entry.id : (hovered == entry.id ? nil : hovered) }
    }

    // MARK: difference

    private var diffCard: some View {
        let lines = ProfileHistory.restoring(old, over: current)
        let changed = lines.indices.filter { lines[$0].change != .same }
        // Changed lines with three lines of context around each, as `diff -U3` shows them.
        let shown = Set(changed.flatMap { max(0, $0 - 3)...min(lines.count - 1, $0 + 3) }).sorted()
        let (added, removed) = ProfileHistory.counts(lines)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(ProfileHistory.restoreSummary(added: added, removed: removed)).font(DS.bodyStrong)
                Spacer(minLength: 8)
                if let selected {
                    Text(ProfileHistory.dayTitle(selected.date) + " " + ProfileHistory.timeTitle(selected.date))
                        .font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 36)
            Divider().opacity(0.6)
            if changed.isEmpty {
                Text("此版本与当前保存的配置相同，无需恢复").font(DS.body).foregroundStyle(DS.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element) { position, index in
                            if position > 0, shown[position - 1] != index - 1 {
                                Text("⋯").font(DS.codeSmall).foregroundStyle(DS.ink2).padding(.leading, 24).padding(.vertical, 2)
                            }
                            DiffLine(line: lines[index])
                        }
                    }
                    .padding(.vertical, 8)
                    .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupedCard()
    }

    private func load() {
        current = core.readConfig()
        entries = ProfileHistory.entries(for: profile)
        select(entries.first)
        let versions = entries.map(\.url), now = current
        Task.detached(priority: .userInitiated) {
            var found: [URL: (added: Int, removed: Int)] = [:]
            for url in versions {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                found[url] = ProfileHistory.counts(ProfileHistory.restoring(text, over: now))
            }
            let result = found
            await MainActor.run { if current == now { changes = result } }
        }
    }

    private func select(_ entry: ProfileHistory.Entry?) {
        selected = entry
        old = entry.flatMap { try? String(contentsOf: $0.url, encoding: .utf8) } ?? ""
        error = nil
    }

    private func restore() {
        let text = old, expected = current
        busy = true
        Task {
            defer { busy = false }
            // A normal checked save: the core validates it, and the current text is kept first.
            if let failure = await core.saveConfig(text, expected: expected) { error = failure; return }
            dismiss()
        }
    }
}

/// What restoring a version changes, at the end of its row: "+2 −1" (lines it brings back in
/// green, lines it removes in red), "相同" when nothing, nothing while it is being worked out.
private struct ChangeCount: View {
    let change: (added: Int, removed: Int)?
    var body: some View {
        HStack(spacing: 8) {
            if let change {
                if change.added == 0, change.removed == 0 {
                    Text("相同").foregroundStyle(DS.ink2)
                } else {
                    if change.added > 0 { Text(verbatim: "+\(change.added)").foregroundStyle(Verdict.ok.color) }
                    if change.removed > 0 { Text(verbatim: "−\(change.removed)").foregroundStyle(Verdict.problem.color) }
                }
            }
        }
        .font(DS.footnote.monospacedDigit())
    }
}

/// One line of a restore's difference: a sign column, then the text, on a faint wash of
/// its colour across the whole card when it changes.
private struct DiffLine: View {
    let line: ProfileHistory.Line
    var body: some View {
        let tone: Color? = line.change == .added ? Verdict.ok.color : line.change == .removed ? Verdict.problem.color : nil
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(verbatim: line.change == .added ? "+" : line.change == .removed ? "−" : "")
                .foregroundStyle(tone ?? DS.ink2)
                .frame(width: 30)
            // Long lines wrap inside the card rather than scrolling sideways.
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.change == .same ? DS.ink2 : DS.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 12)
        }
        .font(DS.codeSmall)
        .padding(.vertical, 2)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        // A changed line on neutral grey; its + or − in the change's colour says which (user 12-18:
        // no colour faded into a background).
        .background(tone == nil ? Color.clear : DS.quotaTrack)
    }
}
