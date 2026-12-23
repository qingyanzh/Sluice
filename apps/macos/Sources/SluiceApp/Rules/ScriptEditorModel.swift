import Foundation
import SwiftUI

/// What the script editor is asked to open.
struct ScriptEditorRequest: Identifiable, Equatable {
    enum Subject: Equatable {
        case new(ScriptKind)
        case fromRequest(ScriptFromRequest)
        /// One of the profile's scripts.
        case profile(String)
        /// A module's: read here, changed in a copy.
        case module(ScriptStatus)
    }
    let id = UUID()
    let subject: Subject
    /// The run whose record to show (`ScriptRunStatus.key`), and the source line to go to.
    var run: UInt64?
    var line: Int?
    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// What the editor needs of the app, so its rules are tested without a core.
@MainActor struct ScriptEditorServices {
    /// The profile the script belongs to: the one in use when the editor opened.
    var profile: String
    /// The profile in use now, which the menu bar can change while the editor is open.
    var current: () -> String
    /// The text of `profile`, whichever is in use.
    var readConfig: () -> String
    /// Every script's name, a module's too.
    var names: () -> Set<String>
    var check: (_ line: String, _ source: String) async -> ScriptCheck?
    var trial: (_ line: String, _ source: String, _ sample: ScriptSample, _ network: Bool, _ limit: TimeInterval) async throws -> ScriptTrial
    /// Saves the profile's text over the one given; the reason when it was not saved or not applied.
    var save: (_ text: String, _ over: String, _ undo: String) async -> String?
    /// Has the core read the scripts' files again.
    var reload: () async -> String?
    var remoteSource: (_ name: String) async throws -> String?

    static func live(_ core: Core) -> ScriptEditorServices {
        let profile = core.configPath
        let read = { (try? String(contentsOfFile: profile, encoding: .utf8)) ?? "" }
        return ScriptEditorServices(
            profile: profile, current: { core.configPath }, readConfig: read,
            names: { Set(core.scriptStatus.map(\.name)).union(ScriptProfile.entries(in: read()).map(\.name)) },
            check: {
                let answer = await core.checkScript($0, source: $1)
                // The window is drawn again with it, and a control pressed at that moment lost its
                // click (允许联网 just after typing, test VM): it waits for the button to come up.
                while NSEvent.pressedMouseButtons != 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                return answer
            },
            trial: { try await core.tryScript($0, source: $1, sample: $2, network: $3, limit: $4) },
            save: { text, over, undo in
                let error = await core.editScripts(text, of: over, undo: undo)
                await core.refreshScripts()
                return error
            },
            reload: {
                guard core.state == .running else { return nil }
                do { try await core.reloadAndWait() } catch { return L("脚本已保存，但未能应用") + "\n" + error.localizedDescription }
                await core.refreshScripts()
                return nil
            },
            remoteSource: { name in
                guard core.state == .running, let api = core.api else { throw APIError(message: L("远程脚本的源码在内核运行时可查看")) }
                return try await api.scriptSource(name)
            })
    }
}

/// One script being edited: its entry in the profile, its source, and what trying it showed.
@Observable @MainActor final class ScriptEditorModel {
    enum Source: Equatable {
        case loading
        case ready
        case unavailable(String)
    }
    /// The file on disk is not the one the edits started from.
    enum Conflict: Equatable { case changed, exists }

    var script: ScriptDefinition
    var source: String { didSet { if source != oldValue { stoppedAtSyntax = false } } }
    var sample = ScriptSample()
    /// Whether trial runs may reach the network. Off until asked for, and never remembered.
    var network = false

    /// The profile's entry the edits started from; nil for a script not saved yet.
    private(set) var saved: ScriptDefinition?
    /// The file's text the edits started from; nil when there is no file yet.
    private(set) var base: String?
    private(set) var state: Source = .ready
    private(set) var isModule = false
    private(set) var conflict: Conflict?
    private(set) var check: ScriptCheck?
    private(set) var trial: ScriptTrial?
    private(set) var trialFailure: String?
    /// The source the last trial ran: a line it failed at means nothing in another.
    private var tried: String?
    private(set) var trying = false
    private(set) var saving = false
    private(set) var failure: String?
    /// Something that happened by itself or is worth knowing, not an error.
    private(set) var note: String?
    /// The last save stopped at a syntax error, which the person may save anyway.
    private(set) var stoppedAtSyntax = false
    /// The line the code editor should go to; a new value each time it is asked for.
    private(set) var jump: (line: Int, count: Int)?
    /// The template the source still is, so another kind brings its own.
    private var untouched: String?
    private let services: ScriptEditorServices
    private var running: Task<Void, Never>?

