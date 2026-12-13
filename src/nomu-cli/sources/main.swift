import Foundation
import cli
import driver
import settings

// The `nomu` driver (task 173.5.1). Every entry is a subcommand: `build`/`run`/`test`/`query` for people, `tool` for infrequent tools,
// and `compile`, the per-module job for tools that divide a build into processes (task 190, D9). The command
// tree is declared here and parsed by `src/cli`.

let nomuVersion = "nomu 0.1.0-dev"

// The flags and options every building command (`build`, `run`, `test`) takes. The debug views apply to the
// entry module; the hidden switches serve the test suite.
let buildFlags: [Flag] = [
    Flag("emit-ast", help: "also emit the entry module's parsed AST (<name>.ast)"),
    Flag("emit-noir", help: "also emit the entry module's NOIR, the Nomu typed IR (<name>.noir)"),
    Flag("emit-ssair", help: "also emit the entry module's SSAIR, the optimizer IR (<name>.ssair)"),
    Flag("emit-nmi", help: "emit the entry module's public interface (<name>.nmi) and stop"),
    Flag("emit-llvm", help: "also emit the entry module's LLVM IR from the egress, pre-opt (<name>.ll)"),
    Flag("allow-core-import", help: "let user code import the language workspace's `core` package (test suite only)",
         hidden: true),
    Flag("explain", help: "say why each module compiled, compared with the last build, and record this build's "
         + "inputs for the next"),
    Flag("emit-jobs", help: "write each module's job file beside its outputs", hidden: true),
    Flag("no-history", help: "leave this build out of the build history", hidden: true),
]
let buildOptionList: [Opt] = [
    Opt("config", short: "c", valueName: "names",
        help: "select configs from cfg.yaml (repeat, or separate with commas); default: debug, or test for `test`",
        isList: true),
    Opt("runtime-subset", valueName: "names", help: "functions compiled under the runtime subset",
        isList: true, commaSplit: true),
    Opt("stop", valueName: "stage", help: "halt after STAGE (`plan` prints the build plan)",
        choices: ["plan", "ast", "noir", "ssair", "llvm", "binary"]),
]

let tool = Command("nomu", summary: "The Nomu compiler and build driver.",
    subcommands: [
        Command("compile", summary: "compile one module from a job file (a tool interface; builds use `build`)",
            positionals: [Positional("job", help: "the job file: one module's inputs, outputs and options")]),
        Command("build", summary: "build a module or package",
            flags: buildFlags + [
                Flag("verify-cache",
                     help: "compile every module, taking nothing from the cache, and fail if a cache entry under "
                         + "a module's key differs from its compile"),
            ],
            options: buildOptionList,
            positionals: [Positional("targets", help: "module or package directories (default: .)",
                                     variadic: true, required: false)]),
        Command("run", summary: "build and run an executable module",
            flags: buildFlags, options: buildOptionList,
            positionals: [Positional("target", help: "executable module directory (default: .)",
                                     required: false)],
            passthrough: true),
        Command("test", summary: "build and run test modules",
            flags: buildFlags, options: buildOptionList,
            positionals: [Positional("targets", help: "declared test modules, built as one plan (default: .)",
                                     variadic: true, required: false)]),
        Command("query", summary: "print package metadata as JSON",
            positionals: [Positional("target", help: "module or package directory (default: .)",
                                     required: false)]),
        Command("tool", summary: "infrequent tools",
            subcommands: [
                Command("symbolize", summary: "name the frames of a crash report or fiber dump, or the sites of a copy report, a program wrote",
                    positionals: [Positional("binary", help: "the program that wrote the report"),
                                  Positional("report", help: "the report file (default: standard input)",
                                             required: false)]),
            ]),
    ])

switch parse(tool, Array(CommandLine.arguments.dropFirst()), version: nomuVersion) {
case .help(let text):
    print(text, terminator: "")
    exit(0)
case .version(let v):
    print(v)
    exit(0)
case .error(let message):
    fputs(message, stderr)
    exit(1)
case .run(let args):
    runOnLargeStack { dispatch(args) }
}

