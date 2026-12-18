import XCTest
import Foundation
import store

// Builds of real suite fixtures with the `nomu` binary (190.5.2): each module compiles once per build, the
// host cache serves the language workspace on the next build, and a planning error stops the build before
// any module compiles. Each test runs `nomu build` on a copy of the fixtures (a build writes under their
// `build/`) with its own host cache, and reads what the build did from its report (`build/_perf/report.json`).
final class BuildTests: XCTestCase {
    private var repo = ""
    private var cache = ""
    private var history = ""
    private var nomu = ""

    // What one `nomu build` did, read from its report.
    struct BuildResult {
        var binary: String? = nil
        var binaries: [String] = []
        var compiled: [String] = []
        var cached: [String] = []
        var reasons: [String: String] = [:]   // module (or `link:<binary>`) → why it compiled
        var linked: [String] = []             // binaries linked, workspace-relative
        var linkCached: [String] = []         // binaries taken from the host cache
    }

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let srcdir = env["TEST_SRCDIR"], let tmp = env["TEST_TMPDIR"] else { throw XCTSkip("not under bazel test") }
        let unique = UUID().uuidString
        repo = tmp + "/repo-" + unique
        cache = tmp + "/cache-" + unique
        // Every build a test starts records into this test's own history, never the user's.
        history = tmp + "/history-" + unique
        setenv("NOMU_HISTORY_DIR", history, 1)
        try copyTree(from: srcdir + "/_main", to: repo, entries: ["nomu.yaml", "tests/fixtures"])
        nomu = srcdir + "/_main/" + (env["NOMU_BINARY"] ?? "src/nomu-cli/nomu")
    }

    private func build(_ fixture: String, _ args: [String] = [], in root: String? = nil) throws -> BuildResult {
        let target = (root ?? repo) + "/" + fixture
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nomu)
        p.arguments = ["build"] + args + [target]
        p.environment = ProcessInfo.processInfo.environment.merging(["NOMU_CACHE_DIR": cache]) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        var result = try report(for: target)
        if p.terminationStatus != 0 { result.binary = nil }
        return result
    }

    // The report a build of `target` wrote: in the `build/_perf/` of its workspace, the nearest directory at or above
    // it with a `nomu.yaml`. Empty when the build wrote none.
    private struct Report: Decodable {
        struct Unit: Decodable { var kind: String; var name: String; var outcome: String; var reason: String? }
        var status: String
        var binaries: [String]
        var units: [Unit]
    }
    private func report(for target: String) throws -> BuildResult {
        var dir = target
        while !FileManager.default.fileExists(atPath: dir + "/nomu.yaml") && dir != "/" {
            dir = (dir as NSString).deletingLastPathComponent
        }
        let path = dir + "/build/_perf/report.json"
        guard let data = FileManager.default.contents(atPath: path) else { return BuildResult() }
        let report = try JSONDecoder().decode(Report.self, from: data)
        var r = BuildResult()
        for u in report.units {
            switch (u.kind, u.outcome) {
            case ("module", "compiled"): r.compiled.append(u.name)
            case ("module", "cached"): r.cached.append(u.name)
            case ("link", "compiled"): r.linked.append(u.name)
            case ("link", "cached"): r.linkCached.append(u.name)
            default: break
            }
            if let why = u.reason { r.reasons[u.kind == "link" ? "link:" + u.name : u.name] = why }
        }
        r.binaries = report.binaries
        if report.status == "built" { r.binary = report.binaries.first }
        return r
    }

    private func output(of binary: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    // A diamond (`data` under both `left` and `right`) plus the implicit `std`: every module compiles exactly
    // once, `data` and `std/prelude` included.
    func testEachModuleCompilesOnce() throws {
        let r = try build("tests/fixtures/module_link_diamond")
        let binary = try XCTUnwrap(r.binary)
        XCTAssertEqual(r.compiled.count, Set(r.compiled).count, "a module compiled twice: \(r.compiled)")
        XCTAssertEqual(r.cached, [])
        let mine = r.compiled.filter { $0.hasPrefix("nomu.nomu_lang:") }
        XCTAssertEqual(mine, ["nomu.nomu_lang:tests/fixtures/module_link_diamond/data",
                              "nomu.nomu_lang:tests/fixtures/module_link_diamond/left",
                              "nomu.nomu_lang:tests/fixtures/module_link_diamond/right",
                              "nomu.nomu_lang:tests/fixtures/module_link_diamond"])
        XCTAssertEqual(r.compiled.filter { $0 == "nomu.nomu:std/prelude" }.count, 1)
        XCTAssertEqual(try output(of: binary), "23\n")
    }

    // The second build takes every module from the host cache, the language workspace's and the workspace's own
    // alike (172.1), and compiles nothing.
    func testUnchangedBuildCompilesNothing() throws {
        let first = try build("tests/fixtures/std_module_import")
        XCTAssertNotNil(first.binary)
        XCTAssertTrue(first.compiled.contains("nomu.nomu:std/prelude"))
        XCTAssertTrue(first.compiled.contains("nomu.nomu:runtime"))

        let second = try build("tests/fixtures/std_module_import")
        XCTAssertEqual(try output(of: XCTUnwrap(second.binary)), try output(of: XCTUnwrap(first.binary)))
        XCTAssertEqual(second.compiled, [])
        XCTAssertEqual(second.cached, first.compiled)
    }

    // Every build writes its report (task 193): `report.json`, `trace.json` and `index.html` under `build/_perf/`.
    // The report lists every planned module once with its outcome, its counts agree with its units, and the summary
    // line on stderr gives the same counts and the page's link.
    func testReportListsEveryModule() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let r = try run(nomu, ["build", repo + "/" + fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(r.status, 0, r.stderr)
        let dir = repo + "/build/_perf/"
        for name in ["report.json", "trace.json", "index.html"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir + name), name)
        }
        struct Report: Decodable {
            struct Counts: Decodable { var total: Int; var compiled: Int; var cached: Int; var failed: Int }
            struct Unit: Decodable { var kind: String; var name: String; var outcome: String }
            var status: String
            var modules: Counts
            var units: [Unit]
        }
        let report = try JSONDecoder().decode(Report.self, from: try XCTUnwrap(FileManager.default.contents(atPath: dir + "report.json")))
        XCTAssertEqual(report.status, "built")
        let modules = report.units.filter { $0.kind == "module" }
        XCTAssertEqual(Set(modules.map(\.name)).count, modules.count, "a module listed twice")
        XCTAssertTrue(modules.map(\.name).contains("nomu.nomu_lang:" + fixture + "/data"))
        XCTAssertEqual(report.modules.total, modules.count)
        XCTAssertEqual(report.modules.compiled, modules.filter { $0.outcome == "compiled" }.count)
        XCTAssertEqual(report.modules.cached, modules.filter { $0.outcome == "cached" }.count)
        XCTAssertEqual(report.modules.compiled + report.modules.cached + report.modules.failed, report.modules.total)
        XCTAssertTrue(r.stderr.contains("\(report.modules.total) modules: \(report.modules.compiled) compiled, \(report.modules.cached) cached"),
                      r.stderr)
        XCTAssertTrue(r.stderr.contains("report: " + URL(fileURLWithPath: dir + "index.html").absoluteString), r.stderr)
    }

    // A build that stops before it takes the workspace's lock (a configuration error) writes no report and removes
    // the last build's, so no tool reads that one as this build's (task 193).
    func testEarlyFailureRemovesTheLastReport() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        XCTAssertNotNil(try build(fixture).binary)
        let dir = repo + "/build/_perf/"
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "report.json"))
        try write(repo + "/cfg.yaml", "opt:\n  inlin: false\n")
        let r = try run(nomu, ["build", repo + "/" + fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(r.status, 0)
        for name in ["report.json", "trace.json", "index.html"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir + name), name)
        }
        XCTAssertNil(try build(fixture).binary)
    }

    // The report's critical path (task 193) follows the dependency graph: every unit on it depends on the one before,
    // and it ends at the link. It weighs each unit by what building it costs, cached or not, so a rebuild the cache
    // serves whole reports the same path, every unit's cost recorded.
    func testReportCriticalPath() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        struct Report: Decodable {
            struct Path: Decodable { var dur: Int; var units: [String]; var summed: Int; var unrecorded: [String] }
            struct Unit: Decodable { var name: String; var outcome: String; var cost: Int?; var dependencies: [String] }
            var criticalPath: Path
            var units: [Unit]
        }
        func report() throws -> Report {
            let data = try XCTUnwrap(FileManager.default.contents(atPath: repo + "/build/_perf/report.json"))
            return try JSONDecoder().decode(Report.self, from: data)
        }
        XCTAssertNotNil(try build(fixture).binary)
        let cold = try report()
        let deps = Dictionary(uniqueKeysWithValues: cold.units.map { ($0.name, Set($0.dependencies)) })
        for (a, b) in zip(cold.criticalPath.units, cold.criticalPath.units.dropFirst()) {
            XCTAssertTrue(deps[b]?.contains(a) == true, "\(b) does not depend on \(a)")
        }
        XCTAssertEqual(cold.criticalPath.units.last, "build/" + fixture + "/module_link_diamond")
        XCTAssertGreaterThan(cold.criticalPath.dur, 0)
        XCTAssertLessThanOrEqual(cold.criticalPath.dur, cold.criticalPath.summed)

        XCTAssertNotNil(try build(fixture).binary)
        let warm = try report()
        XCTAssertTrue(warm.units.filter { $0.name != "build" }.allSatisfy { $0.outcome == "cached" && $0.cost != nil })
        XCTAssertEqual(warm.criticalPath.unrecorded, [])
        XCTAssertEqual(warm.criticalPath.units, cold.criticalPath.units)
    }

    // `nomu run` of a program that crashes (task 219): the fault handler's report, then the run's symbolized
    // backtrace naming the crashing line, and the exit status a shell gives a death by SIGSEGV.
    func testRunSymbolizesCrash() throws {
        let r = try run(nomu, ["run", repo + "/tests/fixtures/crash_segv"], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(r.status, 128 + 11, r.stderr)
        XCTAssertTrue(r.stderr.contains("nomu-crash: signal: SIGSEGV (11)"), r.stderr)
        XCTAssertTrue(r.stderr.contains("nomu: crash backtrace"), r.stderr)
        XCTAssertTrue(r.stderr.contains("nomu_main (main.nomu:5)"), r.stderr)
        XCTAssertTrue(r.stderr.contains("rtFiberTrampoline"), r.stderr)
    }

    // The build history (task 233), one per user (`NOMU_HISTORY_DIR` here): each build adds a line to `history.js`
    // and its report page under `builds/`, beside the list page; `--no-history` adds nothing; a build older than
    // the window is pruned with its page as the next build is added.
    func testBuildHistory() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let dir = history + "/"
        struct Entry: Decodable {
            var id: String; var entry: String; var workspace: String; var started: String; var dur: Int; var status: String
        }
        func entries() throws -> [Entry] {
            let text = (try? String(contentsOfFile: dir + "history.js", encoding: .utf8)) ?? ""
            return try text.split(separator: "\n").map { line in
                XCTAssertTrue(line.hasPrefix("H.push(") && line.hasSuffix(");"), String(line))
                return try JSONDecoder().decode(Entry.self, from: Data(line.dropFirst(7).dropLast(2).utf8))
            }
        }
        XCTAssertNotNil(try build(fixture).binary)
        XCTAssertNotNil(try build(fixture).binary)
        var es = try entries()
        XCTAssertEqual(es.count, 2)
        XCTAssertEqual(Set(es.map(\.entry)), ["nomu.nomu_lang:" + fixture])
        XCTAssertEqual(es.map(\.status), ["built", "built"])
        XCTAssertEqual(Set(es.map(\.workspace)), [repo])
        for e in es { XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "builds/" + e.id + ".html"), e.id) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "index.html"))
        // Each report page links to the list, by its path from the page's own directory.
        let kept = try String(contentsOfFile: dir + "builds/" + es[1].id + ".html", encoding: .utf8)
        XCTAssertTrue(kept.contains(#"href="../index.html""#))
        let latest = try String(contentsOfFile: repo + "/build/_perf/index.html", encoding: .utf8)
        XCTAssertTrue(latest.contains("href=\"" + URL(fileURLWithPath: dir + "index.html").absoluteString + "\""))

        XCTAssertNotNil(try build(fixture, ["--no-history"]).binary)
        XCTAssertEqual(try entries().count, 2, "--no-history adds nothing")

        // A build from before the window, written ahead of the others.
        let old = #"H.push({"dur":1,"entry":"x","id":"20200101000000000","started":"2020-01-01T00:00:00.000Z","status":"built","workspace":"/w"});"#
        let current = try String(contentsOfFile: dir + "history.js", encoding: .utf8)
        try (old + "\n" + current).write(toFile: dir + "history.js", atomically: true, encoding: .utf8)
        try "".write(toFile: dir + "builds/20200101000000000.html", atomically: true, encoding: .utf8)
        XCTAssertNotNil(try build(fixture).binary)
        es = try entries()
        XCTAssertEqual(es.count, 3)
        XCTAssertFalse(es.contains { $0.id == "20200101000000000" }, "the old build is pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "builds/20200101000000000.html"), "with its page")
    }

    // Every build writes its timeline (`build/_perf/trace.json`, task 193): one named track per unit, and on each
    // track every event nests inside the one that encloses it, as a trace viewer requires. Beside it, the report page
    // embeds the report.
    func testReportTraceNests() throws {
        XCTAssertNotNil(try build("tests/fixtures/module_link_diamond").binary)
        let page = try String(contentsOfFile: repo + "/build/_perf/index.html", encoding: .utf8)
        let json = try String(contentsOfFile: repo + "/build/_perf/report.json", encoding: .utf8)
        XCTAssertTrue(page.contains(json.replacingOccurrences(of: "</", with: "<\\/")), "the page embeds the report")
        let data = try XCTUnwrap(FileManager.default.contents(atPath: repo + "/build/_perf/trace.json"))
        let trace = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let events = try XCTUnwrap(trace["traceEvents"] as? [[String: Any]])
        let tracks = events.filter { $0["name"] as? String == "thread_name" }
        XCTAssertEqual(tracks.count, try report(for: repo + "/tests/fixtures/module_link_diamond").compiled.count + 3,
                       "a track per module, the archive, the link and the build")
        let complete = events.filter { $0["ph"] as? String == "X" }
        for tid in Set(complete.compactMap { $0["tid"] as? Int }) {
            var open: [(start: Int, end: Int)] = []
            let onTrack = complete.filter { $0["tid"] as? Int == tid }
                .map { (start: $0["ts"] as! Int, end: ($0["ts"] as! Int) + ($0["dur"] as! Int), name: $0["name"] as! String) }
                .sorted { ($0.start, -$0.end) < ($1.start, -$1.end) }
            for e in onTrack {
                while let top = open.last, top.end <= e.start, !(top.end == e.start && e.end == e.start) { open.removeLast() }
                if let top = open.last { XCTAssertLessThanOrEqual(e.end, top.end, "\(e.name) on track \(tid) leaves its parent") }
                open.append((e.start, e.end))
            }
        }
    }

    // Every library writes its `.bir`, empty when it ships no templates; a compile that finds a dependency's
    // `.bir` missing fails.
    func testMissingDependencyBIRFailsTheCompile() throws {
        XCTAssertNotNil(try build("tests/fixtures/module_link_diamond", ["--emit-jobs"]).binary)
        let unit = repo + "/build/tests/fixtures/module_link_diamond"
        let files = FileManager.default.enumerator(atPath: unit)?.compactMap { $0 as? String } ?? []
        for library in ["data", "left", "right"] {
            XCTAssertTrue(files.contains { $0 == "\(library)/\(library).bir" }, library)
        }
        let leftJob = unit + "/" + (try XCTUnwrap(files.first { $0 == "left/left.job.json" }))
        let dataBIR = unit + "/" + (try XCTUnwrap(files.first { $0 == "data/data.bir" }))
        XCTAssertEqual(try run(nomu, ["compile", leftJob]).status, 0)
        try FileManager.default.removeItem(atPath: dataBIR)
        let r = try run(nomu, ["compile", leftJob])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.stderr.contains("missing the templates of"), r.stderr)
    }

    // `--verify-cache` compiles every module, taking nothing from the cache, and passes when each entry
    // already under a module's key matches its compile. An entry whose object differs, under a manifest that
    // still matches (an input outside the key), fails the build, naming the module and the key's inputs.
    func testVerifyCache() throws {
        let fixture = "tests/fixtures/std_module_import"
        let first = try build(fixture)
        XCTAssertNotNil(first.binary)
        let checked = try build(fixture, ["--verify-cache"])
        XCTAssertNotNil(checked.binary)
        XCTAssertEqual(checked.cached, [])
        XCTAssertEqual(Set(checked.compiled), Set(first.compiled))
        // Store a changed object in the CAS and point the result at it, so the entry is served.
        let resultPath = try result(holding: "prelude.o")
        var object = try Data(contentsOf: URL(fileURLWithPath: try blob(of: "prelude.o")))
        object[object.count / 2] ^= 0xff
        try object.write(to: URL(fileURLWithPath: cache + "/cas/" + ContentHash.of(object)))
        var result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: resultPath))) as? [String: Any])
        var files = try XCTUnwrap(result["files"] as? [[String: Any]])
        for i in files.indices where files[i]["path"] as? String == "prelude.o" { files[i]["hash"] = ContentHash.of(object) }
        result["files"] = files
        try JSONSerialization.data(withJSONObject: result).write(to: URL(fileURLWithPath: resultPath))

        let r = try run(nomu, ["build", "--verify-cache", repo + "/" + fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.stderr.contains("error: --verify-cache: nomu.nomu:std/prelude: differs from its cache entry"
                                        + " (prelude.o at byte"), r.stderr)
        XCTAssertTrue(r.stderr.contains("; the key covers:\n    compiler = "), r.stderr)
        XCTAssertTrue(r.stderr.contains("\n    source:/nomu-src/nomu.nomu/std/prelude/prelude.nomu = "), r.stderr)
        XCTAssertEqual(r.stderr.components(separatedBy: "differs from its cache entry").count, 2, r.stderr)
    }

    // An interface edit recompiles every module above it (172.3): a job's key covers each transitive dependency's
    // `.nmi` and `.bir` bytes, so the root recompiles though `left` and `right` come out byte-identical. Keys
    // over only what a compile reads are 217's.
    func testInterfaceEditRecompilesEveryModuleAbove() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let unit = repo + "/build/" + fixture
        let modules = ["/data", "/left", "/right", ""].map { "nomu.nomu_lang:" + fixture + $0 }
        XCTAssertNotNil(try build(fixture, ["--explain"]).binary)
        let middle = try ["left", "right"].map { try Data(contentsOf: URL(fileURLWithPath: unit + "/\($0)/\($0).nmi")) }

        let source = repo + "/" + fixture + "/data/lib.nomu"
        try write(source, try String(contentsOfFile: source, encoding: .utf8)
            + "\npackage fun dataUnused() -> Int {\n    return 7\n}\n")
        let r = try build(fixture, ["--explain"])
        XCTAssertEqual(r.compiled, modules)
        XCTAssertEqual(r.cached.filter { $0.hasPrefix("nomu.nomu_lang:") }, [])
        XCTAssertEqual(try ["left", "right"].map { try Data(contentsOf: URL(fileURLWithPath: unit + "/\($0)/\($0).nmi")) }, middle)
        XCTAssertEqual(r.reasons[modules[3]],
                       "dependency \(modules[0]): interface (ABI) changed (func dataUnused), perf facts changed (escape summary of dataUnused)")
        XCTAssertEqual(try output(of: XCTUnwrap(r.binary)), "23\n")
    }

    // Two workspaces building at once against one host cache (172.3): both succeed, each binary runs, the entries
    // they publish verify, and a second build of either compiles and links nothing.
    func testConcurrentWorkspacesShareOneCache() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let other = (repo as NSString).deletingLastPathComponent + "/concurrent-" + UUID().uuidString
        try copyTree(from: repo, to: other, entries: ["nomu.yaml", fixture])
        var results: [BuildResult?] = [nil, nil]
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            results[i] = try? self.build(fixture, in: i == 0 ? self.repo : other)
        }
        for (i, r) in results.enumerated() {
            let binary = try XCTUnwrap(r?.binary, "build \(i)")
            XCTAssertEqual(try output(of: binary), "23\n")
        }
        XCTAssertNotNil(try build(fixture, ["--verify-cache"]).binary)
        for root in [repo, other] {
            let again = try build(fixture, in: root)
            XCTAssertEqual(again.compiled, [], root)
            XCTAssertEqual(again.linked, [], root)
        }
    }

    // An unchanged build links nothing (task 214): its binary comes from the host cache, the same bytes as the
    // link that stored it, and runs.
    func testUnchangedBuildLinksNothing() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let name = "build/" + fixture + "/module_link_diamond"
        let first = try build(fixture)
        let binary = try XCTUnwrap(first.binary)
        XCTAssertEqual(first.linked, [name])
        XCTAssertEqual(first.linkCached, [])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: binary))

        let second = try build(fixture)
        XCTAssertEqual(second.linked, [])
        XCTAssertEqual(second.linkCached, [name])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: binary)), bytes)
        XCTAssertEqual(try run("/usr/bin/codesign", ["-v", "--strict", binary]).status, 0)
        XCTAssertEqual(try output(of: binary), "23\n")
    }

    // A changed object or link setting relinks, and `--explain` names it; going back serves the earlier link.
    func testChangedInputsRelink() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let link = "link:build/" + fixture + "/module_link_diamond"
        let source = repo + "/" + fixture + "/data/lib.nomu"
        let original = try String(contentsOfFile: source, encoding: .utf8)
        XCTAssertNotNil(try build(fixture, ["--explain"]).binary)

        try write(source, original.replacingOccurrences(of: "return 10", with: "return 11"))
        let edited = try build(fixture, ["--explain"])
        XCTAssertEqual(edited.linked.count, 1)
        XCTAssertEqual(edited.reasons[link], "object changed: build/\(fixture)/data/data.o")
        XCTAssertEqual(try output(of: XCTUnwrap(edited.binary)), "25\n")

        try write(repo + "/cfg.yaml", "link:\n  debug_info_storage: dsym\n")
        let dsym = try build(fixture, ["--explain"])
        XCTAssertEqual(dsym.linked.count, 1)
        XCTAssertEqual(dsym.reasons[link], "setting link.debug_info_storage: objects → dsym")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(dsym.binary) + ".dSYM"))

        try FileManager.default.removeItem(atPath: repo + "/cfg.yaml")
        try write(source, original)
        let back = try build(fixture)
        XCTAssertEqual(back.linked, [])
        XCTAssertEqual(back.linkCached.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(back.binary) + ".dSYM"))
        XCTAssertEqual(try output(of: XCTUnwrap(back.binary)), "23\n")
    }

    // A toolchain update relinks, naming the tool (the record in the host cache stands in for an Xcode update).
    func testToolchainChangeRelinks() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let link = "link:build/" + fixture + "/module_link_diamond"
        XCTAssertNotNil(try build(fixture, ["--explain"]).binary)
        let path = cache + "/toolchain.json"
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        var identities = try XCTUnwrap(record["identities"] as? [String: String])
        let ld = try XCTUnwrap(identities["ld"])
        XCTAssertTrue(ld.hasPrefix("@(#)PROGRAM:ld"), ld)
        identities["ld"] = "ld-0"
        record["identities"] = identities
        try JSONSerialization.data(withJSONObject: record).write(to: URL(fileURLWithPath: path))

        let r = try build(fixture, ["--explain"])
        XCTAssertEqual(r.linked.count, 1)
        XCTAssertEqual(r.reasons[link], "toolchain changed: ld (\(ld) → ld-0)")
        XCTAssertEqual(try output(of: XCTUnwrap(r.binary)), "23\n")
    }

    // `--verify-cache` links every binary and compares it with the stored one: equal passes; a stored binary that
    // differs fails the build, naming the link and its key's inputs.
    func testVerifyCacheCoversLinks() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let name = "build/" + fixture + "/module_link_diamond"
        XCTAssertNotNil(try build(fixture, ["-c", "release"]).binary)
        let checked = try build(fixture, ["--verify-cache", "-c", "release"])
        XCTAssertNotNil(checked.binary)
        XCTAssertEqual(checked.linked, [name])
        XCTAssertEqual(checked.linkCached, [])

        let resultPath = try result(holding: "module_link_diamond")
        var binary = try Data(contentsOf: URL(fileURLWithPath: try blob(of: "module_link_diamond")))
        binary[binary.count / 2] ^= 0xff
        try binary.write(to: URL(fileURLWithPath: cache + "/cas/" + ContentHash.of(binary)))
        var result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: resultPath))) as? [String: Any])
        var files = try XCTUnwrap(result["files"] as? [[String: Any]])
        for i in files.indices where files[i]["path"] as? String == "module_link_diamond" { files[i]["hash"] = ContentHash.of(binary) }
        result["files"] = files
        try JSONSerialization.data(withJSONObject: result).write(to: URL(fileURLWithPath: resultPath))

        let r = try run(nomu, ["build", "--verify-cache", "-c", "release", repo + "/" + fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.stderr.contains("error: --verify-cache: link of \(name): differs from its cache entry"
                                        + " (module_link_diamond at byte"), r.stderr)
        XCTAssertTrue(r.stderr.contains("\n    object:build/\(fixture)/data/data.o = "), r.stderr)
        XCTAssertTrue(r.stderr.contains("\n    runtime-archive = "), r.stderr)
    }

    // A build in one checkout serves another at a different path: every module and the binary, byte for byte, with
    // its dSYM (207.6); no input of a job or link key is a path outside the workspace.
    func testCachedBinaryServesAnotherCheckout() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let first = try XCTUnwrap(try build(fixture, ["-c", "release"]).binary)
        let other = (repo as NSString).deletingLastPathComponent + "/elsewhere-" + UUID().uuidString
        try copyTree(from: repo, to: other, entries: ["nomu.yaml", fixture])
        let r = try build(fixture, ["-c", "release"], in: other)
        let second = try XCTUnwrap(r.binary)
        XCTAssertEqual(r.compiled, [], "every module's key is the same from either checkout")
        XCTAssertEqual(r.linked, [])
        XCTAssertEqual(r.linkCached, ["build/" + fixture + "/module_link_diamond"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: second)), try Data(contentsOf: URL(fileURLWithPath: first)))
        let dwarf = "/Contents/Resources/DWARF/module_link_diamond"
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: second + ".dSYM" + dwarf)),
                       try Data(contentsOf: URL(fileURLWithPath: first + ".dSYM" + dwarf)))
        XCTAssertEqual(try output(of: second), "23\n")
    }

    // A second build in a workspace waits while another holds its lock, naming the holder's pid (210).
    func testSecondBuildWaitsForTheLock() throws {
        let lockPath = repo + "/build/.nomu-lock"
        try FileManager.default.createDirectory(atPath: repo + "/build", withIntermediateDirectories: true)
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        _ = "4242\n".withCString { pwrite(fd, $0, 5, 0) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: nomu)
        p.arguments = ["build", repo + "/tests/fixtures/module_link_diamond"]
        p.environment = ProcessInfo.processInfo.environment.merging(["NOMU_CACHE_DIR": cache]) { $1 }
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(p.isRunning, "the build went ahead while the lock was held")
        close(fd)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, stderr)
        XCTAssertTrue(stderr.contains("nomu: waiting for another nomu (pid 4242) building in workspace '\(repo)'"), stderr)
    }

    // A lock file naming a holder that is gone (no process holds the `flock`) does not delay a build.
    func testDeadHolderDoesNotBlock() throws {
        try FileManager.default.createDirectory(atPath: repo + "/build", withIntermediateDirectories: true)
        try write(repo + "/build/.nomu-lock", "999999\n")
        let r = try run(nomu, ["build", repo + "/tests/fixtures/module_link_diamond"], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertFalse(r.stderr.contains("waiting"), r.stderr)
    }

    // A file where the layout puts a directory, and a directory where it puts the binary, are reported and
    // removed (210.3).
    func testStaleLayoutIsCleared() throws {
        let fixture = repo + "/tests/fixtures/module_link_diamond"
        try FileManager.default.createDirectory(atPath: repo + "/build", withIntermediateDirectories: true)
        try write(repo + "/build/tests", "an old binary")
        let first = try run(nomu, ["build", fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(first.status, 0, first.stderr)
        XCTAssertTrue(first.stderr.contains("nomu: removed '\(repo)/build/tests', a file left by an earlier build"), first.stderr)

        let binary = repo + "/build/tests/fixtures/module_link_diamond/module_link_diamond"
        try FileManager.default.removeItem(atPath: binary)
        try FileManager.default.createDirectory(atPath: binary + "/old", withIntermediateDirectories: true)
        let second = try run(nomu, ["build", fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertTrue(second.stderr.contains("nomu: removed '\(binary)', a directory left by an earlier build"), second.stderr)
        XCTAssertEqual(try output(of: binary), "23\n")
    }

    // Several targets build as one plan (task 211): a module they share compiles once, each target gets its binary,
    // and each binary is byte-identical to its single-target build.
    func testSeveralTargetsBuildAsOnePlan() throws {
        let a = "tests/fixtures/module_link_diamond", b = "tests/fixtures/std_module_import"
        let singleA = try XCTUnwrap(try build(a).binary)
        let bytesA = try Data(contentsOf: URL(fileURLWithPath: singleA))
        let singleB = try XCTUnwrap(try build(b).binary)
        let bytesB = try Data(contentsOf: URL(fileURLWithPath: singleB))

        let both = try run(nomu, ["build", repo + "/" + a, repo + "/" + b], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertEqual(both.status, 0, both.stderr)
        let r = try report(for: repo + "/" + a)
        let jobs = r.compiled + r.cached
        XCTAssertEqual(jobs.count, Set(jobs).count, "a module built twice: \(jobs)")
        XCTAssertEqual(r.binaries, [singleA, singleB])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: singleA)), bytesA)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: singleB)), bytesB)
        XCTAssertEqual(try output(of: singleA), "23\n")
    }

    // A planning error in one target stops the whole build before any module compiles.
    func testPlanningErrorInOneTargetStopsTheBuild() throws {
        let ws = "tests/fixtures/multipackage_undeclared"
        let r = try build(ws + "/app", [repo + "/" + ws + "/greet"])
        XCTAssertNil(r.binary)
        XCTAssertEqual(r.compiled, [])
        XCTAssertEqual(r.cached, [])
    }

    // `--explain` says why each module compiled, compared with the last build (task 212): a first build has no
    // record; a body edit that leaves the interface byte-identical names the source and nothing above it; one
    // that changes a function's escape facts names them in every consumer; a setting change names the setting, and
    // the dependencies' `.bir` files a release compile reads and a debug one does not; a build without `--explain`
    // records no inputs, so the next explains only that the key changed.
    func testExplainSaysWhyEachModuleCompiled() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        let source = repo + "/" + fixture + "/data/lib.nomu"
        let data = "nomu.nomu_lang:" + fixture + "/data", left = "nomu.nomu_lang:" + fixture + "/left"
        func lib(passBody: String, base: String) -> String {
            "package class Box {\n    var v: Int\n}\n\npackage fun pass(b: Box) -> Box {\n    return \(passBody)\n}\n\n"
                + "package fun dataBase() -> Int {\n    return pass(Box(v: \(base))).v\n}\n"
        }
        try write(source, lib(passBody: "b", base: "10"))
        let first = try build(fixture, ["--explain"])
        XCTAssertNotNil(first.binary)
        XCTAssertEqual(first.reasons[data], "no previous build recorded")

        try write(source, lib(passBody: "b", base: "11"))
        let body = try build(fixture, ["--explain"])
        XCTAssertEqual(body.reasons[data], "source changed: \(fixture)/data/lib.nomu")
        XCTAssertEqual(body.compiled, [data], "data's interface is unchanged, so nothing above it compiles")
        XCTAssertEqual(try output(of: XCTUnwrap(body.binary)), "25\n")

        try write(source, lib(passBody: "Box(v: b.v)", base: "11"))
        let perf = try build(fixture, ["--explain"])
        XCTAssertEqual(perf.reasons[left], "dependency \(data): perf facts changed (escape summary of pass)")

        let release = try build(fixture, ["--explain", "-c", "release"])
        XCTAssertEqual(release.reasons[left],
                       "dependency nomu.nomu:core: bodies (.bir) now read; dependency nomu.nomu:std/prelude: bodies (.bir) now read; "
                           + "dependency \(data): bodies (.bir) now read; setting opt.inline_imports: false → true; "
                           + "setting opt.level: none → o2; setting opt.mono: none → all; setting opt.overflow_checks: true → false")

        try write(source, lib(passBody: "Box(v: b.v)", base: "12"))
        XCTAssertNotNil(try build(fixture, ["-c", "release"]).binary)
        try write(source, lib(passBody: "Box(v: b.v)", base: "13"))
        let unrecorded = try build(fixture, ["--explain", "-c", "release"])
        XCTAssertEqual(unrecorded.reasons[data],
                       "key changed (the last build did not record its inputs; build with --explain to record them)")
    }

    // `link.debug_info_storage` (207.6): under `objects` (debug) the debug map names each object relative to the
    // workspace; under `dsym` (release) the debug info is in `<binary>.dSYM`, sharing the binary's UUID, and the
    // binary names no object. Neither holds an absolute path.
    func testDebugInfoStorage() throws {
        func uuid(_ path: String) throws -> String {
            let out = try run("/usr/bin/dwarfdump", ["--uuid", path]).stdout
            return String(try XCTUnwrap(out.split(separator: " ").dropFirst().first))
        }
        let fixture = "tests/fixtures/module_link_diamond"
        let debug = try XCTUnwrap(try build(fixture).binary)
        let map = try run("/usr/bin/nm", ["-pa", debug]).stdout.split(separator: "\n").filter { $0.contains(" OSO ") }
        XCTAssertFalse(map.isEmpty)
        for line in map { XCTAssertTrue(line.contains(" OSO build/"), String(line)) }
        XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: debug)).range(of: Data(repo.utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug + ".dSYM"))

        let release = try XCTUnwrap(try build(fixture, ["-c", "release"]).binary)
        XCTAssertEqual(release, debug)
        let dsym = release + ".dSYM"
        XCTAssertTrue(FileManager.default.fileExists(atPath: dsym))
        XCTAssertEqual(try uuid(release), try uuid(dsym))
        // The dSYM holds the objects' debug info, read from the workspace whatever the build's directory, and its
        // relocation map names the binary alone.
        XCTAssertTrue(try run("/usr/bin/dwarfdump", ["--debug-info", dsym]).stdout.contains("DW_TAG_subprogram"))
        let relocations = dsym + "/Contents/Resources/Relocations/aarch64/module_link_diamond.yml"
        XCTAssertTrue(try String(contentsOfFile: relocations, encoding: .utf8)
            .contains("binary-path:     module_link_diamond\n"))
        XCTAssertFalse(try run("/usr/bin/nm", ["-pa", release]).stdout.contains(" OSO "))
        XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: release)).range(of: Data(repo.utf8)))
        XCTAssertEqual(try run("/usr/bin/codesign", ["-v", "--strict", release]).status, 0)
        XCTAssertEqual(try output(of: release), "23\n")

        // Back to `objects`: the dSYM, which no longer describes the binary, is removed.
        XCTAssertNotNil(try build(fixture).binary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dsym))
    }

    // A planning error stops the build before any job: nothing compiles and nothing is written.
    func testPlanningErrorsPrecedeEveryCompile() throws {
        for fixture in ["tests/fixtures/multipackage_undeclared/app", "tests/fixtures/multipackage_cycle/p"] {
            let r = try build(fixture)
            XCTAssertNil(r.binary, fixture)
            XCTAssertEqual(r.compiled, [], fixture)
            XCTAssertEqual(r.cached, [], fixture)
            let workspace = repo + "/" + fixture.split(separator: "/").prefix(3).joined(separator: "/")
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace + "/build"), fixture)
        }
    }

    // A pinned workspace's modules compile as jobs of the consumer's build, into its `build/_external/`.
    func testPinnedWorkspaceModulesAreJobs() throws {
        let r = try build("tests/fixtures/xworkspace_basic/consumer/app")
        let binary = try XCTUnwrap(r.binary)
        XCTAssertTrue(r.compiled.contains("nomu.prov:greet"))
        let consumer = repo + "/tests/fixtures/xworkspace_basic/consumer"
        XCTAssertTrue(FileManager.default.fileExists(atPath: consumer + "/build/_external/nomu.prov/greet/greet.o"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/tests/fixtures/xworkspace_basic/provider/build"))
        XCTAssertEqual(try output(of: binary), "42\n")
    }

    // Settings resolve once per build and reach each module's compile (task 198), read here from the job
    // files. An external takes its own file's value, and the entry's `externals: all` block over it when its
    // config is selected; the language workspace's settings are the same under `debug` and under `tagged`, which
    // extends it, so its host-cache entries are shared. `build/` shows the last build, whatever its configuration (210).
    func testSettingsReachEachModulesCompile() throws {
        let root = repo + "/tests/fixtures/xworkspace_basic"
        try write(root + "/consumer/cfg.yaml", """
            configs:
              tagged: debug
            opt tagged:
              inline: false
            externals:
              all:
                opt tagged:
                  scalar: true

            """)
        try write(root + "/provider/cfg.yaml", "opt:\n  scalar: false\n")

        let plain = try build("tests/fixtures/xworkspace_basic/consumer/app", ["--emit-jobs", "-c", "debug"])
        XCTAssertEqual(plain.binary, root + "/consumer/build/app/app")
        let language = languageEntries()
        let before = try jobSettings([root + "/consumer/build"])
        XCTAssertEqual(before["nomu/cons/app"]?["opt.inline"], "true")
        XCTAssertEqual(before["nomu/prov/greet"]?["opt.scalar"], "false")

        let tagged = try build("tests/fixtures/xworkspace_basic/consumer/app", ["--emit-jobs", "-c", "tagged"])
        XCTAssertEqual(tagged.binary, root + "/consumer/build/app/app")
        XCTAssertEqual(try output(of: XCTUnwrap(tagged.binary)), "42\n")
        let after = try jobSettings([root + "/consumer/build"])
        XCTAssertEqual(after["nomu/cons/app"]?["opt.inline"], "false")
        XCTAssertEqual(after["nomu/prov/greet"]?["opt.inline"], "true")
        XCTAssertEqual(after["nomu/prov/greet"]?["opt.scalar"], "true")
        XCTAssertEqual(tagged.cached, plain.compiled.filter { $0.hasPrefix("nomu.nomu:") })
        XCTAssertEqual(languageEntries(), language)
        for (origin, settings) in before where origin.hasPrefix("nomu/nomu/") {
            XCTAssertEqual(settings["opt.inline"], "true", origin)
        }
    }

    // The binary carries the compiler and the active configs in its `__nomu_config` section (task 198).
    func testBinaryCarriesItsConfiguration() throws {
        func record(_ binary: String) throws -> String {
            let data = try Data(contentsOf: URL(fileURLWithPath: binary))
            let (_, offset, size) = try XCTUnwrap(section(of: data, "__TEXT", "__nomu_config"))
            let text = String(decoding: data.subdata(in: offset..<(offset + size)), as: UTF8.self)
            // The compiler line is the build's commit; the rest is fixed.
            return text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
        }
        let plain = try XCTUnwrap(build("tests/fixtures/xworkspace_basic/consumer/app").binary)
        XCTAssertEqual(try record(plain), """
            active:
              nomu.cons:
                - debug
              externals:
                - release
              language:
                - release

            """)
        let release = try XCTUnwrap(build("tests/fixtures/xworkspace_basic/consumer/app", ["-c", "release"]).binary)
        XCTAssertEqual(try output(of: release), "42\n")
        XCTAssertEqual(try record(release), """
            active:
              nomu.cons:
                - release
              externals:
                - release
              language:
                - release

            """)
    }

    // The optimization level and mono reach every job, externals' and the language workspace's included
    // (190.6 F4): with nothing selected the building workspace's modules compile under `debug` and externals and
    // the language workspace under `release` (172.2); `-c release` gives the building workspace `release` too, and
    // takes every other module from the cache, since its key is unchanged. `-c debug` gives every module `debug`.
    func testReleaseReachesEveryJob() throws {
        let root = repo + "/tests/fixtures/xworkspace_basic"
        let dependencies = ["nomu/prov/greet", "nomu/nomu/std/prelude", "nomu/nomu/runtime"]
        let plain = try build("tests/fixtures/xworkspace_basic/consumer/app", ["--emit-jobs"])
        XCTAssertEqual(try output(of: XCTUnwrap(plain.binary)), "42\n")
        let unselected = try jobSettings([root + "/consumer/build"])
        XCTAssertEqual(unselected["nomu/cons/app"]?["opt.level"], "none")
        XCTAssertEqual(unselected["nomu/cons/app"]?["opt.mono"], "none")
        for origin in dependencies {
            XCTAssertEqual(unselected[origin]?["opt.level"], "o2", origin)
            XCTAssertEqual(unselected[origin]?["opt.mono"], "all", origin)
        }

        let release = try build("tests/fixtures/xworkspace_basic/consumer/app", ["--emit-jobs", "-c", "release"])
        XCTAssertEqual(try output(of: XCTUnwrap(release.binary)), "42\n")
        XCTAssertEqual(release.compiled, ["nomu.cons:app"])
        XCTAssertEqual(Set(release.cached), Set(plain.compiled).subtracting(["nomu.cons:app"]))
        let optimized = try jobSettings([root + "/consumer/build"])
        XCTAssertEqual(optimized["nomu/cons/app"]?["opt.level"], "o2")
        XCTAssertEqual(optimized["nomu/cons/app"]?["opt.mono"], "all")

        let languageBefore = languageEntries()
        let debug = try build("tests/fixtures/xworkspace_basic/consumer/app", ["--emit-jobs", "-c", "debug"])
        XCTAssertEqual(try output(of: XCTUnwrap(debug.binary)), "42\n")
        XCTAssertEqual(debug.cached, ["nomu.cons:app"], "the building workspace's module is as the plain build had it")
        XCTAssertEqual(languageEntries().subtracting(languageBefore).count, languageBefore.count)
        let unoptimized = try jobSettings([root + "/consumer/build"])
        for origin in ["nomu/cons/app"] + dependencies {
            XCTAssertEqual(unoptimized[origin]?["opt.level"], "none", origin)
            XCTAssertEqual(unoptimized[origin]?["opt.mono"], "none", origin)
        }
    }

    // Each job's settings, by origin (`scope/name/path`), from the job files `--emit-jobs` wrote under `dirs`.
    private func jobSettings(_ dirs: [String]) throws -> [String: [String: String]] {
        var found: [String: [String: String]] = [:]
        for dir in dirs {
            for case let rel as String in FileManager.default.enumerator(atPath: dir)! where rel.hasSuffix(".job.json") {
                let data = try Data(contentsOf: URL(fileURLWithPath: dir + "/" + rel))
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let job = try XCTUnwrap(json["job"] as? [String: Any])
                let origin = try XCTUnwrap(job["origin"] as? [String]).joined(separator: "/")
                found[origin] = try XCTUnwrap(job["settings"] as? [String: String])
            }
        }
        return found
    }

    // The host cache's action results (`ac/<key>`), each parsed.
    private func cacheResults() throws -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: cache + "/ac")) ?? [] where !name.hasPrefix(".") {
            let data = try Data(contentsOf: URL(fileURLWithPath: cache + "/ac/" + name))
            out[name] = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        return out
    }

    private func fileNames(_ result: [String: Any]) -> [String] {
        ((result["files"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
    }

    // The keys of the language-workspace modules' results: one per module per distinct set of its settings.
    private func languageEntries() -> Set<String> {
        Set(((try? cacheResults()) ?? [:]).filter {
            (($0.value["inputs"] as? [String: String])?["module"] ?? "").hasPrefix("nomu.nomu:")
        }.keys)
    }

    // The path of the action result that holds the output `file`.
    private func result(holding file: String) throws -> String {
        let key = try XCTUnwrap(try cacheResults().first { fileNames($0.value).contains(file) }?.key, file)
        return cache + "/ac/" + key
    }

    // The CAS blob of the output `file`.
    private func blob(of file: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: try result(holding: file)))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entry = try XCTUnwrap((result["files"] as? [[String: Any]])?.first { $0["path"] as? String == file })
        return cache + "/cas/" + (try XCTUnwrap(entry["hash"] as? String))
    }

    // A host-cache action result records the job's key, its module and its outputs; the key's named inputs are
    // computed only when asked for (`--verify-cache`).
    func testHostCacheEntryRecordsItsKey() throws {
        let r = try build("tests/fixtures/std_module_import")
        XCTAssertNotNil(r.binary)
        let results = try cacheResults()
        for module in r.compiled {
            let (key, result) = try XCTUnwrap(results.first { ($0.value["inputs"] as? [String: String])?["module"] == module }, module)
            XCTAssertEqual(result["inputs"] as? [String: String], ["key": key, "module": module])
            XCTAssertFalse(fileNames(result).isEmpty, module)
        }
    }

    // A host-cache entry naming a blob that no longer matches its digest is discarded and recompiled; the other
    // entries are served. A leftover temporary file changes nothing.
    func testDamagedHostCacheEntryIsRebuilt() throws {
        let first = try build("tests/fixtures/std_module_import")
        XCTAssertNotNil(first.binary)
        let language = first.compiled.filter { $0.hasPrefix("nomu.nomu:") }
        let preludeBlob = try blob(of: "prelude.o")
        var object = try Data(contentsOf: URL(fileURLWithPath: preludeBlob))
        object[object.count / 2] ^= 0xff
        try object.write(to: URL(fileURLWithPath: preludeBlob))
        try write(cache + "/cas/.tmp-leftover", "partial")

        let second = try build("tests/fixtures/std_module_import")
        XCTAssertEqual(try output(of: XCTUnwrap(second.binary)), try output(of: XCTUnwrap(first.binary)))
        XCTAssertEqual(second.compiled, ["nomu.nomu:std/prelude"])
        XCTAssertEqual(second.cached.filter { $0.hasPrefix("nomu.nomu:") }, language.filter { $0 != "nomu.nomu:std/prelude" })

        // A damaged runtime archive is rebuilt the same way.
        try write(try blob(of: "nomu-runtime.a"), "ruined")
        let third = try build("tests/fixtures/std_module_import")
        XCTAssertEqual(try output(of: XCTUnwrap(third.binary)), try output(of: XCTUnwrap(first.binary)))
        XCTAssertEqual(third.cached, first.compiled)
    }

    // The entry workspace's `cache.root` places the host cache; another workspace's is its own builds' and is
    // ignored; `NOMU_CACHE_DIR` takes precedence; a package's `cfg.yaml` may not set it.
    func testCacheRootSetting() throws {
        let fixture = "tests/fixtures/module_link_diamond"
        try write(repo + "/cfg.yaml", "cache:\n  root: .nomu-cache\n")
        let first = try buildWithoutCacheDir(repo + "/" + fixture)
        XCTAssertEqual(first.status, 0, first.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/.nomu-cache/ac"))
        let second = try buildWithoutCacheDir(repo + "/" + fixture)
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertEqual(try report(for: repo + "/" + fixture).compiled, [])

        XCTAssertNotNil(try build(fixture).binary)
        XCTAssertFalse(try cacheResults().isEmpty, "NOMU_CACHE_DIR takes precedence")

        try write(repo + "/" + fixture + "/data/cfg.yaml", "cache:\n  root: elsewhere\n")
        let r = try run(nomu, ["build", repo + "/" + fixture], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.stderr.contains("`cache.root` is a build setting, set only in a workspace's `cfg.yaml`"), r.stderr)
    }

    // A pinned workspace's `cache.root` applies to its own builds; a consumer's build uses its own.
    func testExternalCacheRootIsIgnored() throws {
        let root = repo + "/tests/fixtures/xworkspace_basic"
        try write(root + "/consumer/cfg.yaml", "cache:\n  root: consumer-cache\n")
        try write(root + "/provider/cfg.yaml", "cache:\n  root: provider-cache\n")
        let r = try buildWithoutCacheDir(root + "/consumer/app")
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(try output(of: root + "/consumer/build/app/app"), "42\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/consumer/consumer-cache/ac"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/provider/provider-cache"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/consumer/provider-cache"))
    }

    // `nomu build <target>` with `NOMU_CACHE_DIR` unset, so the configuration places the cache.
    private func buildWithoutCacheDir(_ target: String) throws -> (status: Int32, stdout: String, stderr: String) {
        var env = ProcessInfo.processInfo.environment
        env["NOMU_CACHE_DIR"] = nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nomu)
        p.arguments = ["build", target]
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    // A wrong `cfg.yaml` or selection stops the build before any compile, with the file's position.
    func testConfigurationErrorsPrecedeEveryCompile() throws {
        let root = repo + "/tests/fixtures/xworkspace_basic"
        try write(root + "/consumer/cfg.yaml", "opt:\n  inlin: false\n")
        let r = try run(nomu, ["build", root + "/consumer/app"], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.stderr.contains("consumer/cfg.yaml:2:3: error: unknown setting `opt.inlin`; did you mean `opt.inline`?"), r.stderr)
        XCTAssertEqual(r.stdout, "")
        try FileManager.default.removeItem(atPath: root + "/consumer/cfg.yaml")
        let unknown = try run(nomu, ["build", "-c", "nope", root + "/consumer/app"], env: ["NOMU_CACHE_DIR": cache])
        XCTAssertNotEqual(unknown.status, 0)
        XCTAssertTrue(unknown.stderr.contains("error: -c nope: `nope` is not a declared config"), unknown.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/consumer/build"))
    }

    private func write(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    // `nomu tool symbolize` names a saved fiber dump's frames from the binary's dSYM (a release build keeps one),
    // and refuses a report from another build of the program.
    func testSymbolizeFiberDump() throws {
        let fixture = "tests/fixtures/fiber_deadlock"
        let binary = try XCTUnwrap(try build(fixture, ["-c", "release"]).binary)
        let dump = try run(binary)
        XCTAssertEqual(dump.status, 2)
        XCTAssertTrue(dump.stderr.contains("all fibers are asleep"), dump.stderr)
        let report = NSTemporaryDirectory() + "nomu-symbolize-\(UUID().uuidString).txt"
        try write(report, dump.stderr)
        defer { try? FileManager.default.removeItem(atPath: report) }
        let named = try run(nomu, ["tool", "symbolize", binary, report])
        XCTAssertEqual(named.status, 0, named.stderr)
        XCTAssertTrue(named.stdout.contains("fiber 1 [task join]:"), named.stdout)
        XCTAssertTrue(named.stdout.contains("main.nomu:"), named.stdout)

        try write(report, dump.stderr.replacingOccurrences(of: "nomu-crash: image: ", with: "nomu-crash: image: 0"))
        let refused = try run(nomu, ["tool", "symbolize", binary, report])
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.stderr.contains("is build"), refused.stderr)
    }

    // The GC frame table (`src/llvmpasses/GCFrameTable.cpp`): a built binary carries a sorted directory and no
    // LLVM stack maps, collects correctly with roots in two modules' frames, and has lost an unused function
    // with stops (its marker string) along with its entry.
    func testFrameTableSurvivesTheLink() throws {
        let r = try build("tests/fixtures/gc_roots_across_modules")
        let binary = try XCTUnwrap(r.binary)
        XCTAssertEqual(try run(binary, env: ["NOMU_GC_STRESS": "65536"]).stdout, "2014000\n6042\n")

        let data = try Data(contentsOf: URL(fileURLWithPath: binary))
        XCTAssertNil(section(of: data, "__LLVM_STACKMAPS", "__llvm_stackmaps"), "no LLVM stack maps")
        XCTAssertNil(section(of: data, "__DATA_CONST", "__nomu_frameidx"), "no post-link index")
        let (address, fileOffset, size) = try XCTUnwrap(section(of: data, "__TEXT", "__nomu_frmdir"))
        XCTAssertGreaterThan(size, 0)
        XCTAssertEqual(size % 8, 0)
        func i32(_ o: Int) -> Int64 { Int64(data.subdata(in: o..<(o + 4)).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) }
        var previous: Int64 = 0
        for k in 0..<(size / 8) {
            let function = Int64(address) + Int64(k * 8) + i32(fileOffset + k * 8)
            XCTAssertGreaterThanOrEqual(function, previous, "directory sorted at entry \(k)")
            previous = function
        }
        XCTAssertNil(data.range(of: Data("frame-table-unused-marker".utf8)), "the unused function was dropped")
    }

    // The driver redoes the linker's signature after changing the binary (CodeSignature.swift): the
    // signature verifies, stays linker-signed ad hoc, and names the binary.
    func testBinarySignatureVerifies() throws {
        let r = try build("tests/fixtures/gc_roots_across_modules")
        let binary = try XCTUnwrap(r.binary)
        let verify = try run("/usr/bin/codesign", ["-v", "--strict", binary])
        XCTAssertEqual(verify.status, 0, verify.stderr)
        let details = try run("/usr/bin/codesign", ["-d", "-v", binary]).stderr
        XCTAssertTrue(details.contains("Identifier=\((binary as NSString).lastPathComponent)\n"), details)
        XCTAssertTrue(details.contains("adhoc,linker-signed"), details)
    }

    // The language workspace's sources are copied under the host cache for reporting. Its modules' debug info
    // records `/nomu-src/nomu.nomu/…` (`DebugPaths`), and the binary's `.lldbinit` maps that prefix to the copy;
    // a copy holding other sources (a `.digest` mismatch) is replaced.
    func testLanguageSourcesCopiedForReporting() throws {
        let r = try build("tests/fixtures/gc_roots_across_modules")
        let binary = try XCTUnwrap(r.binary)
        let copy = cache + "/source"
        let prelude = copy + "/std/prelude/prelude.nomu"
        XCTAssertTrue(FileManager.default.fileExists(atPath: prelude))
        let digest = try String(contentsOfFile: copy + "/.digest", encoding: .utf8)
        let object = try Data(contentsOf: URL(fileURLWithPath: repo + "/build/_external/nomu.nomu/std/prelude/prelude.o"))
        XCTAssertNotNil(object.range(of: Data("/nomu-src/nomu.nomu/std/prelude".utf8)), "debug info records the fixed form")
        XCTAssertNil(object.range(of: Data(cache.utf8)), "no host-cache path in debug info")
        XCTAssertNil(object.range(of: Data("<nomu>/".utf8)), "no virtual path in debug info")
        let lldbInit = try String(contentsOfFile: binary + ".lldbinit", encoding: .utf8)
        XCTAssertTrue(lldbInit.contains("settings append target.source-map /nomu-src/nomu.nomu \"\(copy)\"\n"), lldbInit)
        XCTAssertTrue(lldbInit.contains("settings append target.source-map /nomu-src/nomu.nomu_lang \"\(repo)\"\n"), lldbInit)

        try "stale".write(toFile: copy + "/.digest", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: prelude)
        XCTAssertNotNil(try build("tests/fixtures/gc_roots_across_modules").binary)
        XCTAssertEqual(try String(contentsOfFile: copy + "/.digest", encoding: .utf8), digest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prelude))
    }

    // `build`, `run`, `test` and `query` need a workspace (modules.md §Manifest): a package with no `nomu.yaml`
    // above it fails with one message and compiles nothing.
    func testCommandsRequireAWorkspace() throws {
        let dir = (repo as NSString).deletingLastPathComponent + "/loose-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "{ \"name\": \"loose\" }".write(toFile: dir + "/pkg.json", atomically: true, encoding: .utf8)
        try "fun main() {}\n".write(toFile: dir + "/main.nomu", atomically: true, encoding: .utf8)
        for command in ["build", "run", "test", "query"] {
            let r = try run(nomu, [command, dir], env: ["NOMU_CACHE_DIR": cache])
            XCTAssertNotEqual(r.status, 0, command)
            XCTAssertTrue(r.stderr.contains("no nomu.yaml found at or above"), "\(command): \(r.stderr)")
            XCTAssertEqual(r.stdout, "", command)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/build"))
    }

    private func run(_ exe: String, _ args: [String] = [], env: [String: String] = [:]) throws
        -> (status: Int32, stdout: String, stderr: String)
    {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    // A 64-bit Mach-O section's address, file offset and size.
    private func section(of d: Data, _ segment: String, _ name: String) -> (UInt64, Int, Int)? {
        func u32(_ o: Int) -> UInt32 { d.subdata(in: o..<(o + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        func u64(_ o: Int) -> UInt64 { d.subdata(in: o..<(o + 8)).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) } }
        func str(_ o: Int) -> String { String(decoding: d.subdata(in: o..<(o + 16)).prefix { $0 != 0 }, as: UTF8.self) }
        var off = 32
        for _ in 0..<Int(u32(16)) {
            if u32(off) == 0x19 {   // LC_SEGMENT_64
                var s = off + 72
                for _ in 0..<Int(u32(off + 64)) {
                    if str(s) == name && str(s + 16) == segment { return (u64(s + 32), Int(u32(s + 48)), Int(u64(s + 40))) }
                    s += 80
                }
            }
            off += Int(u32(off + 4))
        }
        return nil
    }

    // Copy `entries` of `from` (files and trees, following symlinks) into `to`.
    private func copyTree(from: String, to: String, entries: [String]) throws {
        let fm = FileManager.default
        for entry in entries {
            let src = from + "/" + entry
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
            let files = isDir.boolValue
                ? (fm.enumerator(atPath: src)?.allObjects as? [String] ?? []).map { entry + "/" + $0 } : [entry]
            for f in files {
                var fileIsDir: ObjCBool = false
                guard fm.fileExists(atPath: from + "/" + f, isDirectory: &fileIsDir), !fileIsDir.boolValue else { continue }
                let dst = to + "/" + f
                try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Data(contentsOf: URL(fileURLWithPath: from + "/" + f)).write(to: URL(fileURLWithPath: dst))
            }
        }
    }
}