    init(_ request: ScriptEditorRequest, services: ScriptEditorServices) {
        self.services = services
        script = ScriptDefinition(name: "", kind: .httpRequest)
        source = ""
        switch request.subject {
        case .new(let kind):
            script = ScriptTemplates.definition(kind, name: Self.free(L("新脚本"), among: services.names()))
            source = ScriptTemplates.source(kind)
            untouched = source
        case .fromRequest(let made):
            script = made.script
            script.name = Self.free(made.script.name, among: services.names())
            source = made.source
            sample = made.sample
            note = made.note
        case .profile(let name):
            sample.url = ScriptProfile.definition(name, in: services.readConfig())?["pattern"].flatMap(ScriptSample.address(matching:)) ?? sample.url
            let entry = ScriptProfile.definition(name, in: services.readConfig())
            script = entry ?? ScriptDefinition(name: name, kind: .httpRequest)
            saved = entry
            state = entry == nil ? .unavailable(L("配置中已没有此脚本")) : .loading
        case .module(let status):
            script = ScriptDefinition(status: status)
            isModule = true
            state = .loading
        }
        if let kept = Self.samples[sampleKey], !isNew { sample = kept }
        if let line = request.line { jump = (line, 1) }
    }

    /// The samples scripts were last tried on, for as long as the app runs: a captured request may
    /// hold cookies, so they are not written to disk.
    private static var samples: [String: ScriptSample] = [:]
    private var sampleKey: String { services.profile + "\n" + script.name }
    private func remember() {
        if Self.samples.count >= 20 { Self.samples.removeAll() }
        Self.samples[sampleKey] = sample
    }

    static func free(_ name: String, among taken: Set<String>) -> String {
        taken.contains(name) ? (2...).lazy.map { "\(name) \($0)" }.first { !taken.contains($0) }! : name
    }

    // MARK: what can be done

    var isNew: Bool { saved == nil && !isModule }
    /// The source is only shown: the core downloads a remote script again, and a module's file is the module's.
    var sourceReadOnly: Bool { isModule || script.isRemote || state != .ready }
    /// Edits not saved yet. A new script counts once it is more than its template.
    var dirty: Bool {
        if isModule { return false }
        if isNew { return untouched != source || script != ScriptTemplates.definition(script.kind, name: script.name) }
        return script != saved || sourceChanged
    }
    private var sourceChanged: Bool { !sourceReadOnly && source != base }
    private var others: Set<String> { services.names().subtracting([saved?.name].compactMap { $0 }) }
    var nameProblem: String? { ScriptDefinition.problem(name: script.name, others: others) }
    /// What is wrong with an option, for beside its field.
    func problem(_ option: String) -> String? {
        if script.unwritable == option { return L("不能包含换行，或与逗号同时出现的英文双引号") }
        guard let check, check.option == option else { return nil }
        // The core wants a file; without one here it is made when saving.
        return option == "script-path" ? nil : check.optionMessage
    }
    /// A refusal that belongs to no field.
    var otherProblem: String? {
        guard let check, let error = check.error, check.option.map({ !Self.fields.contains($0) }) ?? true else { return nil }
        return error
    }
    private static let fields: Set = ["name", "script-path", "pattern", "cronexp", "event-name", "timeout", "max-size", "argument", "script-update-interval"]
    private var optionsFit: Bool { script.unwritable == nil && accepted }
    /// The core has nothing against the entry it was last asked about. A missing file is no objection.
    private var accepted: Bool { check?.error == nil || check?.option == "script-path" }
    var canSave: Bool { !saving && !isModule && state != .loading && nameProblem == nil && optionsFit && (dirty || isNew) }
    var canTry: Bool { !trying && !source.isEmpty && optionsFit && sample.problem(for: script.kind) == nil }

    /// The entry as the core is asked about it: with the name and file it will have.
    private var line: String {
        var asked = script
        if asked.name.trimmingCharacters(in: .whitespaces).isEmpty || nameProblem != nil { asked.name = "script" }
        if asked.path.isEmpty { asked.path = ScriptFiles.vacant(for: asked.name, beside: services.profile) }
        return asked.line
    }

