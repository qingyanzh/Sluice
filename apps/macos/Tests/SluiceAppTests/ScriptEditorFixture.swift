import SwiftUI
@testable import SluiceApp

/// The script editor in the states people meet, without a core.
@MainActor enum ScriptEditorFixture {
    private static let source = """
    // 去掉首页的推广条目
    const data = JSON.parse($response.body);
    const before = data.items.length;
    data.items = data.items.filter((item) => !item.promoted);
    console.log(`removed ${before - data.items.length} of ${before}`);
    if (!data.items.length) {
      console.warn("nothing left");
    }

    $done({
      headers: { ...$response.headers, "X-Filtered": "1" },
      body: JSON.stringify(data),
    });

    """
    private static let run = #""run":{"id":3,"name":"首页去推广","type":"http-response","time_ms":1797991952031,"ms":4,"outcome":"done","error":null,"notes":[],"trigger":"https://api.example.com/v2/feed?page=1","console":[{"level":"log","text":"removed 2 of 3"},{"level":"warn","text":"nothing left"}],"console_dropped":0}"#
    private static let result = #"""
    {"effect":"message","matches":true,"value":{"body":"{\"items\":[{\"id\":2}]}"},"value_omitted":false,
     "before":{"status":200,"headers":[["content-type","application/json"],["content-length","71"]],"body":"eyJpdGVtcyI6W3siaWQiOjEsInByb21vdGVkIjp0cnVlfSx7ImlkIjoyfV19"},
     "after":{"status":200,"headers":[["content-type","application/json"],["x-filtered","1"]],"body":"eyJpdGVtcyI6W3siaWQiOjJ9XX0="},
     "writes":[{"key":"count","value":"2"}],"notifications":[],"requests":[{"method":"GET","url":"https://api.example.com/config","sent":false}],"changes":[],
    """# + run + "}"

    private static func services(in folder: URL, check: ScriptCheck = ScriptCheck(), trial: String = result) throws -> ScriptEditorServices {
        let profile = folder.appendingPathComponent("scripts.conf")
        try """
        [Script]
        首页去推广 = type=http-response, pattern="^https://api\\.example\\.com/v2/feed(\\?|$)", script-path=feed.js, requires-body=true, timeout=3
        [Rule]
        FINAL,DIRECT

        """.write(to: profile, atomically: true, encoding: .utf8)
        try source.write(to: folder.appendingPathComponent("feed.js"), atomically: true, encoding: .utf8)
        let text = try String(contentsOf: profile, encoding: .utf8)
        return ScriptEditorServices(profile: profile.path, current: { profile.path }, readConfig: { text }, names: { ["首页去推广"] }, check: { _, _ in check },
                                    trial: { _, _, _, _, _ in try ScriptTrial.decode(Data(trial.utf8)) }, save: { _, _, _ in nil }, reload: { nil }, remoteSource: { _ in nil })
    }
    private static func model(_ services: ScriptEditorServices) -> ScriptEditorModel {
        ScriptEditorModel(ScriptEditorRequest(subject: .profile("首页去推广")), services: services)
    }

    static func tried(in folder: URL) throws -> ScriptEditorSheet {
        let model = model(try services(in: folder))
        Task { await model.load(); model.tryOut() }
        return ScriptEditorSheet(model: model)
    }
    static func broken(in folder: URL) throws -> ScriptEditorSheet {
        let failed = #"{"effect":"failed","matches":false,"value":{},"value_omitted":false,"before":null,"after":null,"writes":[],"notifications":[],"requests":[],"changes":[],"run":{"id":4,"name":"x","type":"http-response","time_ms":1797991952031,"ms":2,"outcome":"error","error":"SyntaxError: unexpected token in expression: ';'","line":3,"column":16,"notes":[],"console_dropped":0}}"#
        let check = ScriptCheck(option: "timeout", error: "script timeout must be in (0, 300]", syntax: .init(error: "SyntaxError: unexpected token in expression: ';'", line: 3, column: 16))
        let broken = self.model(try services(in: folder, check: check, trial: failed))
        Task { await broken.load(); broken.tryOut(); broken.script["timeout"] = "900"; await broken.runCheck() }
        return ScriptEditorSheet(model: broken)
    }
    /// Saving stopped at a syntax error.
    static func stopped(in folder: URL) throws -> ScriptEditorSheet {
        let check = ScriptCheck(syntax: .init(error: "SyntaxError: unexpected token in expression: ';'", line: 3, column: 16))
        let model = model(try services(in: folder, check: check))
        Task { await model.load(); model.source += "\n"; await model.save() }
        return ScriptEditorSheet(model: model)
    }
    static func runs(in folder: URL) throws -> ScriptEditorSheet {
        let decoder = JSONDecoder()
        struct Holder: Decodable { let run: ScriptRunStatus }
        var runs = [try decoder.decode(Holder.self, from: Data("{\(run)}".utf8)).run]
        for (id, outcome) in [(2, "error"), (1, "skipped")] {
            var other = runs[0]
            other = ScriptRunStatus(id: UInt64(id), name: other.name, type: other.type, time_ms: other.time_ms - UInt64(4 - id) * 3_600_000, ms: UInt64(id), outcome: outcome,
                                    error: "TypeError: cannot read property 'length' of undefined", trigger: other.trigger, line: 3)
            runs.append(other)
        }
        return ScriptEditorSheet(model: model(try services(in: folder)), output: .runs, side: .sample, runs: runs)
    }
    static func new(in folder: URL) -> ScriptEditorSheet {
        let services = ScriptEditorServices(profile: folder.appendingPathComponent("none.conf").path, current: { folder.appendingPathComponent("none.conf").path }, readConfig: { "" }, names: { [] },
                                            check: { _, _ in ScriptCheck(next_ms: 1_798_020_000_000) }, trial: { _, _, _, _, _ in throw CancellationError() },
                                            save: { _, _, _ in nil }, reload: { nil }, remoteSource: { _ in nil })
        return ScriptEditorSheet(model: ScriptEditorModel(ScriptEditorRequest(subject: .new(.cron)), services: services))
    }

    /// The page over a profile with scripts of several kinds, one of them off.
    static func core(in folder: URL, scripting: Bool = true) throws -> Core {
        let profile = folder.appendingPathComponent(scripting ? "page.conf" : "off.conf")
        try """
        [General]
        scripting = \(scripting)
        [Script]
        首页去推广 = type=http-response, pattern="^https://api\\.example\\.com/v2/feed(\\?|$)", script-path=scripts/feed.js, requires-body=true
        签到 = type=cron, cronexp=0 9 * * *, script-path=https://example.com/checkin.js
        内网域名 = type=dns, script-path=scripts/dns.js, enabled=false
        [Rule]
        FINAL,DIRECT

        """.write(to: profile, atomically: true, encoding: .utf8)
        let suite = "ScriptsPage.\(UUID().uuidString)"
        let own = UserDefaults(suiteName: suite)!
        own.set(profile.path, forKey: "configPath")
        let core = Core(defaults: own, profilesDirectory: folder.appendingPathComponent(scripting ? "page-profiles" : "off-profiles"), discoverExisting: false)
        own.removePersistentDomain(forName: suite)
        return core
    }
    static func inspection() throws -> ScriptsInspection {
        struct Holder: Decodable { let run: ScriptRunStatus }
        let done = try JSONDecoder().decode(Holder.self, from: Data("{\(run)}".utf8)).run
        let failed = ScriptRunStatus(id: 2, name: done.name, type: done.type, time_ms: done.time_ms - 60_000, ms: 12, outcome: "error",
                                     error: "TypeError: cannot read property 'length' of undefined", trigger: done.trigger, line: 3)
        let model = ScriptsInspection()
        model.scripts = [ScriptStatus(name: done.name, type: done.type, path: "/Users/me/scripts/feed.js", enabled: true, pattern: #"^https://api\.example\.com/v2/feed"#,
                                      hash: "9f2c41d7a0", last: failed, history: [failed, done])]
        model.hasScripts = true; model.configured = [done.name]
        model.commands = { _ in
            var set = CommandSet()
            set.set(.edit) {}; set.set(.toggleEnabled, title: L("停用")) {}; set.set(.revealInFinder) {}
            return set
        }
        return model
    }

    /// The activity page's lead at the page's narrowest: the takeover off, then not to be turned on now.
    static func idle() -> some View {
        var facts = ActivitySummary.Facts(state: .running, listening: "HTTP 1")
        let free = ActivitySummary.make(facts)
        facts.obstacle = L("Sluice 正在启动或应用配置，完成后可开启")
        let held = ActivitySummary.make(facts)
        return VStack(spacing: 24) {
            ForEach([free, held], id: \.next) { summary in
                ActivityLead(summary: summary) { Button("开启系统代理") {}.glassButton(prominent: true).disabled(summary == held) }
            }
        }
        .padding(DS.pageMargin).frame(maxHeight: .infinity, alignment: .top).background(DS.page)
    }
}
