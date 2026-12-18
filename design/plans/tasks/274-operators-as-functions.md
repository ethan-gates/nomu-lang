# Operators as functions

**Avenue:** Usability · **Type/Lifecycle:** `language-feature · done` · **Size:** L · **Status:** design
agreed (274.1); operator function declarations built (274.2); operators on user types call them (274.3); compound
assignment, overflow and the 274.4 tests built (274.5, 274.4 folded in); `Equatable`, `Comparable` and the scalars
as prelude structs built (274.6); done, `Hashable` moved to [124](124-generic-hashmap.md) and synthesized
conformances to [280](280-synthesized-conformances.md) · **Source:** [269](269-generic-language-features.md) 269.3;
`generics.md` §10.

## What

Every operator in a fixed set is a function. A type defines the operator functions it supports, `a + b` resolves
as a call to one of them, and a type without the function gets an error. No way to declare new operators.

Generic use follows: an interface requires an operator function like any other static requirement, so
`Equatable`, `Comparable`, `Hashable` and a numeric interface are prelude interfaces over these functions
(274.6 onward).

## Why

Without it there is no generic `max`, `min` or `sort`, and no `Set` or `Dictionary` ([124](124-generic-hashmap.md)).
Today every operator is a rule in `TypeChecks.binaryResult` over a fixed list of scalar types, so `String` carries
`eq` and `lt` methods, and user types such as vectors or big integers cannot use operators at all.

## Today

- Arithmetic `+ - * / %` on `Int`, `UInt8`, `UInt64`, `Double`; bitwise and shifts on the integers; `==` `!=` also on
  `Bool`; `<` `>` `<=` `>=` on the numbers; `&&` `||` on `Bool`; unary `-` `!` `~` rewritten to binary forms. Both
  operands must have the same type; a bare integer literal takes the other operand's type.
- No compound assignment (`+=`) and no stated overflow rule (integer arithmetic wraps in codegen).
- `Int` and the other scalars are cases of the compiler's `Type` enum and cannot be extended. `String` is a prelude
  struct around the builtin `StringBase`, byte-identical to it by the single-field-wrapper rule.

## Agreed

- **Q1. Spelling: functions named by the operator token.** `static fun +(lhs: Vec, rhs: Vec) -> Vec`, inside the
  type or an extension. The fixed operator tokens become legal function names; that is the one syntax addition.
  A prefix operator is the same token with one parameter (`static fun -(x: Vec) -> Vec`), so no `prefix` keyword
  is needed while there are no postfix operators.
- **Q3. `Int` is a prelude struct around a builtin.** `public struct Int { let value: Builtin.Int64 }` with its
  operator functions over builtin primitives, as `String` wraps `StringBase`; the same for `UInt8`, `UInt64`,
  `Double` and `Bool`. Precedent: Swift, Mojo and C# put the scalar in the library, Kotlin does in its surface;
  Rust and Go keep it in the compiler. Two rules keep its code identical to today's: a single-field scalar wrapper
  lowers to its field's type (the rule `String` uses, `LLVMGenLayout.structType`), and the front end maps the
  prelude struct to the compiler's scalar type as it hands code on, so the mid-end, the GC classification and
  bounds-check removal see `.int` as now.
- **Q4. `&&` and `||` stay built in on `Bool`; a lazily evaluated argument is written as a trailing closure.** The
  call site shows which arguments may not run: `precondition(i < n) { "index \(i)" }`, `o.unwrap { compute() }`.
  Swift's `@autoclosure` hides that. A closure costs nothing once the callee inlines.
