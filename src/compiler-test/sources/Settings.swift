import Foundation

// Named settings — the manifest's only way to change how a fixture is compiled or how its binary runs.
// A case, group or dimension value names a setting by meaning (`gc_stress_bytes: 4096`); this table maps
// each name to its stage and to the mechanism that carries it: a config selected on `nomu build` (declared
// in the repository's root `cfg.yaml`) for compile settings, an environment variable for run settings. A
// name missing from the table is a manifest error, so a mistyped or retired knob cannot pass silently.

enum Stage { case compile, run }

// A setting's manifest value: a boolean, an integer or a string.
enum SettingValue: Decodable, Equatable {
    case bool(Bool), int(Int), string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else { self = .string(try c.decode(String.self)) }
    }

    var text: String {
        switch self {
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .string(let s): return s
        }
    }
}

typealias Settings = [String: SettingValue]

// How a setting reaches its stage. `configWhen`: the config selected when the value equals the given
// boolean. `configChoice`: the config named by a prefix and the value, one of the given choices. `envWhen`:
// the variable set to `1` when the value equals the given boolean. `envValue`: the variable set to the value.
enum Carrier {
    case configWhen(Bool, String)
    case configChoice(String, [String])
    case envWhen(Bool, String)
    case envValue(String)
}

struct SettingDef {
    let stage: Stage
    let carrier: Carrier
    let help: String
}

let settingTable: [String: SettingDef] = [
    // Compile settings.
    "optimize":           SettingDef(stage: .compile, carrier: .configWhen(true, "release"),
                                     help: "release pipeline (LLVM -O2)"),
    "mono":               SettingDef(stage: .compile, carrier: .configChoice("mono_", ["none", "edge", "all"]),
                                     help: "which generics are specialized: none (compiled once), edge or all (`opt.mono`)"),
    "array_uniqueness":   SettingDef(stage: .compile, carrier: .configWhen(false, "no_array_uniqueness"),
                                     help: "make an array a loop writes unique before the loop (`opt.array_uniqueness`, default on)"),
    "overflow_checks":    SettingDef(stage: .compile, carrier: .configWhen(true, "overflow_checks"),
                                     help: "trap on `+ - *` overflow in a release build too (`opt.overflow_checks`; on in debug)"),
    "inline":             SettingDef(stage: .compile, carrier: .configWhen(false, "no_inline"),
                                     help: "SSAIR inlining (default on)"),
    "inline_imports":     SettingDef(stage: .compile, carrier: .configWhen(false, "no_inline_imports"),
                                     help: "cross-module inlining of dependencies' small bodies (`opt.inline_imports`; on in release)"),
    "escape":             SettingDef(stage: .compile, carrier: .configWhen(false, "no_escape"),
                                     help: "escape analysis and stack promotion (default on)"),
    "scalar":             SettingDef(stage: .compile, carrier: .configWhen(false, "no_scalar"),
                                     help: "scalar promotion (default on)"),
    "devirt":             SettingDef(stage: .compile, carrier: .configWhen(false, "no_devirt"),
                                     help: "devirtualization (default on)"),
    "rt_prelude":         SettingDef(stage: .compile, carrier: .configWhen(true, "rt_prelude"),
                                     help: "compile against the runtime prelude (fixtures that call rt* directly)"),
    "runtime_tier":       SettingDef(stage: .compile, carrier: .configWhen(true, "runtime_tier"),
                                     help: "admit the fixture to the runtime tier (calls `Runtime` intrinsics directly)"),
    "gc_immix":           SettingDef(stage: .compile, carrier: .configWhen(true, "gc_immix"),
                                     help: "the `immix` collector plan: whole-heap collection, no write barrier (`gc.plan`)"),
    "gc_record":          SettingDef(stage: .compile, carrier: .configWhen(true, "gc_record"),
                                     help: "the collector's recorder at `limited` (`gc.record`)"),
    "gc_record_full":     SettingDef(stage: .compile, carrier: .configWhen(true, "gc_record_full"),
                                     help: "the collector's recorder at `full`: allocation counted (`gc.record`)"),
    "lint_copies":        SettingDef(stage: .compile, carrier: .configWhen(true, "lint_copies"),
                                     help: "warn at each array write a copy in the same function makes copy (`lint.copies`)"),
    // Run settings.
    "gc_stress_bytes":    SettingDef(stage: .run, carrier: .envValue("NOMU_GC_STRESS"),
                                     help: "a collection every N bytes a carrier allocates"),
    "stress_major_every": SettingDef(stage: .run, carrier: .envValue("NOMU_GC_STRESS_MAJOR_EVERY"),
                                     help: "under gc_stress_bytes, every Nth stress collection is a major"),
    "nursery_blocks":     SettingDef(stage: .run, carrier: .envValue("NOMU_NURSERY_RESERVE"),
                                     help: "minor collection when the nursery fills N 32 KiB blocks"),
    "gc_threads":         SettingDef(stage: .run, carrier: .envValue("NOMU_GC_THREADS"),
                                     help: "the most threads a minor collection traces on (the coordinator and parked carriers)"),
    "gc_parallel_min":    SettingDef(stage: .run, carrier: .envValue("NOMU_GC_PARALLEL_MIN"),
                                     help: "objects and roots a minor's coordinator handles before it recruits helpers; 0: at once, every helper"),
    "gc_ages":            SettingDef(stage: .run, carrier: .envValue("NOMU_GC_AGES"),
                                     help: "minors a survivor stays young before promotion (0: promote all)"),
    "gc_verify":          SettingDef(stage: .run, carrier: .envValue("NOMU_GC_VERIFY"),
                                     help: "1: check the collector's invariants at every collection (a fatal report on the first broken one)"),
    "gc_percent":         SettingDef(stage: .run, carrier: .envValue("NOMU_GC_PERCENT"),
                                     help: "heap growth: after a major the limit is the live data × (1 + N/100)"),
    "heap_max":           SettingDef(stage: .run, carrier: .envValue("NOMU_HEAP_MAX"),
                                     help: "the heap's reservation and largest size, in bytes or with a suffix (`16MiB`)"),
    "mature_floor":       SettingDef(stage: .run, carrier: .envValue("NOMU_MATURE_FLOOR"),
                                     help: "mature-space size below which every collection is major"),
    "stack_move":         SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_MOVE"),
                                     help: "move a fiber's stack at every resume and protect the old one"),
    "stack_move_checks":  SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_MOVE_CHECKS"),
                                     help: "move a fiber's stack at every Nth function-entry stack check"),
    "stack_shrink":       SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_SHRINK"),
                                     help: "move every stopped fiber's stack at every collection, halving where it can"),
    "stack_stats":        SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_STATS"),
                                     help: "print stack moves and shrink passes, their bytes and time, at exit"),
    "stack_start":        SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_START"),
                                     help: "a new fiber's stack size in bytes (a power of two, at least 32 KiB)"),
    "stack_max":          SettingDef(stage: .run, carrier: .envValue("NOMU_STACK_MAX"),
                                     help: "the size in bytes past which a fiber's stack does not grow"),
    "preempt":            SettingDef(stage: .run, carrier: .envValue("NOMU_PREEMPT"),
                                     help: "0 turns off preemption (the monitor thread)"),
    "defer_wake":         SettingDef(stage: .run, carrier: .envValue("NOMU_DEFER_WAKE"),
                                     help: "0 makes every readying into the run-queue slot wake a carrier at once"),
    "traceback":          SettingDef(stage: .run, carrier: .envValue("NOMU_TRACEBACK"),
                                     help: "`all`: a fault dumps every fiber after its backtrace (Go's GOTRACEBACK)"),
    "leak_report":        SettingDef(stage: .run, carrier: .envValue("NOMU_LEAK_REPORT"),
                                     help: "1: when `main` returns, report the fibers that can never wake"),
    "copy_report":        SettingDef(stage: .run, carrier: .envValue("NOMU_COPY_REPORT"),
                                     help: "1: when the program ends, report the array copies by site"),
]