    // MARK: the source

    /// Reads the source the editor opens with.
    func load() async {
        guard state == .loading else { return }
        if script.isRemote || (isModule && file.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true) {
            await loadRemote()
        } else {
            readFile()
        }
        if let line = jump?.line { go(to: line) }
    }
    private func loadRemote() async {
        do {
            guard let text = try await services.remoteSource(script.name) else { state = .unavailable(L("内核还没有下载到此脚本")); return }
            source = text
            state = .ready
        } catch { state = .unavailable(error.localizedDescription) }
    }
    private var file: URL? { ScriptFiles.url(script.path, beside: services.profile) }
    private func readFile() {
        guard let file else { state = .unavailable(ScriptFiles.Failure.missing.localizedDescription); return }
        do {
            let text = try ScriptFiles.read(file)
            source = text; base = text; untouched = nil; conflict = nil
            state = .ready
        } catch ScriptFiles.Failure.missing where saved != nil {
            // Written again when saved.
            source = ""; base = nil; state = .ready
            note = L("找不到脚本文件，保存后将重新创建")
        } catch { state = .unavailable(error.localizedDescription) }
    }

    /// Another program may have written the file: taken as it is when nothing here was edited,
    /// said when something was. Never written over unasked.
    func compareWithDisk() {
        guard state == .ready, !saving, !script.isRemote, !isModule, let base, let file, let disk = try? ScriptFiles.read(file), disk != base else { return }
        if source == base {
            source = disk; self.base = disk
            note = L("脚本文件已在别处修改，已载入新内容")
        } else if source == disk {
            self.base = disk; conflict = nil
        } else {
            // What was said before (the last change was loaded) is no longer so.
            conflict = .changed; note = nil
        }
    }
    func takeDisk() { readFile(); note = nil }
    /// Keeps the edits: the next save writes over what is on disk now.
    func keepEdits() {
        base = file.flatMap { try? ScriptFiles.read($0) }
        conflict = nil
    }

    /// Source that only this editor holds. A template nobody touched is nothing to lose.
    private var sourceUnsaved: Bool { sourceChanged && (untouched == nil || source != untouched) }
    /// The file chosen in place of unsaved source, until the person has answered.
    private(set) var replacement: URL?

    /// Points the script at a file already on this Mac and shows it; asks first when that would
    /// drop unsaved source.
    func use(file url: URL) {
        if sourceUnsaved { replacement = url } else { take(url) }
    }
    func answerReplacement(_ replace: Bool) {
        guard let url = replacement else { return }
        replacement = nil
        if replace { take(url) }
    }
    private func take(_ url: URL) {
        let folder = URL(fileURLWithPath: services.profile).deletingLastPathComponent().path + "/"
        script.path = url.path.hasPrefix(folder) ? String(url.path.dropFirst(folder.count)) : url.path
        readFile()
    }
    /// A copy of a remote or module script, in a file of its own from the next save on.
    func makeLocalCopy() {
        if isModule {
            script.name = Self.free(String(format: L("%@ 副本"), script.name), among: services.names())
            isModule = false
            note = L("已复制为本地脚本。原模块脚本仍会运行，需要时将其停用")
        } else {
            note = L("保存后改用本地副本，不再自动更新")
        }
        script.path = ""
        script["script-update-interval"] = nil
        base = nil; untouched = nil
        state = .ready
    }

    func setKind(_ kind: ScriptKind) {
        guard kind != script.kind else { return }
        let fresh = ScriptTemplates.definition(kind, name: script.name)
        script.kind = kind
        for key in ["pattern", "cronexp", "event-name", "requires-body"] where script[key] == nil { script[key] = fresh[key] }
        if source == untouched {
            source = ScriptTemplates.source(kind)
            untouched = source
        }
        trial = nil; trialFailure = nil
    }

    // MARK: checking, trying, saving

    /// What the checks depend on.
    var checked: [String] { [line, source] }
    func runCheck() async {
        let asked = checked
        guard state == .ready else { return }
        let answer = await services.check(asked[0], asked[1])
        // Typed on meanwhile: the next check answers for that.
        guard !Task.isCancelled, asked == checked else { return }
        check = answer
        if check?.syntax == nil { stoppedAtSyntax = false }
    }