- **Q5. Cost on scalars: direct lowering.** The meaning is a call. When a call resolves to a scalar's primitive
  operator function, the checker emits the machine operation directly, so debug builds and compile time pay
  nothing (the role of Swift's `@_transparent`). Generic code still dispatches through the function.
- **Overflow: Swift's rules** (also [122](122-numeric-semantics.md)). `+ - *` trap on overflow, and `&+ &- &*` wrap (three new tokens). `/` and `%` trap on
  a zero divisor and on `min / -1`. `<<` and `>>` are Swift's smart shifts (a count at or past the width gives 0 or
  the sign fill, a negative count shifts the other way); `&<<` and `&>>` mask the count. Today's integers wrap, so
  the runtime and stdlib code that relies on wrapping (hashing, random, the collector) moves to the `&` forms.
  Each checked operation is an overflow-flag branch; range facts (148) remove the provable ones. (Changed by
  [122](122-numeric-semantics.md).1 to Rust's rules: `+ - *` checked in debug builds only, wrapping in release.)

- **Q2. Operands of different types: mixed operands under the operand rules below.** `2.0 * v`, `v * 2.0`,
  `instant + duration` and `x << n` all work, and checking stays linear. Same-type operands only, with mixed cases
  as methods, was the alternative; it uses the same lookup without the literal rule.
- **Compound assignment: the rewrite by default, and a type may define the operator.** `a += b` is `a = a + b`,
  with the target's base and index evaluated once (`xs[f()] += 1` calls `f` once); the store is an ordinary
  assignment, so barriers and mutation checks hold as for any assignment. The same holds for each compound
  operator. A type may define `+=` as an instance mutating operator with `self` as the target, and then it wins
  over the rewrite. `Array` defines it, so it appends in place whether or not anything inlines: under the rewrite
  alone, `+` copies a collection unless it inlines, since a parameter is one the caller still holds. On a class, a
  defined `+=` changes the object every holder sees, so there `a += b` and `a = a + b` differ (Python's list `+=`);
  through a class's struct field it is a mutating call on a field (276.5). Kotlin takes `plusAssign` when it exists
  and `a = a + b` otherwise; C# 14 added user-defined compound assignment to its rewrite for the in-place case.
  The alternatives were the rewrite alone and `+=` only where a type defines it.
- **Derived comparisons: `Equatable` and `Comparable` supply them as overridable defaults.** `Equatable` gives
  `!=` from `==`; `Comparable` gives `>`, `<=` and `>=` from `<`, as `b < a`, `!(b < a)` and `!(a < b)`. A type may
  define its own where it has a faster or more exact form: `Double` defines `<=` and `>=`, since `!(b < a)` is true
  when either operand is NaN. A type that does not conform has only the operators it defines. Until 274.6 builds
  the interfaces, the prelude scalars define all of theirs. Direct lowering makes each scalar comparison one machine
  instruction either way, and on other types the defaults cost the same as hand-written forms after inlining. The
  alternatives were each type defining every operator, and the checker rewriting the missing ones.

## Operand rules (Q2)

**Patterns that use mixed operands.**
1. Scaling: `2.0 * v`, `m * v` (numeric and graphics code). The result type differs from one operand.
2. Points and distances: `instant + duration -> Instant`, `p + n` on pointers, `index + distance`.
3. Shifts by a count of another width (`x << n` with `n: UInt8`).
4. Container and element (`s * 3` in Python): rare.
5. Comparison across numeric types (`Int < Double`): Swift, Rust and Go all reject it.

**Why Swift's checking blows up.** Four things combine: operators are global names with many overloads (`+` has
over a hundred); a literal can be any type that accepts it; the expected type flows down into the operands; and
the solver backtracks across the whole expression. The choices multiply per operator.

**The rules.** C# finds operator candidates on both operand types and checks expressions bottom-up; it allows
mixed operands and has no such blowup. Kotlin does the same with a lookup on the left operand and extension
operators. Nomu's rules:

1. **Candidates come from the two operand types only:** the operator functions declared in the left type and in
   the right type, extensions included. A declaration must take its enclosing type as at least one parameter
   (C#'s rule), so `static fun *(lhs: Double, rhs: Vec) -> Vec` lives in `Vec`, and `2.0 * v` needs no extension
   of `Double`.
2. **Operands are typed first.** The operator's choice never flows back into its operands, and the expected
   type never picks an overload.
3. **An exact match on both parameter types wins.** Nomu has no implicit conversions, so there is no ranking.
   Two different matches are an error naming both.
4. **An untyped literal or implicit member (`.none`) takes its type from the call.** Among the other operand's
   candidates, those whose parameter at the literal's position accepts it; one is chosen, several prefer the
   literal's default type (`Int`, `Double`), otherwise an error. When every leaf of a subtree is a literal, the
   expected type sets the literal type (`let b: UInt8 = 5 + 3`, as today), otherwise the defaults.
5. **Overloads that differ only in result type are a declaration error.**

Each operator does one lookup over the candidates of two types, with no backtracking, so checking time is linear
in the expression's size. Compared with Swift, an overload chosen by the expected result type and a literal that
fits several non-default candidates are rejected; a typed binding resolves both.

## Raised alongside

- **Single-expression functions returning implicitly**, which trailing-closure arguments make more common. Task
  [279](279-single-expression-bodies.md).

## Generic use

- `Equatable` (`==`, and `!=` as a default) and `Comparable` refining it (`<`, and `>`, `<=`, `>=` as defaults):
  built in 274.6.
- Arithmetic interfaces wait for a way to turn a literal into a `T`.
- `Hashable` moved to [124](124-generic-hashmap.md): `hash` is a method, not an operator, and its shape and
  algorithm belong with the table that uses them.
- Conformances written for the user moved to [280](280-synthesized-conformances.md).
- `Array<T>: Equatable` needs where-clauses (269.2).

## Steps

274.6 onward no longer waits on [123](123-move-semantics.md), which ended in a no-go: there are no move-only types,
and operator parameters are `let` values as all parameters are.

- **274.1** Agree the design. **Done:** "Agreed" above.
- **274.2** Operator function declarations (Q1) in types and extensions: parsed, checked (static, arity, the
  enclosing type as a parameter, comparisons return `Bool`, no duplicate signatures) and lowered, one symbol per
  overload. `static fun` in extensions. **Done:**
  - The operators: `+ - * / % & | ^ << >> == != < > <= >=`, and prefix `- ! ~`. After `fun`, an operator token is
    the function's name (`<<` and `>>` from two adjacent tokens, as in expressions). An interface requiring one is
    an error until 274.6.
  - Checks, each an error naming the function: declared at top level; not `static`; type parameters of its own;
    the wrong number of parameters (one for a prefix operator, two for the others, either for `-`); no parameter
    of the enclosing type (a generic type's with its parameters); a comparison returning something other than
    `Bool`; a second function of the same operator and parameter types, which also covers overloads that differ
    only in result.
  - Each lowers to a free function named by the operator's word, `Vec.$add`, and `Vec.$mul$1` for a second `*`
    (`OperatorFunction.symbols`); the `$` keeps it apart from any method a program can name. Sema keeps each type's
    operator functions with their signatures and symbols (`operatorFuncs`), its own and imported types' alike, for
    274.3's lookup. The interface keeps same-named methods in declaration order, so an importer numbers overloads
    as the declaring module does.
  - The interface is now built from the program after the extension merge, so members and conformances declared in
    an extension reach importers. Before, the dependency path built it from the surface before the merge, and
    an extension's members never crossed ([164](164-formal-inference-stage.md)'s deferred inconsistency).
  - Tests: parser tests for the names, `<<`/`>>`, type parameters after `<`, `static fun` in extensions and the
    interface error; Sema tests for the symbols, each diagnostic, a generic type's operator and an extension's
    static method; an interface test that overloads keep their order through the `.nmi`; the suite case
    `operator-decls` (operator functions in an imported module's struct, extension, enum, class and generic
    struct and in the entry module, and a static method from an extension called across the boundary). Fast suite
    735/735.
- **274.3** The checker resolves operators on user types to their functions (Q2's lookup); an operator on two
  scalars keeps today's rules, which are the direct lowering (Q5); `&&`/`||` stay built in. The suite unchanged,
  and codegen identical on scalar code. **Done:**
  - `OperatorCalls` (sema): an operand of a struct, enum or class type (an applied generic one too) makes `a + b`
    a call of an operator function from the two operand types' tables, with a generic owner's arguments
    substituted and carried on the call; prefix `-`, `!`, `~` call the operand type's one-parameter function.
    Rules 1–5 as agreed. A number literal fits `Int`, `UInt8` (0...255) and `UInt64` (nonnegative) when integral and
    `Double` when floating, as literals do today; so `v * 2` against only `*(Vec, Double)` is an error, `v * 2.0`
    works. A leading-dot case (`.zero`, `.some(value: x)`) opposite a user type is typed by the other operand's
    candidates: the one enum parameter type with that case.
  - Errors: no function of the operator on either type; candidates, none taking the operand types (listing them);
    a match in each of the two types; a literal fitting several non-default types; no prefix function. `!=` on a
    type with only `==` is the first of these until 274.6.
  - An imported type's operator functions link to the declaring module's symbols, as its static methods do; a
    generic one's through the compiled-once copy.
  - The prelude's `String` gained `== != < > <= >=` over `eq` and `lt`, the first operators every module imports.
  - Codegen on scalar code is identical: against the compiler installed before 274.2, the entry module's IR is
    byte-identical for the 182 suite fixtures that compiler builds (and for `frames_fib`, `binary_tree`,
    `micro_dispatch` and Richards in debug and release).
  - Tests: Sema tests for the call and its symbol, a literal typed `UInt8` by its parameter, and each error; the
    suite cases `operators` and `operators-release` (the 274.2 fixture, now calling: struct, extension, enum,
    class and generic-struct operators from an imported module, the entry module's own, prefix operators, an
    `Int` literal parameter, leading-dot cases on either side, precedence, `String` comparisons). Fast suite
    736/736.
- **274.4** User-type operators: tests for struct, enum and class operators, both compile modes, across modules,
  and diagnostics. 274.3's cases cover the operators, both compile modes and an imported module, and its Sema
  tests every diagnostic. The rest is folded into 274.5.3.
- **274.5** Overflow and compound assignment as agreed; `Array`'s `+=`.
  - **274.5.1** Compound assignment: each binary operator's compound form, as the rewrite with the target's base
    and index evaluated once; a type's own compound operator (an instance mutating operator function) wins;
    `Array`'s `+=` appends in place. **Done:**
    - `+= -= *= /= %= &= |= ^= <<= >>=` (the last two a `<` or `>` and an adjacent `<=` or `>=`); the AST's
      compound assignment carries its operator, and NOIR's `compoundAssign` is gone: Sema lowers each statement
      to ordinary ones (`CompoundAssignment`).
    - The rewrite `a = a + b`: an index that is not a literal or a name, and a field's base that is a class
      reference an expression produces, move into temporaries first (`xs[f()] += 1` calls `f` once). It reaches
      every place an assignment does, so fields, elements and computed properties take `+=` now; before, only a
      local or a bare field of `self` did.
    - A type's own compound operator: `fun +=(rhs: Vec)`, an instance function of one parameter returning nothing,
      renamed at the extension merge to `$addAssign` (`$addAssign$1` for a second `+=`), an ordinary method from
      there on, so mutation inference, the mutable-receiver check, element windows and the interface treat it as
      any method. `a += b` calls it when one takes `b`'s type (an untyped literal as for binary operators), else
      the rewrite. On a class it works through a `let` reference, since it assigns nothing (Kotlin's
      `plusAssign` on a `val`); the rewrite on a `let` name is an error.
    - `Array`'s `+=` appends the other array's elements in place, over the count it had before, so `ys += ys`
      doubles `ys`.
    - Scalar code is unchanged: against the compiler installed before 274.2, 180 suite fixtures and benchmarks give
      byte-identical IR; two actor fixtures (`channel_actor`, `stack_move_matrix/erased_actor`) give the same
      instructions in another order (the write's field address is computed before the read's).
    - Tests: parser tests for each form and the function names; Sema tests for the call and the rewrite and each
      diagnostic; the suite cases `compound-assign` and `-release`, and the `operators` fixture's compound
      assignment through an imported type's `+` and its own `+=`. Fast suite 738/738.
  - **274.5.2** Overflow: `+ - *` trap on overflow, `/` and `%` on a zero divisor and `min / -1`, smart shifts;
    the wrapping `&+ &- &*` and masking `&<< &>>`; runtime and stdlib code that relies on wrapping moves to them;
    the cost measured. **Done:**
    - Syntax: `&+ &- &*` (lexed tokens) sit with `+ - *`; `&<< &>>` are three adjacent tokens (`&`, `<`, `<`), as
      `<<` is two; compound `&+= &-= &*= &<<= &>>=`; user types may declare each as an operator function. Unsigned
      values lose prefix `-` (it would trap for all but 0), an error that names `0 &- x`.
    - Codegen (`EgressArithmetic`): `+ - *` through `llvm.{s,u}{add,sub,mul}.with.overflow` and a branch to the
      runtime's `rtOverflowTrap`; `/ %` check the divisor (`rtDivisionByZeroTrap`) and signed `min / -1`; smart
      shifts with selects over masked machine shifts, so no shift is poison. Two constants fold at compile time
      when the result fits, so a constant global stays a constant; a trap whose condition folds to false is
      not emitted. The traps (`runtime/io.nomu`) are gc-leaf calls followed by `unreachable`; their message goes
      to stderr after stdout is flushed.
    - Wrapping that code relied on, moved to the `&` forms: the multiplicative hashes (the copy report's, the
      leak report's, the heap verifier's, the stack mover's, the mark verifier's object hash and fingerprint),
      the unsigned decimal printer, `rtFaultPutDec` (a fault report must not trap), `std/random`'s `SimpleRNG`
      (any seed), and stdout's write loop (on the traps' fatal path: a trap there would call the trap again,
      which the stack-bound check rejects as unchecked recursion). `rtShrLogical` is now a shift and a mask; its
      power-of-two table, built by doubling until it overflowed, is gone. Test fixtures and benchmarks that hash
      or iterate an LCG (`stranded_spawn`, `handoff_fair`, the scheduler benchmarks, `micro_dispatch`,
      `speed_nomu`, `stop_latency`, …) and `examples/uint64_smoke` use `&*`/`&+` where they meant wrapping.
    - Found on the way: `__nomu_main_entry`, the main fiber's start, was not recorded as an entry, so the
      stack-bound check counted it below any indirect call. A debug `main` near the frame limit (overflow checks
      split blocks, and the fast register allocator spills across them: `stack_move_matrix/erased_self`'s grew
      from 16 to 768 bytes) then failed the check. It is an entry now.
    - Cost, release, best of 21 interleaved runs against the compiler before this step: Richards 504 → 505 ms
      (+0.3%); binary-trees depth 19 300 → 331 ms (+10%), of which the runtime's own checks are about 3.5% (a
      build with only the runtime wrapping: +6.2%); `frames_fib` 46 → 58 ms (+25%): LLVM turned the second
      recursive call into a loop by accumulating the sum, which a trapping `+` does not allow, so the program
      makes about twice the calls. The checks on `n - 1` and `n - 2` are proven and removed. Binaries grow about
      17 KB (Richards 197,880 → 215,224 bytes), mostly the runtime's checks. Debug frames grow where checks
      split blocks.
    - Tests: parser tests for the tokens, precedence, `& -x` against `&-x`, and the compound forms; Sema tests
      for the wrapping operators' types and unsigned negation; the suite cases `arithmetic` and `-release`
      (wrapping, truncating division, smart and masking shifts, compound forms) and `arithmetic-trap-*` (13
      cases: each checked operation trapping on operands from stdin, debug and release). Fast suite 753/753, full
      tier 4270/4270, and the fast tier under `gc_parallel_min=0` and `gc_verify=1` passes too.
  - **274.5.3** From 274.4: the operator diagnostics end to end through the driver, and an imported generic type's
    operator under `mono: edge`. **Done:** the fixture `operator_errors` makes every declaration, resolution,
    compound and integer-operator diagnostic in one compile, and the `operator-error-*` suite cases (16) each find
    one through the driver, the interface requirement's from a fixture of its own (a parse error stops the
    compile first); `operators-mono-edge` runs the `operators` fixture, whose imported generic `Pair`'s `+` the
    module calls, under `mono: edge`. Fast suite 770/770.
