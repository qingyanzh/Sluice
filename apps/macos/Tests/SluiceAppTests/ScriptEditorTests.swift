import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// A script's entry in the profile: edited option by option, moved, renamed and deleted.
final class ScriptDefinitionTests: XCTestCase {
    private let profile = """
    [General]
    [Script]
    # first
    A = type=http-request, pattern="^https://a\\.example/(x,y)", script-path=a.js, wake-system=true
    # second
    B = type=rule, script-path=b.js
    C = type=dns, script-path=c.js, enabled=false
    [Rule]
    # SCRIPT,B,DIRECT
    SCRIPT,B,Proxy
    AND,((script, B), (DOMAIN,b.example)),DIRECT
    SCRIPT,Bee,Proxy
    [Host]
    home.example = script:C
    FINAL,DIRECT
    """

    func testAnEditKeepsWhatTheEditorDoesNotKnow() throws {
        var script = try XCTUnwrap(ScriptProfile.definition("A", in: profile))
        XCTAssertEqual(script["pattern"], #"^https://a\.example/(x,y)"#)
        XCTAssertEqual(script.line, #"A = type=http-request, pattern="^https://a\.example/(x,y)", script-path=a.js, wake-system=true"#)
        script["timeout"] = "10"
        script["argument"] = "a=1,b=2"
        script["pattern"] = "^https://b"
        script.set("requires-body", true)
        script.set("requires-body", false)
        XCTAssertEqual(script.line, #"A = type=http-request, pattern=^https://b, script-path=a.js, wake-system=true, timeout=10, argument="a=1,b=2""#)
        let text = try XCTUnwrap(ScriptProfile.replacing("A", with: script, in: profile))
        XCTAssertEqual(ScriptProfile.definition("A", in: text), script)
        XCTAssertTrue(text.contains("# first\nA = "))
        script.kind = .rule
        XCTAssertFalse(script.line.contains("pattern"), "a rule script has no pattern")
    }

    func testARenameReachesTheRulesAndHostsThatCallTheScript() throws {
        var script = try XCTUnwrap(ScriptProfile.definition("B", in: profile))
        script.name = "新 $1"
        let text = try XCTUnwrap(ScriptProfile.replacing("B", with: script, in: profile))
        XCTAssertTrue(text.contains("\nSCRIPT,新 $1,Proxy\n") && text.contains("((script, 新 $1), (DOMAIN,b.example))"), text)
        XCTAssertTrue(text.contains("# SCRIPT,B,DIRECT") && text.contains("SCRIPT,Bee,Proxy"))
        var dns = try XCTUnwrap(ScriptProfile.definition("C", in: profile))
        dns.name = "DNS"
        XCTAssertTrue(try XCTUnwrap(ScriptProfile.replacing("C", with: dns, in: profile)).contains("home.example = script:DNS"))
        XCTAssertEqual(ScriptProfile.uses(of: "B", in: profile).count, 2)
        XCTAssertEqual(ScriptProfile.uses(of: "C", in: profile).count, 1)
        XCTAssertEqual(ScriptProfile.uses(of: "A", in: profile), [])
    }

    func testScriptsMoveAmongTheirOwnLines() throws {
        let names = { (text: String?) in text.map { ScriptProfile.entries(in: $0).map(\.name) } }
        XCTAssertEqual(names(ScriptProfile.moving(["C"], to: 0, in: profile)), ["C", "A", "B"])
        XCTAssertEqual(names(ScriptProfile.moving(["A"], to: 3, in: profile)), ["B", "C", "A"])
        XCTAssertEqual(names(ScriptProfile.moving(["A", "C"], to: 2, in: profile)), ["B", "A", "C"])
        XCTAssertNil(ScriptProfile.moving(["B"], to: 1, in: profile))
        XCTAssertNil(ScriptProfile.moving(["B"], to: 2, in: profile))
        XCTAssertTrue(try XCTUnwrap(ScriptProfile.moving(["C"], to: 0, in: profile)).contains("[Rule]\n# SCRIPT,B,DIRECT"))
        // A module's scripts are listed first, and stay first.
        XCTAssertNil(ScriptsView.moved(["A"], to: 0, rows: ["M", "A", "B", "C"], in: profile))
        XCTAssertNil(ScriptsView.moved(["M"], to: 3, rows: ["M", "A", "B", "C"], in: profile))
        XCTAssertEqual(names(ScriptsView.moved(["B"], to: 1, rows: ["M", "A", "B", "C"], in: profile)), ["B", "A", "C"])
    }

    func testDeletingAndSwitchingLeaveTheRestAlone() {
        let text = ScriptProfile.removing(["A", "C"], from: profile)
        XCTAssertEqual(ScriptProfile.entries(in: text).map(\.name), ["B"])
        XCTAssertTrue(text.contains("# first\n# second\nB = ") && text.contains("home.example = script:C"))
        let switched = ScriptProfile.setting(["A", "B"], enabled: false, in: profile)
        XCTAssertEqual(ScriptProfile.entries(in: switched).map(\.enabled), [false, false, false])
    }

    func testWhatTheProfilesOneLineCannotHoldIsNamed() {
        var script = ScriptDefinition(name: "a", kind: .cron)
        script["argument"] = #"{"a":1}"#
        XCTAssertNil(script.unwritable)
        XCTAssertEqual(ScriptDefinition(line: script.line)?["argument"], #"{"a":1}"#)
        script["argument"] = #"{"a":1,"b":2}"#
        XCTAssertNil(script.unwritable)
        XCTAssertEqual(ScriptDefinition(line: script.line)?["argument"], #"{"a":1,"b":2}"#)
        script["argument"] = #"a",b"#
        XCTAssertEqual(script.unwritable, "argument")
        script["argument"] = "one\ntwo"
        XCTAssertEqual(script.unwritable, "argument")
        for name in ["", "# a", "a=b", "a,b", "[a", "taken"] { XCTAssertNotNil(ScriptDefinition.problem(name: name, others: ["taken"]), name) }
        XCTAssertNil(ScriptDefinition.problem(name: "广告 过滤", others: ["taken"]))
    }
}

/// A script made from a captured request, and what a trial shows.
final class ScriptTrialTests: XCTestCase {
    private func exchange(_ body: Data = Data(#"{"a":1}"#.utf8)) -> HTTPExchange {
        var exchange = HTTPExchange(method: "POST", url: "https://api.example.com/v1/users?id=3", requestHeaders: [(":path", "/"), ("Cookie", "a=b")],
                                    status: 201, responseHeaders: [("Content-Type", "application/json")])
        exchange.requestBody = .init(size: 4, data: Data("name".utf8))
        exchange.responseBody = .init(size: body.count, data: body)
        return exchange
    }

    func testARequestBecomesAPatternAndASample() throws {
        let made = ScriptFromRequest(exchange(), kind: .httpResponse)
        let pattern = try XCTUnwrap(made.script["pattern"])
        for (address, matches) in [("https://api.example.com/v1/users?id=9", true), ("https://api.example.com/v1/users", true),
                                   ("https://api.example.com/v1/users/3", false), ("https://apixexample.com/v1/users", false)] {
            XCTAssertEqual(address.range(of: pattern, options: .regularExpression) != nil, matches, address)
        }
        XCTAssertEqual(made.script.name, "api.example.com users")
        XCTAssertTrue(made.script.isOn("requires-body"))
        XCTAssertEqual(made.sample.headers, "Cookie: a=b")
        XCTAssertEqual([made.sample.status, made.sample.responseBody.text, made.sample.body.text], ["201", #"{"a":1}"#, "name"])
        XCTAssertTrue(made.source.contains("JSON.parse") && made.note == nil)
        let image = ScriptFromRequest(exchange(Data([0xFF, 0xD8, 0x00])), kind: .httpResponse)
        XCTAssertEqual(image.sample.responseBody.data, Data([0xFF, 0xD8, 0x00]))
        XCTAssertFalse(image.source.contains("JSON.parse"))
        var cut = exchange()
        cut.responseBody = .init(size: 3_000_000, truncated: true, data: Data(repeating: 65, count: 2_000_000))
        let large = ScriptFromRequest(cut, kind: .httpResponse)
        XCTAssertNotNil(large.note)
        XCTAssertEqual(large.script["max-size"], "4000000")
    }

    /// A request the kernel refused did not go out, and the line says why.
    @MainActor func testARefusedRequestIsNotCalledSent() throws {
        func line(_ json: String) throws -> String { ScriptResultPane.words(try JSONDecoder().decode(ScriptTrial.Attempt.self, from: Data(json.utf8))) }
        XCTAssertEqual(try line(#"{"method":"GET","url":"http://a.test/","sent":false,"error":"script target is loopback, link-local or reserved"}"#),
                       "GET http://a.test/ · 未发出 · 脚本不能访问本机、链路本地或保留地址")
        XCTAssertEqual(try line(#"{"method":"GET","url":"http://a.test/","sent":true,"error":null}"#), "GET http://a.test/ · 已发出")
        XCTAssertEqual(try line(#"{"method":"GET","url":"http://a.test/","sent":true}"#), "GET http://a.test/ · 已发出", "an older core")
    }

    func testASampleSaysWhichFieldCannotBeRead() {
        var sample = ScriptSample()
        XCTAssertNil(sample.problem(for: .httpResponse))
        sample.status = "9"; sample.port = "0"; sample.data = "{"
        XCTAssertEqual(sample.problem(for: .httpResponse), .status)
        XCTAssertEqual(sample.problem(for: .rule), .port)
        XCTAssertEqual(sample.problem(for: .event), .data)
        sample.headers = "no colon"
        XCTAssertEqual(sample.problem(for: .httpRequest), .headers)
        XCTAssertNil(sample.problem(for: .dns))
        XCTAssertEqual(ScriptSample.address(matching: #"^https?://example\.com/a.*"#), "https://example.com/aa")
        XCTAssertNil(ScriptSample.address(matching: #"^https://(a|b)\.example"#))
    }

    func testATrialShowsWhatChangedAndWhatWasHeldBack() throws {
        let answer = Data(#"""
        {"effect":"message","matches":false,"value":{"status":500},"value_omitted":false,
         "before":{"status":200,"headers":[["a","1"],["b","2"]],"body":"aGk="},"after":{"status":500,"headers":[["b","3"],["c","4"]],"body":"aGk="},
         "run":{"id":7,"name":"x","type":"http-response","time_ms":1000,"ms":3,"outcome":"done","error":null,"notes":[],"trigger":"https://a.example/","console":[{"level":"warn","text":"w"}],"console_dropped":2},
         "writes":[{"key":"k","value":null}],"notifications":[],"requests":[{"method":"GET","url":"https://a.example/","sent":false}],"changes":[{"operation":"select","target":"G","value":"N"}]}
        """#.utf8)
        let trial = try ScriptTrial.decode(answer)
        XCTAssertEqual(trial.differences.map(\.part), [L("状态码"), "a", "b", "c"])
        XCTAssertEqual(trial.differences[1], .init(part: "a", before: "1", after: nil))
        XCTAssertEqual(trial.run.console?.first?.level, "warn")
        XCTAssertTrue(try XCTUnwrap(trial.value).contains("500"))
        XCTAssertEqual(ScriptResultPane.sentence(trial, kind: .httpResponse), String(format: L("修改了 %lld 处"), 4))
        XCTAssertEqual(Core.answer("[warn] {not this\n{\"ok\":true}\n"), Data(#"{"ok":true}"#.utf8))
    }
}

/// The editor's rules: what is written, when it is refused, and what is put back.
@MainActor final class ScriptEditorModelTests: XCTestCase {
    /// The app as the model sees it, over a folder of its own.
    @MainActor private final class App {
        let folder: URL
        let profile: URL
        var check: ScriptCheck? = ScriptCheck()
        var refusal: String?
        var undos: [String] = []
        var reloads = 0
        var remote: String?
        /// What the person does while the script is being checked, and while the profile is being saved.
        var whileChecking: (() -> Void)?
        var whileSaving: (() -> Void)?
        /// The profile in use; nil is the one the script belongs to.
        var switched: String?
        init(_ text: String) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            profile = folder.appendingPathComponent("p.conf")
            try text.write(to: profile, atomically: true, encoding: .utf8)
        }
        var text: String { (try? String(contentsOf: profile, encoding: .utf8)) ?? "" }
        func file(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
        func write(_ name: String, _ text: String) throws { try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        var services: ScriptEditorServices {
            ScriptEditorServices(
                profile: profile.path, current: { self.switched ?? self.profile.path }, readConfig: { self.text }, names: { Set(ScriptProfile.entries(in: self.text).map(\.name)) },
                check: { _, _ in self.whileChecking?(); return self.check }, trial: { _, _, _, _, _ in throw APIError(message: "unused") },
                save: { text, over, undo in
                    self.whileSaving?()
                    if let refusal = self.refusal { return refusal }
                    XCTAssertEqual(over, self.text)
                    try? text.write(to: self.profile, atomically: true, encoding: .utf8)
                    self.undos.append(undo)
                    return nil
                },
                reload: { self.whileSaving?(); self.reloads += 1; return nil }, remoteSource: { _ in self.remote })
        }
        func model(_ subject: ScriptEditorRequest.Subject) async -> ScriptEditorModel {
            let model = ScriptEditorModel(ScriptEditorRequest(subject: subject), services: services)
            await model.load()
            return model
        }
    }
    private let one = "[Script]\nA = type=rule, script-path=a.js\n[Rule]\nSCRIPT,A,DIRECT\nFINAL,DIRECT\n"

    func testANewScriptGetsAFileOfItsOwnBesideTheProfile() async throws {
        let app = try App(one)
        let model = await app.model(.new(.httpRequest))
        XCTAssertFalse(model.dirty, "a template is no work to lose")
        model.setKind(.dns)
        XCTAssertEqual(model.source, ScriptTemplates.source(.dns))
        model.script.name = "家/里"
        var saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(app.file("scripts/家-里.js"), ScriptTemplates.source(.dns))
        XCTAssertEqual(ScriptProfile.definition("家/里", in: app.text)?.path, "scripts/家-里.js")
        XCTAssertEqual(app.undos, ["添加脚本"])
        XCTAssertFalse(model.dirty)
        // Another of the same name on disk is not taken over.
        let second = await app.model(.new(.rule))
        second.script.name = "家-里"
        saved = await second.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(second.script.path, "scripts/家-里 2.js")
    }

    func testTheSourceAloneIsWrittenAndReadAgain() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        XCTAssertEqual(model.source, "one")
        XCTAssertFalse(model.canSave)
        model.source = "two"
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(app.file("a.js"), "two")
        XCTAssertEqual(app.reloads, 1)
        XCTAssertEqual(app.undos, [])
        model.script.name = "B"
        let renamed = await model.save()
        XCTAssertTrue(renamed)
        XCTAssertTrue(app.text.contains("SCRIPT,B,DIRECT"))
        XCTAssertEqual(app.undos, ["重命名脚本"])
    }

    /// Typed while a save was under way: what was there when it began is saved, the rest stays, unsaved.
    func testWhatIsTypedDuringASaveIsKept() async throws {
        for (step, options) in [("check", false), ("check", true), ("save", false), ("save", true)] {
            let app = try App(one), place = "\(step), options \(options)"
            try app.write("a.js", "one")
            let model = await app.model(.profile("A"))
            model.source = "two"
            if options { model.script["timeout"] = "9" }
            let type = { model.source = "two and more"; model.script["argument"] = "x" }
            if step == "check" { app.whileChecking = type } else { app.whileSaving = type }
            var saved = await model.save()
            app.whileChecking = nil; app.whileSaving = nil
            XCTAssertTrue(saved, place)
            XCTAssertEqual(app.file("a.js"), "two", place)
            XCTAssertEqual(ScriptProfile.definition("A", in: app.text)?["timeout"], options ? "9" : nil, place)
            XCTAssertTrue(model.dirty, place)
            model.compareWithDisk()
            XCTAssertEqual([model.source, model.script["argument"]], ["two and more", "x"], place)
            XCTAssertNil(model.conflict, place)
            saved = await model.save()
            XCTAssertTrue(saved, place)
            XCTAssertFalse(model.dirty, place)
            XCTAssertEqual([app.file("a.js"), ScriptProfile.definition("A", in: app.text)?["argument"]], ["two and more", "x"], place)
        }
        // A new script typed on: its file is the one just made, not a second.
        let app = try App(one), new = await app.model(.new(.rule))
        new.script.name = "N"
        app.whileSaving = { new.source = "more" }
        _ = await new.save()
        app.whileSaving = nil
        XCTAssertTrue(new.dirty && !new.isNew)
        XCTAssertEqual(new.script.path, "scripts/N.js")
        _ = await new.save()
        XCTAssertEqual(app.file("scripts/N.js"), "more")
    }

    /// Moved by its path alone: the source goes to the new place, which has no file yet.
    func testANewPathTakesTheSourceAlong() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        model.script.path = "moved/b.js"
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual([app.file("moved/b.js"), app.file("a.js")], ["one", "one"], "the old file is not the editor's to delete")
        XCTAssertEqual(ScriptProfile.definition("A", in: app.text)?.path, "moved/b.js")
        // Refused by the core: the file made for it is gone again.
        model.script.path = "c.js"
        app.refusal = "no"
        let refused = await model.save()
        XCTAssertFalse(refused)
        XCTAssertNil(app.file("c.js"))
    }

    /// The menu bar can switch profiles while the editor is open, even to a copy that reads the same.
    func testNothingIsSavedIntoAnotherProfile() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        for before in [true, false] {
            let model = await app.model(.profile("A"))
            model.source = "two"; model.script["timeout"] = "9"
            if before { app.switched = "/other.conf" } else { app.whileChecking = { app.switched = "/other.conf" } }
            var saved = await model.save()
            XCTAssertFalse(saved)
            XCTAssertTrue(model.failure?.contains("“p”") == true, model.failure ?? "no reason given")
            XCTAssertEqual([app.file("a.js"), app.text], ["one", one])
            XCTAssertTrue(app.undos.isEmpty && app.reloads == 0)
            XCTAssertTrue(model.dirty, "the edits stay")
            app.switched = nil; app.whileChecking = nil
            if !before {
                saved = await model.save()
                XCTAssertTrue(saved)
                XCTAssertEqual(app.file("a.js"), "two")
            }
        }
    }

    /// The app's own services: they read the profile the editor opened on, and know which is in use.
    func testTheEditorKeepsToItsProfile() throws {
        let app = try App(one)
        try app.write("other.conf", "[Rule]\nFINAL,DIRECT\n")
        let suite = "ScriptEditorModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(app.profile.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: app.folder.appendingPathComponent("profiles"), discoverExisting: false)
        core.configPath = app.profile.path
        let services = ScriptEditorServices.live(core)
        core.configPath = app.folder.appendingPathComponent("other.conf").path
        XCTAssertEqual(services.readConfig(), one)
        XCTAssertNotEqual(services.current(), services.profile)
    }

    func testAChosenFileReplacesUnsavedSourceOnlyWhenAsked() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        try app.write("other.js", "other")
        let other = app.folder.appendingPathComponent("other.js")
        let model = await app.model(.profile("A"))
        model.source = "mine"
        model.use(file: other)
        XCTAssertEqual([model.source, model.script.path], ["mine", "a.js"], "nothing changes before the answer")
        XCTAssertEqual(model.replacement, other)
        model.answerReplacement(false)
        XCTAssertEqual([model.source, model.script.path], ["mine", "a.js"])
        XCTAssertNil(model.replacement)
        model.use(file: other)
        model.answerReplacement(true)
        XCTAssertEqual([model.source, model.script.path], ["other", "other.js"])
        // Nothing of the person's to lose: at once.
        let new = await app.model(.new(.rule))
        new.use(file: other)
        XCTAssertNil(new.replacement)
        XCTAssertEqual(new.source, "other")
    }

    func testAFileChangedElsewhereIsNeverOverwrittenUnasked() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        try app.write("a.js", "theirs")
        model.compareWithDisk()
        XCTAssertEqual(model.source, "theirs", "nothing edited here: taken as it is")
        XCTAssertNotNil(model.note, "said that it was loaded")
        model.source = "mine"
        try app.write("a.js", "theirs again")
        model.compareWithDisk()
        XCTAssertEqual(model.conflict, .changed)
        XCTAssertNil(model.note, "only the latest is said: this time nothing was loaded")
        var saved = await model.save()
        XCTAssertFalse(saved)
        XCTAssertEqual(model.conflict, .changed)
        XCTAssertEqual(app.file("a.js"), "theirs again")
        model.keepEdits()
        saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(app.file("a.js"), "mine")
        // A new script pointed at a file that is there.
        let new = await app.model(.new(.rule))
        new.script.path = "a.js"
        saved = await new.save()
        XCTAssertFalse(saved)
        XCTAssertEqual(new.conflict, .exists)
        XCTAssertEqual(app.file("a.js"), "mine")
        new.takeDisk()
        XCTAssertEqual(new.source, "mine")
    }

    func testARefusedSaveLeavesEverythingAsItWas() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        model.source = "two"; model.script["timeout"] = "9"
        app.refusal = "no"
        var saved = await model.save()
        XCTAssertFalse(saved)
        XCTAssertEqual([app.file("a.js"), app.text, model.failure], ["one", one, "no"])
        XCTAssertTrue(model.dirty)
        let new = await app.model(.new(.rule))
        saved = await new.save()
        XCTAssertFalse(saved)
        XCTAssertNil(app.file("scripts/\(new.script.name).js"), "the file made for it is gone again")
    }

    func testASyntaxErrorStopsTheSaveAndPointsAtItsLine() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        model.source = "let ="
        app.check = ScriptCheck(syntax: .init(error: "SyntaxError", line: 4))
        var saved = await model.save()
        XCTAssertFalse(saved)
        XCTAssertTrue(model.stoppedAtSyntax)
        XCTAssertEqual(model.jump?.line, 4)
        XCTAssertEqual(app.file("a.js"), "one")
        // An edit is another source: the ordinary save, which checks it again.
        model.source = "let = "
        XCTAssertFalse(model.stoppedAtSyntax)
        saved = await model.save()
        XCTAssertTrue(!saved && model.stoppedAtSyntax)
        model.source = "let ="
        saved = await model.save(despiteSyntax: true)
        XCTAssertTrue(saved)
        XCTAssertEqual(app.file("a.js"), "let =")
        app.check = ScriptCheck(option: "timeout", error: "script timeout must be in (0, 300]")
        await model.runCheck()
        model.script["timeout"] = "0"
        await model.runCheck()
        XCTAssertNotNil(model.problem("timeout"))
        XCTAssertFalse(model.canSave || model.canTry)
    }

    func testRemoteAndModuleScriptsAreReadAndCopied() async throws {
        let app = try App("[Script]\nR = type=rule, script-path=https://example.com/r.js, script-update-interval=60\n")
        app.remote = "remote"
        let model = await app.model(.profile("R"))
        XCTAssertEqual(model.source, "remote")
        XCTAssertTrue(model.sourceReadOnly)
        model.makeLocalCopy()
        XCTAssertFalse(model.sourceReadOnly)
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(app.file("scripts/R.js"), "remote")
        XCTAssertFalse(app.text.contains("https://") || app.text.contains("script-update-interval"))
        let module = await app.model(.module(ScriptStatus(name: "M", type: "rule", path: "/nowhere/m.js", enabled: true)))
        XCTAssertFalse(module.canSave)
        module.makeLocalCopy()
        XCTAssertTrue(module.canSave && module.isNew && module.script.name != "M")
    }

    /// The profile's own entry was edited in another place while the editor was open.
    func testAnEntryChangedElsewhereIsNotOverwritten() async throws {
        let app = try App(one)
        try app.write("a.js", "one")
        let model = await app.model(.profile("A"))
        try app.write("p.conf", one.replacingOccurrences(of: "a.js", with: "a.js, enabled=false"))
        model.source = "two"
        let saved = await model.save()
        XCTAssertFalse(saved)
        XCTAssertNotNil(model.failure)
        XCTAssertEqual(app.file("a.js"), "one")
    }
}

/// The app and the core agree on the questions and the answers, through the core's own command.
final class ScriptCoreTests: XCTestCase {
    /// The way in from a captured request, for any window: the scripts page with an unsaved script.
    @MainActor func testARequestOpensTheEditorOnTheScriptsPage() throws {
        let suite = "ScriptCoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite), discoverExisting: false)
        let shown = AppWindows.showPane
        defer { AppWindows.showPane = shown }
        AppWindows.showPane = nil
        core.newScript(from: HTTPExchange(method: "GET", url: "https://a.example/b", requestHeaders: []), kind: .httpRequest)
        XCTAssertEqual(core.requestedPane, .scripts)
        guard case .fromRequest(let made) = core.requestedScript?.subject else { return XCTFail("nothing to open") }
        XCTAssertEqual(made.sample.url, "https://a.example/b")
        XCTAssertEqual(made.script.kind, .httpRequest)
    }

    /// All scripts switched off: the page says so above them, and none reads as on.
    @MainActor func testScriptsSwitchedOffTogetherAreSeenToBeOff() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? { view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first }
        /// How far down the page the list begins.
        func listTop(scripting: Bool) throws -> CGFloat {
            let place = folder.appendingPathComponent("\(scripting)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let core = try ScriptEditorFixture.core(in: place, scripting: scripting)
            let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 820, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: ScriptsView().environment(core).frame(width: 820, height: 420))
            window.contentView = host
            defer { window.contentView = nil }
            for _ in 0..<20 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
            let scroll = try XCTUnwrap(find(NSTableView.self, in: host)?.enclosingScrollView)
            return scroll.convert(scroll.bounds, to: host).minY
        }
        XCTAssertGreaterThan(try listTop(scripting: false), try listTop(scripting: true) + 40, "the note above the list")
        let on = ScriptStatus(name: "a", type: "rule", path: "a.js", enabled: true)
        XCTAssertEqual([true, false].map { ScriptsInspectorPane.state(of: on, scripting: $0) }, [L("已启用"), L("全部脚本已停用")])
    }

    /// Switching, moving, renaming and deleting are each one saved edit that 撤销 takes back, and
    /// the profile holds them: an app opened later reads the same.
    @MainActor func testEachChangeIsSavedAndUndone() async throws {
        try XCTSkipIf(Core.developmentCore == nil, "needs a built core (cargo build, or SLUICE_CORE)")
        // Where the app keeps profiles: one from elsewhere is copied there, without its scripts.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "[Script]\nA = type=rule, script-path=a.js\nB = type=rule, script-path=a.js\n[Rule]\nSCRIPT,A,DIRECT\nFINAL,DIRECT\n"
        try text.write(to: folder.appendingPathComponent("p.conf"), atomically: true, encoding: .utf8)
        try "$done({});".write(to: folder.appendingPathComponent("a.js"), atomically: true, encoding: .utf8)
        let suite = "ScriptCoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(folder.appendingPathComponent("p.conf").path, forKey: "configPath")
        let open = { Core(defaults: defaults, profilesDirectory: folder, discoverExisting: false) }
        let core = open()
        core.findCore = { Core.developmentCore }
        var renamed = try XCTUnwrap(ScriptProfile.definition("A", in: text))
        renamed.name = "C"
        let edits: [(String, String)] = [
            ("停用脚本", ScriptProfile.setting(["A", "B"], enabled: false, in: text)), ("移动脚本", try XCTUnwrap(ScriptProfile.moving(["B"], to: 0, in: text))),
            ("重命名脚本", try XCTUnwrap(ScriptProfile.replacing("A", with: renamed, in: text))), ("删除脚本", ScriptProfile.removing(["B"], from: text)),
        ]
        for (title, updated) in edits {
            let error = title == "停用脚本" ? await core.setScripts(["A", "B"], enabled: false) : await core.editScripts(updated, of: text, undo: title)
            XCTAssertNil(error, title)
            XCTAssertEqual(open().readConfig(), updated, title)
            guard case .edited(let edit) = core.undoSignal else { return XCTFail("\(title) was not recorded") }
            XCTAssertEqual(edit.title, title)
            await core.replay(edit, undoing: true)
            XCTAssertEqual(core.readConfig(), text, "\(title) taken back")
        }
        // A rule still calls it: the core refuses, and nothing is written.
        let refused = await core.editScripts(ScriptProfile.removing(["A"], from: text), of: text, undo: "删除脚本")
        XCTAssertNotNil(refused)
        XCTAssertEqual(core.readConfig(), text)
    }

    @MainActor func testTheCoreChecksAndTriesAScript() async throws {
        try XCTSkipIf(Core.developmentCore == nil, "needs a built core (cargo build, or SLUICE_CORE)")
        let suite = "ScriptCoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/tmp/sluice-script-core-unused.conf", forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite), discoverExisting: false)
        core.findCore = { Core.developmentCore }
        for kind in ScriptKind.allCases {
            var script = ScriptTemplates.definition(kind, name: "模板")
            script.path = "t.js"
            let asked = await core.checkScript(script.line, source: ScriptTemplates.source(kind))
            let check = try XCTUnwrap(asked)
            XCTAssertNil(check.error, kind.rawValue)
            XCTAssertNil(check.syntax, kind.rawValue)
            let trial = try await core.tryScript(script.line, source: ScriptTemplates.source(kind), sample: ScriptSample(), network: false, limit: 5)
            XCTAssertNil(trial.run.error, "\(kind.rawValue): \(trial.run)")
            if kind.isHTTP { XCTAssertEqual(trial.differences.count, 1, "\(trial.differences)"); XCTAssertEqual(trial.matches, true) }
        }
        var broken = ScriptTemplates.definition(.httpRequest, name: "a")
        broken.path = "t.js"; broken["pattern"] = "("
        let answer = await core.checkScript(broken.line, source: "let a;\nlet = ;")
        XCTAssertEqual(answer?.option, "pattern")
        XCTAssertEqual(answer?.syntax?.line, 2)
        broken["pattern"] = "."
        let failed = try await core.tryScript(broken.line, source: "\nmissing();", sample: ScriptSample(), network: false, limit: 5)
        XCTAssertEqual(failed.run.line, 2)
        XCTAssertEqual(failed.effect, "failed")
    }
}

/// The source view.
@MainActor final class ScriptCodeEditorTests: XCTestCase {
    func testPlacesAndTokens() {
        let text = "let a = 1;\n  // if\n\"for\" $done" as NSString
        XCTAssertEqual(ScriptPlace(text, at: 0), ScriptPlace())
        let second = ScriptPlace(text, at: 11)
        XCTAssertEqual([second.line, second.column], [2, 1])
        let end = ScriptPlace(text, at: text.length)
        XCTAssertEqual([end.line, end.column], [3, 12])
        XCTAssertEqual(ScriptPlace.indent(text, before: 18), "  ")
        let words = ScriptSyntax.tokens(text as String).map { (text.substring(with: $0.range), $0.token) }
        XCTAssertEqual(words.map(\.0), ["let", "// if", "\"for\"", "$done"])
        XCTAssertEqual(words.map(\.1), [.keyword, .quiet, .quiet, .keyword])
    }

    /// The gutter draws only the lines on screen, with the numbers the whole text gives them.
    func testVisibleLineNumbersAreTheWholeTexts() {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 4000))
        view.font = ScriptSyntax.body
        view.string = (1...200).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let all = LineNumberRuler.markers(in: view)
        XCTAssertEqual(all.count, 201)
        let area = NSRect(x: 0, y: all[99].rect.minY + 1, width: 300, height: all[0].rect.height * 5)
        let shown = LineNumberRuler.markers(in: view, visible: area)
        XCTAssertTrue(shown.count < 12 && shown.contains { $0.number == 100 }, "\(shown.map(\.number))")
        for marker in shown { XCTAssertEqual(marker.rect, all[marker.number - 1].rect) }
        XCTAssertEqual(LineNumberRuler.markers(in: view, visible: view.bounds).map(\.number), Array(1...201))
    }

    /// ⌘F, the menu's page search, is the source's while people are in it; typing has an undo of its own.
    func testTheViewHasItsOwnFindAndUndo() throws {
        var text = "one\ntwo", place = ScriptPlace(), finding = false
        let editor = ScriptCodeEditor(text: Binding(get: { text }, set: { text = $0 }), errorLine: 2, jump: (2, 1),
                                      place: Binding(get: { place }, set: { place = $0 }), finding: Binding(get: { finding }, set: { finding = $0 }))
        let host = NSHostingView(rootView: editor.frame(width: 400, height: 200))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? { view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first }
        let view = try XCTUnwrap(find(NSTextView.self, in: host))
        XCTAssertEqual(view.selectedRange().location, 4, "opened at the line at fault")
        XCTAssertTrue(window.makeFirstResponder(view))
        view.insertText("x", replacementRange: view.selectedRange())
        XCTAssertEqual(text, "one\nxtwo")
        XCTAssertTrue(view.undoManager?.canUndo == true && view.undoManager !== window.undoManager)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(view.performKeyEquivalent(with: event))
        XCTAssertTrue(view.enclosingScrollView?.isFindBarVisible == true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(finding)
    }
}
