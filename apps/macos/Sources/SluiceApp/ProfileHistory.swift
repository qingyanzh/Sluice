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

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        return f
    }()

    /// Keeps `previous` as a version of `profile`, unless it is empty or the same as the
    /// latest kept version. Failing to keep it never stops the save.
    @discardableResult
    static func record(previous: String, of profile: URL, now: Date = Date()) -> Entry? {
        guard !previous.isEmpty else { return nil }
        let folder = directory(for: profile)
        if let latest = entries(for: profile).first, (try? String(contentsOf: latest.url, encoding: .utf8)) == previous { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var name = stamp.string(from: now)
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
            guard let date = stamp.date(from: String(base.prefix(20))) else { return nil }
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

    /// Lines of `old` and `new` marked as kept, added or removed. Common lines at both ends are
    /// matched directly; the middle uses a longest-common-subsequence table when it is small
    /// enough, and is otherwise shown as removed then added.
    /// A version's name in the list, on one line: the day and the time, with the year only
    /// when it is not this one ("11月26日 晚上11:49:20").
    static func rowTitle(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day: Date.FormatStyle = sameYear ? .dateTime.month().day() : .dateTime.year().month().day()
        let time: Date.FormatStyle = .dateTime.hour().minute().second()
        return day.locale(locale).format(date) + " " + time.locale(locale).format(date)
    }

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

/// “历史版本”: the active profile's kept versions on the left, the difference from what is
/// saved now on the right, and a checked restore.
struct ProfileHistorySheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ProfileHistory.Entry] = []
    @State private var selected: ProfileHistory.Entry?
    @State private var old = ""
    @State private var current = ""
    @State private var error: String?
    @State private var busy = false

    private var profile: URL { URL(fileURLWithPath: core.configPath) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "clock.arrow.circlepath", title: "历史版本",
                        detail: "每次在 Sluice 里保存配置前都会留下原来的版本，最多 50 个。恢复也会先留下当前版本，可以再恢复回来")
            if entries.isEmpty {
                Text("还没有历史版本：下次保存配置后会出现在这里").font(DS.small).foregroundStyle(DS.ink2)
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    List(entries, selection: Binding(get: { selected?.id }, set: { id in select(entries.first { $0.id == id }) })) { entry in
                        // One line per fact; the size follows the row's selection (white on blue).
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ProfileHistory.rowTitle(entry.date)).font(DS.label).monospacedDigit().lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)).font(DS.small)
                                .cellForeground(DS.ink2, soft: true)
                        }
                        .padding(.vertical, 2)
                        .tag(entry.id)
                    }
                    .frame(width: 236)
                    diffView
                }
                .frame(minHeight: 360)
            }
            SheetFooter(error: error, primary: busy ? "正在恢复…" : "恢复此版本", enabled: selected != nil && !busy && old != current,
                        cancel: { dismiss() }, action: restore)
        }
        .padding(DS.sheetInset)
        .frame(width: 820)
        .onAppear(perform: load)
    }

    private var diffView: some View {
        let lines = ProfileHistory.diff(old, current)
        let changed = lines.indices.filter { lines[$0].change != .same }
        // Changed lines with three lines of context around each, as `diff -U3` shows them.
        let shown = Set(changed.flatMap { max(0, $0 - 3)...min(lines.count - 1, $0 + 3) }).sorted()
        let (added, removed) = ProfileHistory.counts(lines)
        return VStack(alignment: .leading, spacing: 6) {
            Text(changed.isEmpty ? L("与当前配置相同") : String(format: L("恢复后：删去 %lld 行，加回 %lld 行"), added, removed))
                .font(DS.small).foregroundStyle(DS.ink2)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element) { position, index in
                        if position > 0, shown[position - 1] != index - 1 { Text("⋯").font(DS.codeSmall).foregroundStyle(DS.ink3) }
                        // The diff reads from the old version to the current one; restoring undoes it.
                        let line = lines[index]
                        Text((line.change == .added ? "+ " : line.change == .removed ? "− " : "  ") + line.text)
                            .font(DS.codeSmall)
                            .foregroundStyle(line.change == .same ? DS.ink2 : DS.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.change == .added ? DS.ok.opacity(0.12) : line.change == .removed ? DS.fail.opacity(0.12) : .clear)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func load() {
        current = core.readConfig()
        entries = ProfileHistory.entries(for: profile)
        select(entries.first)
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