- **274.6** Scalars as prelude structs (Q3) with their operator functions, which generic code is the first to
  call: the runtime and `core` see no prelude, and an operator on two scalars lowers directly everywhere.
  `Equatable` and `Comparable` with the derived comparisons as defaults; the scalars conform. Generic `max` and a
  sort, specialized and compiled once.
  - **274.6.1** Operator requirements and `Equatable`/`Comparable`: an interface requires a static operator
    function (named by its operator's word, `$eq`, as a witness slot); a static requirement takes a default body;
    an operator on a bounded type parameter dispatches through the bound; a conformer inherits the operator
    defaults it does not define, which `a != b` on it then calls; a requirement satisfied by a later overload
    names that overload's function. `Equatable` and `Comparable` in the prelude; `String` conforms. **Done:**
    - Requirements: `static fun ==(lhs: Self, rhs: Self) -> Bool` in an interface; the extension merge renames it
      `$eq`, its witness slot. Errors: not `static`, the wrong arity, no `Self` parameter, a comparison not returning
      `Bool`, an operator required twice, a compound assignment requirement (not supported yet).
    - Static defaults (`interfaces.md` §6.1): a conformer inherits each it does not define as a free function
      (`Vec.$ne`, or the next free `Vec.$ne$n`), lowered from the body with `Self` as the conformer, or calling the
      copy an imported interface's module compiles once (`Equatable.$ne<Self>`, exported with the other defaults).
      An inherited operator default joins the conformer's operator functions, so `a != b` on it calls it.
    - `a < b` on a bounded type parameter (or `Self` in a default) is `.staticCall(onType: T, "$lt")`, with the
      literal and leading-dot rules of the other operators.
    - `NOIRModule.staticWitnesses`: a requirement filled by a type's later overload (`Vec.$eq$1`) names it, for
      Monomorphize's specialized call and codegen's witness thunk.
    - The prelude's `Equatable` and `Comparable`; `String: Comparable` (its six operators its own).
    - Found on the way: the actor message thunks (`nomu_onthunk_*`), called only by the drain, were not recorded
      as entries, so the stack-bound check counted them below every indirect call; a compiled-once default's
      witness call then reached an actor's large handler frame. They are entries now.
  - **274.6.2** The scalars as prelude structs: `Int`, `UInt8`, `UInt64`, `Double` and `Bool` declared over
    `Builtin` types with their operator functions and conformances; the scalars as conformers in witness tables
    and dictionaries; a specialized call of a scalar's operator function lowered to the machine operation. **Done:**
    - The prelude declares `Int`, `UInt8`, `UInt64`, `Double` (`Comparable`) and `Bool` (`Equatable`), each with
      `let value: Builtin.<machine type>` and its comparison operator functions, whose bodies are the operator on
      two scalars. `Double` defines `<=` and `>=` itself, so a NaN makes them false.
    - Sema: such a struct is its scalar's declaration (`scalarDecls`): it lays out nothing, its static functions
      take the scalar, and it conforms with the scalar as `Self`; a scalar satisfies a bound through it; a name an
      imported declaration gives it (`origin@Int`) resolves to the scalar. `Builtin.Int64`, `UInt8`, `UInt64`,
      `Double` and `Bool` resolve in the language workspace only; elsewhere naming one, or declaring a struct
      named like a scalar, is an error.
    - Monomorphize: a specialized comparison requirement on a scalar is the machine comparison (`smaller<Int>`'s
      `a > b` is `%0 > %1`); codegen: a scalar's conformer name is its declaration (`NOIRModule.scalarConformers`),
      so a compiled-once call on `Int` gets the witness table `Int: Comparable`, whose thunks call the prelude's
      `Int.$lt`.
    - An operator on two scalars keeps the built-in rules, so the runtime and `core`, which see no prelude, are
      unaffected.
    - Found on the way: an integer literal past `Int`'s range crashed the lexer; it is an error now.
  - **274.6.3** Generic `max` and `min` in the prelude and a sort in a test, specialized and compiled once, on
    scalars, `String` and user types; the docs. **Done:** `max` and `min` are `std/math`'s, made generic over
    `Comparable` (the prelude would make each file importing `std/math` ambiguous); `max` returns `b` and `min` `a`
    when the two are equal, as Swift's do. The suite cases `comparable` and `generic-sort` (each in debug, release
    and `mono: edge`) run them and an imported insertion sort on the scalars, `String` and user types, the
    imported ones compiled once in debug. Docs: `interfaces.md` §6.1 (static defaults, operator requirements),
    `generics.md` §10, `types.md` §2 (the scalars), `syntax.md` §3. Fast suite 779/779, full tier 4296/4296, the
    fast tier under the heap verifier 779/779.
- **274.7** `Hashable`; the algorithm is picked with 124. **Moved** to [124](124-generic-hashmap.md).1.
- **274.8** Synthesized conformances, if agreed. **Moved** to [280](280-synthesized-conformances.md).
- **274.9** Docs: `syntax.md`, `types.md`, `generics.md` §10, `interfaces.md` §8. **Done:** each step updated its
  docs as it was built (`syntax.md` §3, `types.md` §2, `generics.md` §10, `interfaces.md` §2 and §6.1); the
  deferred entry for operator requirements in `interfaces.md` §8 is gone, a compound assignment requirement in
  its place.

## Refs

`generics.md` §10; `interfaces.md` §6, §8; `TypeChecks.swift`; `ExtensionMerge.swift`; `support/Type.swift`;
[124](124-generic-hashmap.md); [183](183-precondition-bounds-checks.md); [269](269-generic-language-features.md).