    /// The line to mark: what cannot be read now, else where the source as it stands last failed.
    var errorLine: Int? { check?.syntax?.line ?? (tried == source ? trial?.run.line : nil) }

    func go(to line: Int) { jump = (line, (jump?.count ?? 0) + 1) }

    func tryOut() {
        guard canTry else { return }
        trying = true; trialFailure = nil
        if !isNew { remember() }
        let line = line, source = source, sample = sample, network = network
        let limit = Double(script["timeout"] ?? "") ?? ScriptDefinition.defaultTimeout
        running = Task {
            defer { trying = false; running = nil }
            do {
                let result = try await services.trial(line, source, sample, network, limit)
                trial = result
                tried = source
                if let line = result.run.line { go(to: line) }
            } catch {
                // Stopped: the answer of the run before is not this source's.
                trial = nil
                guard !Task.isCancelled else { return }
                trialFailure = error.localizedDescription
            }
        }
    }
    func stopTrial() { running?.cancel() }

    /// Writes the file, then the profile. The profile is checked by the core with the file in
    /// place, so a refusal puts the file back as it was. What is saved is what was there when it
    /// began: the editor stays usable meanwhile, and anything typed since stays, unsaved.
    @discardableResult func save(despiteSyntax: Bool = false) async -> Bool {
        guard canSave else { return false }
        let script = script, source = source, base = base, readOnly = sourceReadOnly, ready = state == .ready
        saving = true; failure = nil; note = nil
        defer { saving = false }
        check = await services.check(line, source) ?? check
        guard accepted else { return false }
        if !readOnly, !despiteSyntax, let syntax = check?.syntax {
            // Another source by now: not the one that may be saved anyway.
            stoppedAtSyntax = self.source == source
            if let line = syntax.line { go(to: line) }
            return false
        }
        stoppedAtSyntax = false
        // Saving goes to the profile in use, which another one may have become meanwhile.
        guard services.current() == services.profile else {
            let name = URL(fileURLWithPath: services.profile).deletingPathExtension().lastPathComponent
            failure = String(format: L("已切换到其他配置，脚本未保存。切换回“%@”后再保存"), name)
            return false
        }

        var entry = script
        entry.name = entry.name.trimmingCharacters(in: .whitespaces)
        if entry.path.isEmpty { entry.path = ScriptFiles.vacant(for: entry.name, beside: services.profile) }
        let config = services.readConfig()
        if let saved, ScriptProfile.definition(saved.name, in: config) != saved {
            failure = L("配置中的此脚本已被修改，关闭后重新打开")
            return false
        }
        let text = saved.map { ScriptProfile.replacing($0.name, with: entry, in: config) ?? config } ?? ScriptProfile.adding(entry, to: config)

        let file = ScriptFiles.url(entry.path, beside: services.profile)
        // A place without a file takes the source even when it was not edited (moved by its path).
        let vacant = file.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        let writes = !entry.isRemote && ready && (source != base || vacant)
        let before = file.flatMap { try? ScriptFiles.read($0) }
        if writes, let file {
            // One that cannot be read as a script is somebody else's file.
            let unreadable = before == nil && FileManager.default.fileExists(atPath: file.path)
            if unreadable || before != nil && before != base && before != source {
                conflict = base == nil ? .exists : .changed
                return false
            }
            do { try ScriptFiles.write(source, to: file) } catch { failure = error.localizedDescription; return false }
        }
        if text != config {
            let undo = saved == nil ? "添加脚本" : saved?.name != entry.name ? "重命名脚本" : "编辑脚本"
            failure = await services.save(text, config, undo)
            if failure != nil, services.readConfig() != text {
                if writes, let file {
                    if let before { try? ScriptFiles.write(before, to: file) } else { try? FileManager.default.removeItem(at: file) }
                }
                return false
            }
        } else if writes {
            failure = await services.reload()
        }
        // The name and place it was given, unless those are what was typed since.
        if self.script.name == script.name { self.script.name = entry.name }
        if self.script.path == script.path { self.script.path = entry.path }
        saved = entry; untouched = nil; conflict = nil
        self.base = entry.isRemote ? nil : source
        if entry.isRemote { await refreshRemote() }
        remember()
        return true
    }
    private func refreshRemote() async {
        guard let text = try? await services.remoteSource(script.name), script.isRemote else { return }
        source = text
        state = .ready
    }
}