// Run `body` on a thread with a 1 GiB stack and wait for it; `body` ends the process. The compiler's passes
// recurse over the program's trees (one level per nested expression, several KiB a level in type checking),
// which overflows the main thread's 8 MB at about a thousand levels. The stack is reserved address space;
// pages are committed only as they are touched.
func runOnLargeStack(_ body: @escaping () -> Void) -> Never {
    final class Box { let body: () -> Void; init(_ body: @escaping () -> Void) { self.body = body } }
    var attr = pthread_attr_t()
    pthread_attr_init(&attr)
    pthread_attr_setstacksize(&attr, 1 << 30)
    var thread: pthread_t? = nil
    let arg = Unmanaged.passRetained(Box(body)).toOpaque()
    let rc = pthread_create(&thread, &attr, { raw in
        Unmanaged<Box>.fromOpaque(raw).takeRetainedValue().body()
        return nil
    }, arg)
    pthread_attr_destroy(&attr)
    if rc != 0 {
        Unmanaged<Box>.fromOpaque(arg).takeRetainedValue().body()
        exit(0)
    }
    pthread_join(thread!, nil)
    exit(0)
}

func dispatch(_ args: Parsed) {
    switch args.commandPath.last {
    case "compile":
        exit(runCompile(args) ? 0 : 1)
    case "build":
        exit(runBuild(args) ? 0 : 1)
    case "run":
        exit(runRun(args))
    case "test":
        exit(runTest(args) ? 0 : 1)
    case "query":
        exit(runQuery(args) ? 0 : 1)
    case "symbolize":
        exit(symbolize(binary: args.positional("binary") ?? "", report: args.positional("report")) ? 0 : 1)
    case let sub:
        fputs("nomu \(sub ?? "?"): not yet implemented\n", stderr)
        exit(1)
    }
}

// `nomu compile <job file>` — the per-module job (D9 of task 190): compile exactly one module from the
// inputs, outputs and options its job file names. No planning, discovery or linking.
func runCompile(_ args: Parsed) -> Bool {
    guard let path = args.positional("job") else { fputs("error: no job file given\n", stderr); return false }
    let file: JobFile
    do { file = try JobFile.decode(Data(contentsOf: URL(fileURLWithPath: path))) }
    catch { fputs("error: cannot read job file '\(path)': \(error)\n", stderr); return false }
    let timings = Timings()
    return compile(file.job, options: file.options, timings: timings)
}

// The options shared by `build`, `run` and `test`. The choice option `--stop` is already validated by the
// parser, so its rawValue conversion holds.
func buildOptions(_ args: Parsed) -> EmitOptions {
    var options = EmitOptions()
    options.ast = args.has("emit-ast")
    options.noir = args.has("emit-noir")
    options.ssair = args.has("emit-ssair")
    options.nmi = args.has("emit-nmi")
    options.llvm = args.has("emit-llvm")
    options.allowCoreImport = args.has("allow-core-import")
    options.emitJobs = args.has("emit-jobs")
    options.explain = args.has("explain")
    options.noHistory = args.has("no-history")
    options.verifyCache = args.has("verify-cache")
    options.subsetFuncs.formUnion(args.values("runtime-subset"))
    if let s = args.value("stop") { options.stopAt = Stage(rawValue: s) ?? .binary }
    return options
}

// `nomu build [targets…]` — resolve each target directory to a module and build them all as one plan (task 211;
// default: the current directory), so a module they share compiles once. One module per target; `//path/...`
// expansion is the deferred label surface (173.5.2).
func runBuild(_ args: Parsed) -> Bool {
    var targets = args.positionals("targets")
    if targets.isEmpty { targets = ["."] }
    let r = buildTargetsResult(paths: targets, options: buildOptions(args), selection: ConfigSelection(args.values("config")))
    return r.binary != nil && r.cacheMismatches.isEmpty
}

// `nomu run [target] [-- args]` — build the target module (default: the current directory) and exec it,
// forwarding the post-`--` args and the exit status. A non-executable module (no `main`) fails the build.
func runRun(_ args: Parsed) -> Int32 {
    let target = args.positional("target") ?? "."
    return runTarget(path: target, args: args.passthrough, options: buildOptions(args),
                     selection: ConfigSelection(args.values("config")))
}

// `nomu test [target]` — build and run test modules (default target: the current directory). A path
// resolves the same way `build`/`run` resolve it (a container package root runs its declared `tests` set).
// Each test module is a binary with white-box `test import` access; the case runner is task 161.
func runTest(_ args: Parsed) -> Bool {
    var targets = args.positionals("targets")
    if targets.isEmpty { targets = ["."] }
    return testPackages(targets: targets, options: buildOptions(args),
                        selection: ConfigSelection(args.values("config"), defaultConfig: "test"))
}

// `nomu query [target]` — print the package metadata (modules, dep edges, externals) as JSON on stdout.
func runQuery(_ args: Parsed) -> Bool {
    let target = args.positional("target") ?? "."
    return queryPackage(target: target)
}