// The manifest decoder's snake_case conversion also rewrites dictionary keys (`gc_record` arrives as `gcRecord`),
// so a setting is looked up with underscores and case ignored.
private func normalized(_ s: String) -> String { s.replacingOccurrences(of: "_", with: "").lowercased() }
private let settingName: [String: String] =
    Dictionary(uniqueKeysWithValues: settingTable.keys.map { (normalized($0), $0) })

// What a stage's settings become: arguments and environment variables. Fails on an unknown name, a
// setting used at the wrong stage, or a value of the wrong kind.
func lower(_ settings: Settings, at stage: Stage, in owner: String) -> (args: [String], env: [String: String]) {
    var args: [String] = []
    var env: [String: String] = [:]
    for (raw, value) in settings.sorted(by: { $0.key < $1.key }) {
        guard let name = settingName[normalized(raw)], let def = settingTable[name] else {
            let name = raw
            die("\(owner): unknown setting '\(name)' (known: \(settingTable.keys.sorted().joined(separator: ", ")))")
        }
        guard def.stage == stage else {
            die("\(owner): '\(name)' is a \(def.stage == .compile ? "compile" : "run") setting")
        }
        switch def.carrier {
        case .configWhen(let when, let config):
            guard case .bool(let b) = value else { die("\(owner): '\(name)' takes true or false") }
            if b == when { args.append("--config=" + config) }
        case .configChoice(let prefix, let choices):
            guard case .string(let v) = value, choices.contains(v) else {
                die("\(owner): '\(name)' takes one of \(choices.joined(separator: ", "))")
            }
            args.append("--config=" + prefix + v)
        case .envWhen(let when, let variable):
            guard case .bool(let b) = value else { die("\(owner): '\(name)' takes true or false") }
            if b == when { env[variable] = "1" }
        case .envValue(let variable):
            env[variable] = value.text
        }
    }
    return (args, env)
}
