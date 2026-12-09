# Standard library — core types + basic I/O

**Avenue:** Usability · **Type/Lifecycle:** `user-facing · needs-design` (language + stdlib + runtime)
· **Size:** L · **Status:** needs-design (GC gate lifted, M6 done) · **Source:** deferred.md
(2026-08-18)

The named stdlib track. High-stakes sub-decisions are split into their own docs:
[String / UTF-8 model](121-string-utf8-model.md), [numeric semantics](122-numeric-semantics.md),
[copy-on-write collections](276-copy-on-write-collections.md) (after [123](123-move-semantics.md)'s no-go on move
semantics).

**► Package layering settled by the modules design** ([174](174-prelude-as-packages.md),
[`../../language/modules.md`](../../language/modules.md)): `core` is the *only* non-Nomu-source package
(built-in types + functions + the libc/FFI boundary); `std` is the pure-Nomu, non-privileged library
this task builds, with a curated prelude subset auto-imported; `runtime` is pure-Nomu and privileged.
So the "C `core` floor vs Nomu" placement below now has a rule: native floor → `core`, everything this
task adds → `std` on top of `core`. Today's `core.nomu` contents (`Option`/`Result`/helpers) migrate
into `std`.

## What — two clusters

- **Core data types:** strings (the UTF-8 decisions), numbers, collections. Decide where each belongs
  (C `core` floor vs Nomu — M4.13), then create or polish. Includes **`String` ↔ `Array<UInt8>` interop**
  (relocated from [121](121-string-utf8-model.md): `from`/`to Array<UInt8>`) — build it when a real consumer
  lands (raw byte-buffer I/O, or encoding/decoding like base64), which shapes whether the array is owned or
  borrowed and where the copy happens. The byte-level `String` already exposes byte reads via `byte(at:)`.
- **Basic I/O to get programs started:** file I/O and network I/O on the colorless blocking model
  (syscall offload, `runtime.md` §5). Likely also env, process, time, stdio.
  - **Open (stdio): whether `readLine` flushes stdout before it waits.** Today `print` output is buffered
    when stdout is a pipe and flushed only at exit, so a prompt printed before `readLine` never shows on a
    pipe, and on a terminal only after a newline. C++ ties `cin` to `cout` and flushes before every read.
    Found in [158.6](158-gc-packaging.md), where the suite needed a signal from a waiting program and used
    stderr, which is unbuffered.

## Cross-cutting — where does it belong

Each primitive sits somewhere on the C `core` floor ↔ pure-Nomu axis. That placement couples with
[self-hosting](128-self-hosting-runtime.md) (removing the C floor pulls these into Nomu) and
[modules](100-modules.md) (the stdlib as modules with interfaces). Decide per-primitive, consistent with
those directions.

## Dependencies

- Collections + strings want **[raw-memory / byte-buffer primitives](125-unsafe-raw-memory.md)** and the
  GC (done).
- I/O wants the async runtime (done), the **syscall-offload path** (`runtime.md` §5), and
  **[error handling](115-error-handling.md)** (`Result` — I/O fails). Syscalls are already reachable: the
  privileged C runtime can expose a blessed I/O primitive set as builtins (like `print`), so I/O
  needs **no general first-class FFI** — [FFI](130-ffi-c-abi.md) enters only under the self-hosting path
  or for user bindings.

## Discipline

Drive priorities by language benchmarks: build the lowest primitives first (String, byte buffers, raw
memory, collections), measure, and let real programs set the order.

## Roadmap assessment (three-head)

**Yes — a named stdlib track.** Architecture (C-floor-vs-Nomu placement + module packaging),
performance envelope (the stdlib *is* the perf floor), programmer expectations (the daily surface).
Call out **String/UTF-8** and **numeric overflow** as their own high-stakes decisions.

## Refs

deferred.md "Standard library: core types + basic I/O"; `runtime.md` §5 (syscall offload);
M4.13 (C `core` floor); `arr_*.nomu`, `double_core.nomu`.
